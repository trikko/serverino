/*
Copyright (c) 2023-2026 Andrea Fontana

Permission is hereby granted, free of charge, to any person
obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use,
copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.
*/

module serverino.communicator;

import serverino.common;
import serverino.databuffer;
import serverino.daemon : WorkerInfo, now, Daemon;
import serverino.config : DaemonConfigPtr, Listener;
import serverino.tls;

import std.socket : Socket, lastSocketError, wouldHaveBlocked, SocketShutdown, socket_t, socketPair;
import std.string: join;
import std.conv : text, to;
import std.experimental.logger : log, info, warning, error;
import std.stdio : File;
import std.file : getSize;

static if (serverino.common.Backend == BackendType.EPOLL)
{
   import core.sys.linux.epoll : EPOLLIN, EPOLLOUT;
}


// tchar from RFC 9110 §5.6.2: the characters allowed in a header name.
private bool isTokenChar(char c) @safe @nogc nothrow pure
{
   if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) return true;

   switch(c)
   {
      case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
         return true;
      default:
         return false;
   }
}

// Strips spaces and tabs, without decoding the text.
private char[] stripBlanks(char[] s) @safe @nogc nothrow pure
{
   while(s.length > 0 && (s[0] == ' ' || s[0] == '\t')) s = s[1..$];
   while(s.length > 0 && (s[$-1] == ' ' || s[$-1] == '\t')) s = s[0..$-1];
   return s;
}

/*
 * The `ProtoRequest` class is a draft of a HTTP request.
 * Full request will be parsed by the assigned worker.
 * This is a linked list, so it can be used to store multiple requests.
 */
package class ProtoRequest
{
   this()
   {
      // Room for the DaemonToWorkerHeader, filled in by setWorker()
      data.length = DaemonToWorkerHeader.sizeof;
      data[] = 0;
   }

   enum Connection
   {
      Unknown = "unknown",
      KeepAlive = "keep-alive",
      Close = "close",
      Upgrade = "upgrade"
   }

   enum HttpVersion
   {
      Unknown = "unknown",
      HTTP_10 = "HTTP/1.0",
      HTTP_11 = "HTTP/1.1"
   }

   override string toString() const
   {
      string s;
      s ~= text("VALID: ", isValid, "\n");
      s ~= text("VER: ", httpVersion, "\n");
      s ~= text("METHOD: ", method, "\n");
      s ~= text("URI: ", uri, "\n");
      s ~= text("BODY: ", contentLength, "\n");
      s ~= text("HEADERS:", "\n");
      s ~= (data[DaemonToWorkerHeader.sizeof..headersLength]);
      s ~= "\n";

      return s;
   }


   bool     isValid = false;     // First checks on incoming data can invalidate request

   bool     expect100 = false;   // Should we send 100-continue?

   size_t   contentLength = 0;   // Content length
   size_t   headersLength;

   char[]   method;              // HTTP method
   char[]   uri;                 // Request URI

   bool     isSecure = false;    // Received over a TLS connection?

   char[]   data;                // Request data. The first bytes are reserved for the DaemonToWorkerHeader
   ProtoRequest next = null;     // Next request in the queue

   Connection  connection = Connection.Unknown;
   HttpVersion httpVersion = HttpVersion.Unknown;

   private static ProtoRequest freeList = null;

   static ProtoRequest acquire()
   {
      if (freeList is null) return new ProtoRequest();

      ProtoRequest r = freeList;
      freeList = r.next;
      r.recycle();
      return r;
   }

   static void release(ProtoRequest r)
   {
      if (r is null) return;

      r.next = freeList;
      freeList = r;
   }

   private void recycle()
   {
      isValid        = false;
      expect100      = false;
      isSecure       = false;
      contentLength  = 0;
      headersLength  = 0;
      method         = null;
      uri            = null;
      next           = null;
      connection     = Connection.Unknown;
      httpVersion    = HttpVersion.Unknown;

      // Keep the capacity of `data`, just reset it to the reserved header room.
      data.length = DaemonToWorkerHeader.sizeof;
      data.assumeSafeAppend();
      data[] = 0;
   }
}

/*
 * The `Communicator` class receives and sends data to the client.
 * It is also responsible for the first raw parsing of the incoming data.
 * It communicates thru a unix socket with the assigned worker to process the request..
*/
package class Communicator
{
   enum State
   {
      READY = 0,        // Waiting to be paired with a client
      PAIRED,           // Paired with a client
      READING_HEADERS,  // Reading headers from client
      READING_BODY,     // Reading body from client
      KEEP_ALIVE,        // Keep alive if the client wants to
      WEBSOCKET,
      HANDSHAKING
   }

   DaemonConfigPtr config;

   // The listener this connection came from: it decides if the connection is encrypted.
   Listener listener;

   this(DaemonConfigPtr config)
   {
      // Add the new instance to the list of dead communicators
      prev = null;
      next = deads;
      if (next !is null) next.prev = this;
      deads = this;

      this.config = config;

   }

   void setResponseLength(size_t s) { responseLength = s; responseSent = 0; }
   pragma(inline, true) bool completed() { return responseLength == responseSent; }

   // Unset the client socket and move the communicator to the ready state
   void unsetClientSocket()
   {
      status = State.READY;

      if (this.clientSkt !is null)
      {
         static if (serverino.common.Backend == BackendType.EPOLL)
            Daemon.epollRemoveSocket(clientSktHandle);
         else static if (serverino.common.Backend == BackendType.KQUEUE)
         {
            Daemon.addKqueueChange(clientSktHandle, EVFILT_READ, EV_DELETE | EV_DISABLE, null);
            Daemon.addKqueueChange(clientSktHandle, EVFILT_WRITE, EV_DELETE | EV_DISABLE, null);
         }

         // Remove the communicator from the list of alives
         if (prev !is null) prev.next = next;
         else alives = next;

         if (next !is null) next.prev = prev;

         // Add the communicator to the list of deads
         prev = null;
         next = deads;
         if (next !is null) next.prev = this;
         deads = this;

         this.clientSkt = null;
         clientSktHandle = socket_t.max;

         // The communicator goes back to the pool: it can be reused by another
         // listener, possibly with a different (or no) TLS configuration.
         this.listener = null;
         
         version(serverino_enable_https)
         {
            // TLS was shut down by reset(), while the socket was still open.
            if (tlsStream !is null)
            {
               tlsStream.release();
               tlsStream = null;
            }

            if (proxySkt !is null)
            {
               static if (serverino.common.Backend == BackendType.EPOLL)
                  Daemon.epollRemoveSocket(proxySktHandle);
               else static if (serverino.common.Backend == BackendType.KQUEUE)
               {
                  Daemon.addKqueueChange(proxySktHandle, EVFILT_READ, EV_DELETE | EV_DISABLE, null);
                  Daemon.addKqueueChange(proxySktHandle, EVFILT_WRITE, EV_DELETE | EV_DISABLE, null);
               }

               proxySkt.shutdown(SocketShutdown.BOTH);
               proxySkt.close();
               proxySkt = null;
               proxySktHandle = socket_t.max;
            }
         }
      }
   }

   // Assign a client socket to the communicator and move it to the paired state
   void setClientSocket(Socket s, Listener listener)
   {
      status = State.PAIRED;
      this.listener = listener;

      if (s !is null && this.clientSkt is null)
      {
         // Remove the communicator from the list of deads
         if (prev !is null) prev.next = next;
         else deads = next;

         if (next !is null) next.prev = prev;

         // Add the communicator to the list of alives
         prev = null;
         next = alives;
         if (next !is null) next.prev = this;
         alives = this;

         this.clientSkt = s;
         this.clientSktHandle = s.handle;

         static if (serverino.common.Backend == BackendType.EPOLL)
            Daemon.epollAddSocket(clientSktHandle, EPOLLIN, cast(void*) this);
         else static if (serverino.common.Backend == BackendType.KQUEUE)
         {
            Daemon.addKqueueChange(clientSktHandle, EVFILT_WRITE, EV_DELETE | EV_DISABLE, cast(void*) this);
            Daemon.addKqueueChange(clientSktHandle, EVFILT_READ, EV_ADD | EV_ENABLE, cast(void*) this);
         }

         version(serverino_enable_https)
         {
            if (listener !is null && listener.tlsContext !is null)
            {
               tlsStream = new TlsStream(listener.tlsContext, s);
               status = State.HANDSHAKING;
            }
         }
      }
      else assert(false);
   }

   /+ The worker died before writing anything: tell the client, instead of just
    + hanging up on it.
    +
    + If part of the response is already on the wire there is nothing honest left
    + to do: the status line has been sent, and it said 200. The caller closes the
    + connection and the client sees a truncated answer, which is the truth.
   +/
   void sendServerError()
   {
      if (clientSkt is null || responseLength > 0) return;

      sktSend("HTTP/1.0 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
   }

   // Reset the communicator to the initial state and clear the requests queue
   void reset()
   {
      // SSL_shutdown writes on the socket: call it while the socket is still open.
      version(serverino_enable_https)
      {
         if (tlsStream !is null) tlsStream.close();
      }

      if (clientSkt !is null)
      {
         // Out of the event loop before closing it: after close() the removal fails with EBADF
         // (and overwrites errno, see the event loop in daemon.d).
         auto skt = clientSkt;
         unsetClientSocket();
         skt.shutdown(SocketShutdown.BOTH);
         skt.close();
         Listener.connectionClosed = true;
      }

      version(serverino_enable_https)
      {
         if (tlsStream !is null)
         {
            tlsStream.release();
            tlsStream = null;
         }

         if (proxySkt !is null)
         {
            // Drop it from the event loop before closing it, as unsetClientSocket() does:
            // a closed fd left registered is a stale wakeup waiting to happen.
            static if (serverino.common.Backend == BackendType.EPOLL)
               Daemon.epollRemoveSocket(proxySktHandle);
            else static if (serverino.common.Backend == BackendType.KQUEUE)
            {
               Daemon.addKqueueChange(proxySktHandle, EVFILT_READ, EV_DELETE | EV_DISABLE, null);
               Daemon.addKqueueChange(proxySktHandle, EVFILT_WRITE, EV_DELETE | EV_DISABLE, null);
            }

            proxySkt.shutdown(SocketShutdown.BOTH);
            proxySkt.close();
            proxySkt = null;
            proxySktHandle = socket_t.max;
         }
      }

      unsetWorker();

      status = State.READY;
      responseLength = 0;
      responseSent = 0;
      leftover.length = 0;

      // Nothing of the old connection's output survives the reset.
      sendBuffer.clear();
      bufferSent = 0;

      version(serverino_enable_https)
      {
         pumpToClient.clear();
         pumpToWorker.clear();
      }

      // Clear requests queue
      while(requestToProcess !is null)
      {
         auto tmp = requestToProcess;
         requestToProcess = requestToProcess.next;
         tmp.next = null;
         ProtoRequest.release(tmp);
      }

      requestToProcess = null;

      requestDataReceived = false;
      lastRecv = CoarseTime.zero;
      lastRequest = CoarseTime.zero;

      // It nextWaiting and prevWaiting are null, it is not in the waiting list or it is the only one
      if (prevWaiting is null && nextWaiting is null)
      {
         // Is it the only one?
         if (execWaitingListFront == this)
         {
            // If it is the only one, it is also the last one
            assert(execWaitingListBack == this);
            execWaitingListFront = null;
            execWaitingListBack = null;
         }
      }
      else // It is in the waiting list
      {
         // Remove from the waiting list, if it is there
         if (nextWaiting !is null) nextWaiting.prevWaiting = prevWaiting;
         else execWaitingListBack = prevWaiting;

         if (prevWaiting !is null) prevWaiting.nextWaiting = nextWaiting;
         else execWaitingListFront = nextWaiting;
      }


      nextWaiting = null;
      prevWaiting = null;
   }

   // If this communicator has a worker assigned, unset it
   void unsetWorker()
   {
      if (clientSkt !is null && hasBuffer)
      {
         static if (serverino.common.Backend == BackendType.EPOLL)
            Daemon.epollEditSocket(clientSktHandle, EPOLLIN, cast(void*) this);
         else static if (serverino.common.Backend == BackendType.KQUEUE)
         {
            Daemon.addKqueueChange(clientSktHandle, EVFILT_WRITE, EV_DELETE | EV_DISABLE, cast(void*) this);
            Daemon.addKqueueChange(clientSktHandle, EVFILT_READ, EV_ADD | EV_ENABLE, cast(void*) this);
         }
      }

      hasBuffer = false;

      // With the backlog the worker is freed by its own responses, not by the clients:
      // if ours hasn't come yet, it will be dropped.
      if (this.worker !is null && config.workerBacklog > 0) this.worker.orphan(this);
      else if (this.worker !is null && this.worker.communicator is this)
      {
         this.worker.communicator = null;

         // The worker waits for the end of the request before taking a new one.
         if (this.worker.responseCompleted) this.worker.setStatus(WorkerInfo.State.IDLING);
      }

      if (file.isOpen)
      {
         try { file.close(); }
         catch (Exception e) { warning("Error closing file: ", e.msg); }

         file = File.init;
      }

      if (fileToDelete.length > 0)
      {
         // Forget it in any case: this communicator is reused, and a later request must never
         // delete a file that happens to have the same name.
         scope(exit) fileToDelete = null;

         try {
            import std.file : remove;
            remove(fileToDelete);
         }
         catch (Exception e) { warning("Error deleting file: ", e.msg); }
      }

      this.worker    = null;
      lastRequest    = now;
      responseLength = 0;
      responseSent   = 0;
      isSendFile     = false;
   }

   // Assign a worker to the communicator
   void setWorker(WorkerInfo worker)
   {
      this.worker = worker;
      auto current = requestToProcess;

      if (config.workerBacklog > 0) worker.enqueue(this, current.data.length);
      else
      {
         worker.communicator = this;
         worker.responseStarted();
      }

      worker.setStatus(WorkerInfo.State.PROCESSING);

      // We fill the first bytes of the data with the daemon-to-worker header
      DaemonToWorkerHeader header;
      header.length = cast(uint)(current.data.length - DaemonToWorkerHeader.sizeof);
      header.bodyLength = cast(uint)current.contentLength;
      header.requestFlags = current.isSecure ? DaemonToWorkerHeader.Flags.SECURE : DaemonToWorkerHeader.Flags.NONE;
      *(cast(DaemonToWorkerHeader*)(current.data.ptr)) = header;

      isKeepAlive = current.connection == ProtoRequest.Connection.KeepAlive;

      // With the backlog the requests for the same worker leave together, at the end of the loop turn
      if (config.workerBacklog > 0) worker.sendLater(current.data);
      else worker.send(current.data);

      auto sent = requestToProcess;
      requestToProcess = requestToProcess.next;
      ProtoRequest.release(sent);

      lastRequest = now;
   }

   // Write the buffered data to the client socket
    void onWriteAvailable()
    {
      version(serverino_enable_https)
      {
         if (status == State.WEBSOCKET)
         {
            pumpWebSocket();
            return;
         }

         if (status == State.HANDSHAKING)
         {
            auto ret = tlsStream.handshake();
            if (ret == 0) status = State.PAIRED;
            else if (ret == TlsWantRead || ret == TlsWantWrite) return;
            else
            {
               reset();
               return;
            }
         }
      }

      if (isSendFile)
      {
         if (file.eof && sendBuffer.length == 0)
         {
            unsetWorker();

            if (requestToProcess !is null && requestToProcess.isValid)
                  Communicator.pushToWaitingList(this);

            if (!isKeepAlive)
               reset();

            return;
         }
         else if (sendBuffer.length > 0)
         {
            buffer_again: immutable sent = sktSend(sendBuffer.array);

            if (sent == Socket.ERROR)
            {
               if (sktInterrupted) goto buffer_again;

               if(!sktWouldBlock)
               {
                  log("Socket Error");
                  reset();
                  return;
               }

               debug warning("Blocked buffer");
               return;
            }
            else
            {
               auto notsent = sendBuffer.length() - sent;
               lastSend = now;

               if (notsent > 0)
               {
                  import std.algorithm : copy;
                  copy(sendBuffer.array[sent..$], sendBuffer.array[0..notsent]);
                  sendBuffer.length = notsent;
               }
               else sendBuffer.clear();
            }

            // Refill buffer is not so full
            if (sendBuffer.length < DEFAULT_BUFFER_SIZE)
            {
               if (!file.eof)
               {
                  char[DEFAULT_BUFFER_SIZE] buffer = void;
                  char[] read;
                  try { read = file.rawRead(buffer); }
                  catch (Exception e) { warning("Error reading file: ", e.msg); reset(); return; }

                  if (read.length > 0)
                     sendBuffer.append(read);
               }
            }

         }
      }
      else
      {
         auto maxToSend = bufferSent + DEFAULT_BUFFER_SIZE;
         if (maxToSend > sendBuffer.length) maxToSend = sendBuffer.length;

         if (maxToSend == 0)
            return;

         again: immutable sent = sktSend(sendBuffer.array[bufferSent..maxToSend]);

         if (sent >= 0)
         {
            bufferSent += sent;
            responseSent += sent;
            lastSend = now;

            if(bufferSent == sendBuffer.length)
            {

               if(hasBuffer)
               {
                  hasBuffer = false;

                  static if (serverino.common.Backend == BackendType.EPOLL)
                     Daemon.epollEditSocket(clientSktHandle, EPOLLIN, cast(void*) this);
                  else static if (serverino.common.Backend == BackendType.KQUEUE)
                  {
                     Daemon.addKqueueChange(clientSktHandle, EVFILT_WRITE, EV_DELETE | EV_DISABLE, cast(void*) this);
                     Daemon.addKqueueChange(clientSktHandle, EVFILT_READ, EV_ADD | EV_ENABLE, cast(void*) this);
                  }
               }

               bufferSent = 0;
               sendBuffer.clear();

               // If the response is completed, unset the worker
               // and if the client is not keep alive, reset the communicator
               if (completed())
               {
                  unsetWorker();

                  if (requestToProcess !is null && requestToProcess.isValid)
                        Communicator.pushToWaitingList(this);

                  if (!isKeepAlive)
                  {
                     // Proactively half-close the write side for connection: close
                     version(serverino_enable_https)
                     {
                        if (tlsStream is null) clientSkt.shutdown(SocketShutdown.SEND);
                     }
                     else clientSkt.shutdown(SocketShutdown.SEND);
                     reset();
                  }
               }
            }

         }
         else
         {
            if (sktInterrupted) goto again;

            if(!sktWouldBlock)
            {
               log("Socket Error");
               reset();
               return;
            }
         }

      }
   }

   void writeFile(scope char[] data, bool deleteOnClose)
   {
      import std.string : indexOf, strip;

      if (clientSkt is null)
      {
         reset();
         return;
      }

      // Get the file name from the data, after the http headers
      auto headers = data[0..data.indexOfSeparator + 4];
      auto fileName = data[headers.length..$].strip;

      // Open the file
      try { file = File(fileName, "rb"); }
      catch(Exception e) { file = File.init; warning("Error opening file: ", e.msg); }

      if (!file.isOpen)
      {
         sktSend("HTTP/1.0 404 Not Found\r\n\r\n");
         reset();
         return;
      }

      if (deleteOnClose)
         fileToDelete = fileName.to!string;

      responseLength = cast(size_t)(file.size + headers.length);

      sendBuffer.append(headers);

      hasBuffer = true;
      lastSend = now;

      static if(serverino.common.Backend == BackendType.EPOLL)
         Daemon.epollEditSocket(clientSktHandle, EPOLLIN | EPOLLOUT, cast(void*) this);
      else static if(serverino.common.Backend == BackendType.KQUEUE)
      {
         Daemon.addKqueueChange(clientSktHandle, EVFILT_READ, EV_DELETE | EV_DISABLE, cast(void*) this);
         Daemon.addKqueueChange(clientSktHandle, EVFILT_WRITE, EV_ADD | EV_ENABLE, cast(void*) this);
      }

      onWriteAvailable();
   }

   // Queue data we couldn't send yet, and ask the event loop to wake us up
   // as soon as the socket is writable again.
   private void bufferAndWaitForWrite(scope const char[] data)
   {
      sendBuffer.append(data);

      hasBuffer = true;
      lastSend = now;

      static if(serverino.common.Backend == BackendType.EPOLL)
         Daemon.epollEditSocket(clientSktHandle, EPOLLIN | EPOLLOUT, cast(void*) this);
      else static if(serverino.common.Backend == BackendType.KQUEUE)
      {
         Daemon.addKqueueChange(clientSktHandle, EVFILT_READ, EV_DELETE | EV_DISABLE, cast(void*) this);
         Daemon.addKqueueChange(clientSktHandle, EVFILT_WRITE, EV_ADD | EV_ENABLE, cast(void*) this);
      }
   }

   // Try to write the data to the client socket, it buffers the data if the socket is not ready
   void write(scope char[] data)
   {
      if (clientSkt is null)
      {
         reset();
         return;
      }

      if (sendBuffer.length == 0)
      {
         again: auto sent = sktSend(data);

         if (sent >= 0)
         {
            responseSent += sent;
            if (sent < data.length)
               bufferAndWaitForWrite(data[sent..data.length]);

            // If the response is completed, unset the worker
            // and if the client is not keep alive, reset the communicator
            else if (completed())
            {
               unsetWorker();

               if (requestToProcess !is null && requestToProcess.isValid)
                  Communicator.pushToWaitingList(this);

               if (!isKeepAlive)
               {
                  // Proactively half-close the write side for connection: close
                  version(serverino_enable_https)
                  {
                     if (tlsStream is null) clientSkt.shutdown(SocketShutdown.SEND);
                  }
                  else clientSkt.shutdown(SocketShutdown.SEND);
                  reset();
               }
            }
         }
         else
         {
            if (sktInterrupted) goto again;

            if(!sktWouldBlock)
            {
               log("Socket error on write. ", lastSocketError);
               reset();
               return;
            }

            // Nothing could be written: the socket buffer is full. Queue everything
            // and wait for a write event, otherwise nobody would ever flush it.
            else bufferAndWaitForWrite(data);
         }
      }
      else
      {
         sendBuffer.append(data);
         onWriteAvailable();
      }
   }

   version(serverino_enable_https)
   {
      // Events wanted on a socket
      struct Interest
      {
         bool read  = false;
         bool write = false;
      }

      // The websocket process is ready: from now on we only move bytes between it and the client.
      void startWebSocketPump(Socket proxy)
      {
         proxySkt = proxy;
         proxySktHandle = proxy.handle;
         proxySkt.blocking = false;

         status = State.WEBSOCKET;

         clientInterest = Interest(true, false);
         proxyInterest = Interest.init;
         setInterest(proxySktHandle, proxyInterest, Interest(true, false));
      }

      /+ Client (TLS) <-> websocket process (plain). Both sockets are non-blocking and can take
       + only a part of the data: the rest is kept aside, and until it's sent nothing more is
       + read from the other side.
      +/
      private void pumpWebSocket()
      {
         ubyte[DEFAULT_BUFFER_SIZE] buffer = void;

         // Bounded: a busy websocket must not keep the event loop for itself.
         foreach(_; 0..16)
         {
            bool moved = false;

            // Client -> websocket process
            if (pumpToWorker.length == 0)
            {
               immutable received = tlsStream.read(buffer);

               if (received > 0) { pumpToWorker.append(buffer[0..received]); moved = true; }
               else if (received == 0 || !tlsStream.wouldBlock) { reset(); return; }
            }

            if (pumpToWorker.length > 0)
            {
               immutable sent = proxySkt.send(pumpToWorker.array);

               if (sent > 0) { consume(pumpToWorker, sent); moved = true; }
               else if (!wouldHaveBlocked) { reset(); return; }
            }

            // Websocket process -> client
            if (pumpToClient.length == 0)
            {
               immutable received = proxySkt.receive(buffer);

               if (received > 0) { pumpToClient.append(buffer[0..received]); moved = true; }
               else if (received == 0 || !wouldHaveBlocked) { reset(); return; }
            }

            if (pumpToClient.length > 0)
            {
               immutable sent = tlsStream.write(pumpToClient.array);

               if (sent > 0) { consume(pumpToClient, sent); moved = true; }
               else if (!tlsStream.wouldBlock) { reset(); return; }
            }

            if (!moved) break;
         }

         setInterest(clientSktHandle, clientInterest, Interest(pumpToWorker.length == 0, pumpToClient.length > 0));
         setInterest(proxySktHandle, proxyInterest, Interest(pumpToClient.length == 0, pumpToWorker.length > 0));
      }

      private static void consume(ref DataBuffer!ubyte buffer, size_t sent)
      {
         import core.stdc.string : memmove;

         immutable left = buffer.length - sent;
         if (left > 0) memmove(buffer.array.ptr, buffer.array.ptr + sent, left);
         buffer.length = left;
      }

      // The select backend reads the interests by itself, on every turn.
      private void setInterest(socket_t s, ref Interest current, Interest wanted)
      {
         if (current == wanted) return;

         static if (serverino.common.Backend == BackendType.EPOLL)
         {
            immutable events = (wanted.read ? EPOLLIN : 0) | (wanted.write ? EPOLLOUT : 0);

            // With no events epoll would still report a hangup, again and again: take it out.
            if (events == 0) Daemon.epollRemoveSocket(s);
            else if (current == Interest.init) Daemon.epollAddSocket(s, events, cast(void*) this);
            else Daemon.epollEditSocket(s, events, cast(void*) this);
         }
         else static if (serverino.common.Backend == BackendType.KQUEUE)
         {
            if (current.read != wanted.read)
               Daemon.addKqueueChange(s, EVFILT_READ, wanted.read ? (EV_ADD | EV_ENABLE) : EV_DELETE, cast(void*) this);

            if (current.write != wanted.write)
               Daemon.addKqueueChange(s, EVFILT_WRITE, wanted.write ? (EV_ADD | EV_ENABLE) : EV_DELETE, cast(void*) this);
         }

         current = wanted;
      }
   }

   private void discardInput()
   {
      ubyte[DEFAULT_BUFFER_SIZE] buffer = void;
      immutable received = sktReceive(buffer);

      if (received > 0 || (received < 0 && (sktInterrupted || sktWouldBlock))) return;
      reset();
   }

   // Read the data from the client socket and parse the incoming data
   void onReadAvailable()
   {
      import std.string: indexOf;

      version(serverino_enable_https)
      {
         if (status == State.HANDSHAKING)
         {
            auto ret = tlsStream.handshake();

            // All done. Let's continue.
            if (ret == 0) status = State.PAIRED;

             // Need more data or need to write data
            else if (ret == TlsWantRead || ret == TlsWantWrite) return;
            
            // Generic error. (for example: browser do not accept provided certificate)
            else
            {
               reset();
               return;
            }
         }

         if (status == State.WEBSOCKET)
         {
            pumpWebSocket();
            return;
         }
      }

      // The last request of this connection has been read (connection: close): whatever comes
      // next is ignored, we only want to know if the client leaves.
      if (status == State.READY)
      {
         discardInput();
         return;
      }

      // Create a new request if the current one is completed
      if (status == State.PAIRED || status == State.KEEP_ALIVE)
      {
         // Queue a new request
         if (requestToProcess is null) requestToProcess = ProtoRequest.acquire();
         else
         {
            // Append to the tail: the head may still be waiting for a worker
            ProtoRequest tmp = requestToProcess;
            while(tmp.next !is null)
               tmp = tmp.next;

            tmp.next = ProtoRequest.acquire();
         }

         status = State.READING_HEADERS;
      }

      // The request being read is always the last one in the queue.
      // The ones before it are complete and waiting for a worker.
      ProtoRequest request = requestToProcess;
      while(request.next !is null)
         request = request.next;

      char[DEFAULT_BUFFER_SIZE] buffer = void;
      ptrdiff_t bytesRead = 0;

      // Read the data from the client socket if it's not buffered
      // Set the requestDatareceived flag to true if the first data is read to check for timeouts
      again: bytesRead = sktReceive(buffer);
      lastRecv = now;

      if (bytesRead > 0)
      {
         if (requestDataReceived == false) requestDataReceived = true;

         auto bufferRead = buffer[0..bytesRead];

         // If there's leftover data from the previous read, append it to the current buffer
         if (leftover.length)
         {
            bufferRead = leftover ~ bufferRead;
            leftover.length = 0;
         }

         bool tryParse = true;
         while(tryParse)
         {
            // This is set to true if there's more data to parse after the current request (probably a pipelined request)
            bool hasMoreDataToParse = false;

            // Another cycle is needed if there's more data to parse or a body to read
            tryParse = false;

            // We are still waiting for the headers to be completed
            if (status == State.READING_HEADERS)
            {

               auto headersEnd = bufferRead.indexOfSeparator;

               enum MAX_HEADERS_SIZE = 16*1024; // This should be enough for the headers

               // Are the headers completed?
               if (headersEnd >= 0 && headersEnd < MAX_HEADERS_SIZE)
               {

                  // Extra data after the headers is stored in the leftover buffer
                  request.data ~= bufferRead[0..headersEnd];
                  leftover = bufferRead[headersEnd+4..$].dup;

                  // The headers are completed
                  bufferRead.length = 0;
                  request.isValid = true;

                  version(serverino_enable_https) request.isSecure = (tlsStream !is null);

                  auto firstLine = request.data.indexOfNewline;

                  // HACK: A single line (http 1.0?) request.
                  if (firstLine < 0)
                  {
                     firstLine = request.data.length;
                     request.data ~= "\r\n";
                  }

                  if (firstLine < DaemonToWorkerHeader.sizeof + 14)
                  {
                     request.isValid = false;
                     sktSend("HTTP/1.0 400 Bad Request\r\n\r\n");
                     debug warning("Bad Request. Request line too short.");
                     reset();
                     return;
                  }

                  import std.algorithm : splitter;

                  auto fields = request.data[DaemonToWorkerHeader.sizeof..firstLine].splitter(' ');
                  size_t popped = 0;

                  if (!fields.empty)
                  {
                     request.method = fields.front;
                     fields.popFront;
                     popped++;
                  }

                  if (!fields.empty)
                  {
                     request.uri = fields.front;
                     fields.popFront;
                     popped++;
                  }

                  if (!fields.empty)
                  {
                     request.httpVersion = cast(ProtoRequest.HttpVersion)fields.front;
                     fields.popFront;
                     popped++;
                  }

                  // HTTP version must be 1.0 or 1.1
                  if (request.httpVersion != ProtoRequest.HttpVersion.HTTP_10 && request.httpVersion != ProtoRequest.HttpVersion.HTTP_11)
                  {
                     request.isValid = false;
                     sktSend("HTTP/1.0 400 Bad Request\r\n\r\n");
                     debug warning("Bad Request. Http version unknown.");
                     reset();
                     return;
                  }

                  if (popped != 3 || !fields.empty)
                  {
                     request.isValid = false;
                     sktSend("HTTP/1.0 400 Bad Request\r\n\r\n");
                     debug warning("Bad Request. Malformed request line.");
                     reset();
                     return;
                  }

                  if (request.uri.length == 0 || request.uri[0] != '/')
                  {
                     request.isValid = false;
                     sktSend("HTTP/1.0 400 Bad Request\r\n\r\n");
                     debug warning("Bad Request. Absolute uri?");
                     reset();
                     return;
                  }

                  static DataBuffer!char hdrs = DataBuffer!char(MAX_HEADERS_SIZE+2);
                  hdrs.clear();

                  bool contentLengthSeen = false;
                  bool transferEncodingSeen = false;

                  // Parse headers for 100-continue, content-length and connection
                  foreach(ref char[] row; request.data[firstLine+2..$].newlineSplitter)
                  {

                     auto headerColon = row.indexOf(':');

                     if (headerColon < 0)
                     {
                        request.isValid = false;
                        break;
                     }

                     // Headers keys are case insensitive, so we lowercase them
                     // Only the value is stripped: spaces around the name are not allowed (RFC 9112 §5.1)
                     char[] key = row[0..headerColon];
                     char[] value = row[headerColon+1..$].stripBlanks;

                     // Fast way to lowercase the key. Header names must be tokens (RFC 9110 §5.6.2).
                     foreach(ref k; key)
                     {
                        if (!isTokenChar(k))
                        {
                           request.isValid = false;
                           break;
                        }
                        else if (k >= 'A' && k <= 'Z')
                        k |= 32;
                     }

                     // Values: no CR, LF, NUL or other controls. Outside ASCII, valid UTF-8 only.
                     bool isAscii = true;
                     foreach(ref k; value)
                     {
                        if (k == 0x7F || (k < 0x20 && k != '\t'))
                        {
                           request.isValid = false;
                           break;
                        }
                        else if (k >= 0x80) isAscii = false;
                     }

                     if (!isAscii)
                     {
                        import std.utf : validate;
                        try validate(value);
                        catch (Exception e) request.isValid = false;
                     }

                     if (key.length == 0 || !request.isValid)
                     {
                        request.isValid = false;
                        break;
                     }

                     // The daemon injects this header itself: drop the one sent by the client,
                     // otherwise it would silently override ours on the worker side.
                     if (config.withRemoteIp && key == "x-remote-ip") continue;

                     // 100-continue
                     if (key == "expect" && value.length == 12 && value[0..4] == "100-") request.expect100 = true;
                     else if (key == "connection")
                     {
                        import std.uni: sicmp;
                        import std.string : CaseSensitive;

                        if (sicmp(value, "keep-alive") == 0) request.connection = ProtoRequest.Connection.KeepAlive;
                        else if (sicmp(value, "close") == 0) request.connection = ProtoRequest.Connection.Close;
                        else if (value.indexOf("upgrade", CaseSensitive.no) >= 0) request.connection = ProtoRequest.Connection.Upgrade;
                        else request.connection = ProtoRequest.connection.Unknown;
                     }
                     else if (key == "transfer-encoding") transferEncodingSeen = true;
                     else
                     {
                        if (key == "content-length")
                        {
                           if (value.length == 0)
                           {
                              request.isValid = false;
                              break;
                           }

                           size_t parsedLength = 0;
                           foreach (c; value)
                           {
                              if (c < '0' || c > '9')
                              {
                                 request.isValid = false;
                                 break;
                              }

                              if (parsedLength > (size_t.max - (c - '0')) / 10)
                              {
                                 request.isValid = false;
                                 break;
                              }

                              parsedLength = parsedLength * 10 + (c - '0');
                           }

                           // Repeated content-length headers must agree (RFC 9112 §6.3)
                           if (contentLengthSeen && parsedLength != request.contentLength)
                           {
                              request.isValid = false;
                              break;
                           }

                           contentLengthSeen = true;
                           request.contentLength = parsedLength;
                        }
                     }

                     hdrs.append(key, [':'], value, ['\r', '\n']);
                  }

                  hdrs.append(['\r', '\n']);

                  request.data.length = firstLine+2 + hdrs.length;

                  // If required by configuration, add the remote ip to the headers
                  // It is disabled by default, as it is a slow operation and it is not always needed
                  string ra = string.init;
                  if(config.withRemoteIp)
                  {
                     // The client may already be gone (ENOTCONN): that must not take down the daemon
                     try ra = "x-remote-ip:" ~ clientSkt.remoteAddress().toAddrString() ~ "\r\n";
                     catch (Exception e)
                     {
                        reset();
                        return;
                     }

                     request.data.length += ra.length;
                     request.data[firstLine+2..firstLine+2+ra.length] = ra;
                  }

                  request.data[firstLine+2+ra.length..$] = hdrs.array;

                  if (request.isValid == false)
                  {
                     sktSend("HTTP/1.0 400 Bad Request\r\n\r\n");
                     debug warning("Bad Request. Malformed request.");
                     reset();
                     return;
                  }

                  // Chunked (or any other) transfer coding is not supported: reject it instead of
                  // parsing the body as the next pipelined request (request smuggling).
                  if (transferEncodingSeen)
                  {
                     sktSend("HTTP/1.0 501 Not Implemented\r\n\r\n");
                     debug warning("Transfer-Encoding not supported.");
                     reset();
                     return;
                  }

                  // Keep alive is the default for HTTP/1.1, close for HTTP/1.0
                  if (request.connection == ProtoRequest.Connection.Unknown)
                  {
                     if (request.httpVersion == ProtoRequest.HttpVersion.HTTP_11) request.connection = ProtoRequest.Connection.KeepAlive;
                     else request.connection = ProtoRequest.Connection.Close;
                  }

                  request.headersLength = request.data.length;

                  // If the request has a body, we need to read it
                  if (request.contentLength != 0)
                  {
                     // Written this way to avoid overflowing with a huge content-length
                     if (request.headersLength > config.maxRequestSize || request.contentLength > config.maxRequestSize - request.headersLength)
                     {
                        sktSend("HTTP/1.0 413 Request Entity Too Large\r\n\r\n");
                        reset();
                        return;
                     }

                     request.data.reserve(request.headersLength + request.contentLength);
                     request.isValid = false;
                     tryParse = true;
                     status = State.READING_BODY;

                     // If required, we send the 100-continue response now
                     if (request.expect100)
                        sktSend(cast(char[])(request.httpVersion ~ " 100 continue\r\n\r\n"));
                  }
                  else
                  {
                     // No body, we can process the request
                     requestDataReceived = false; // Request completed, we can reset the timeout
                     hasMoreDataToParse = leftover.length > 0;

                     if(request == requestToProcess && worker is null)
                        pushToWaitingList(this);

                     if (request.connection == ProtoRequest.Connection.KeepAlive) status = State.KEEP_ALIVE;
                     else status = State.READY;

                  }
               }
               // Max 16k of headers
               else if (bufferRead.length >= MAX_HEADERS_SIZE)
               {
                  sktSend("HTTP/1.0 431 Request Header Fields Too Large\r\n\r\n");
                  reset();
                  return;
               }
               else leftover = bufferRead.dup;

            }
            else if (status == State.READING_BODY)
            {
               // We are reading the body of the request
               request.data ~= leftover;
               request.data ~= bufferRead;

               leftover.length = 0;
               bufferRead.length = 0;

               if (request.data.length >= request.headersLength + request.contentLength)
               {
                  // We read the whole body, process the request

                  requestDataReceived = false; // Request completed, we can reset the timeout

                  leftover = request.data[request.headersLength + request.contentLength..$].dup;
                  request.data = request.data[0..request.headersLength + request.contentLength];
                  request.isValid = true;

                  if(request == requestToProcess && worker is null)
                     pushToWaitingList(this);

                  hasMoreDataToParse = leftover.length > 0;

                  if (request.connection == ProtoRequest.Connection.KeepAlive) status = State.KEEP_ALIVE;
                  else status = State.READY;

               }
            }

            if (hasMoreDataToParse)
            {
               // There's a (partial) new request in the buffer, we need to create a new request
               request.next = ProtoRequest.acquire();
               request = request.next;
               status = State.READING_HEADERS;

               bufferRead = leftover.dup;
               leftover.length = 0;

               // We try to parse the new request immediately
               tryParse = true;
            }
         }
      }
      else if (bytesRead == 0)
      {
         // Connection closed.
         status = State.READY;
         reset();
         return;
      }
      else
      {
         if (sktInterrupted) goto again;

         if(!sktWouldBlock)
         {
            status = State.READY;

            version(Posix)
            {
               import core.stdc.errno : errno, ECONNRESET;
               if (errno != ECONNRESET) log("Socket error on read. ", lastSocketError);
               else debug log("Socket error on read. ", lastSocketError);
            }
            else debug log("Socket error on read. ", lastSocketError);

            reset();
         }

         return;
      }


   }

   bool isWaiting() { return execWaitingListFront is this || prevWaiting !is null; }

   pragma(inline, true)
   static void pushToWaitingList(Communicator c)
   {

      // if it is already in the list, we don't add it again
      if ( execWaitingListFront == c || c.prevWaiting !is null)
      {
         return;
      }

      if (execWaitingListFront is null)
      {
         execWaitingListFront = c;
         execWaitingListBack = c;
      }
      else
      {
         execWaitingListBack.nextWaiting = c;
         c.prevWaiting = execWaitingListBack;
         execWaitingListBack = c;
      }
   }


   pragma(inline, true)
   static Communicator popFromWaitingList()
   {
      assert (execWaitingListFront !is null);

      auto c = execWaitingListFront;
      execWaitingListFront = c.nextWaiting;

      if (execWaitingListFront is null) execWaitingListBack = null;
      else execWaitingListFront.prevWaiting = null;

      c.nextWaiting = null;
      assert(c.prevWaiting is null);
      return c;
   }

   pragma(inline, true)
   private ptrdiff_t sktReceive(void[] buffer)
   {
      version(serverino_enable_https) if (tlsStream !is null) return tlsStream.read(cast(ubyte[])buffer);
      return clientSkt.receive(buffer);
   }

   pragma(inline, true)
   private ptrdiff_t sktSend(const(void)[] buffer)
   {
      version(serverino_enable_https) if (tlsStream !is null) return tlsStream.write(cast(const(ubyte)[])buffer);
      return clientSkt.send(buffer);
   }

   // Http timeout: tell the client (through TLS, if any) and drop the connection.
   package void closeOnTimeout()
   {
      if (requestDataReceived && status != State.HANDSHAKING)
      {
         debug warning("Connection closed. [REASON: http timeout]");
         sktSend("HTTP/1.0 408 Request Timeout\r\n\r\n");
      }

      reset();
   }

   // Did the last sktSend()/sktReceive() fail just because it would have blocked?
   // On TLS errno means nothing: ask the stream.
   private bool sktWouldBlock()
   {
      version(serverino_enable_https) if (tlsStream !is null) return tlsStream.wouldBlock;
      return wouldHaveBlocked;
   }

   // Was the last plain sktSend()/sktReceive() interrupted by a signal? (never on TLS: errno is stale there)
   private bool sktInterrupted()
   {
      version(serverino_enable_https) if (tlsStream !is null) return false;

      version(Posix)
      {
         import core.stdc.errno : errno, EINTR;
         return errno == EINTR;
      }
      else return false;
   }

   pragma(inline, true)
   private ptrdiff_t sktSend(string s)
   {
      return sktSend(cast(const(void)[])s);
   }

   DataBuffer!char   sendBuffer;
   size_t            bufferSent;

   bool              hasBuffer = false; // Used only on EPOLL and KQUEUE

   bool              requestDataReceived;
   bool              isKeepAlive;
   bool              isSendFile        = false;
   string            fileToDelete      = null;
   File              file;

   size_t            responseSent;
   size_t            responseLength;

   Socket            clientSkt;
   socket_t          clientSktHandle = socket_t.max;  // For KQUEUE and EPOLL, we need to keep the socket handle

   ProtoRequest      requestToProcess;
   WorkerInfo        worker;
   char[]            leftover;

   CoarseTime        lastRecv    = CoarseTime.zero;
   CoarseTime        lastRequest = CoarseTime.zero;
   CoarseTime        lastSend    = CoarseTime.zero;   // Last progress of a buffered response

   // TLS support
   version(serverino_enable_https)
   {
      TlsStream         tlsStream = null;
      Socket            proxySkt = null;    // Internal socket for worker proxying (HTTPS)
      socket_t          proxySktHandle = socket_t.max;

      DataBuffer!ubyte  pumpToClient;       // Read from the websocket process, not sent yet
      DataBuffer!ubyte  pumpToWorker;       // Read from the client, not sent yet
      Interest          clientInterest;     // What we asked the event loop for, once it's a websocket
      Interest          proxyInterest;
   }

   Communicator      next = null;
   Communicator      prev = null;

   Communicator      nextWaiting = null;
   Communicator      prevWaiting = null;

   static Communicator  alives   = null; // Communicators with a client socket assigned
   static Communicator  deads    = null;  // Communicators without a client socket assigned

   static Communicator  execWaitingListFront = null; // Communicators waiting for a worker
   static Communicator  execWaitingListBack = null; // Communicators waiting for a worker

   Communicator.State    status;
}
