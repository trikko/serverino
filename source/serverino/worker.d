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

module serverino.worker;

import serverino.common;
import serverino.config;
import serverino.interfaces;
import std.experimental.logger : log, warning, fatal, critical;
import std.process : environment;
import std.stdio : FILE;
import std.socket : Socket, AddressFamily, SocketType, SocketOption, SocketOptionLevel, SocketShutdown, wouldHaveBlocked;
import std.datetime : seconds;
import std.string : toStringz, indexOf, strip, toLower;

version(Posix)
{
   import core.sys.posix.sys.types : gid_t;

   // Not in druntime's POSIX bindings (setgroups isn't POSIX)
   version(linux) private extern(C) int setgroups(size_t size, const(gid_t)* list) nothrow @nogc;
   else private extern(C) int setgroups(int size, const(gid_t)* list) nothrow @nogc;
}
import std.algorithm : splitter, startsWith, map;
import std.range : assumeSorted;
import std.format : format;
import std.conv : to;
import core.atomic : cas, atomicLoad, atomicStore;

extern(C) int dup2(int a, int b);
extern(C) int fileno(FILE *stream);

version(Posix) import std.socket : UnixAddress;

struct Worker
{
   static:

   void sendPayload(ref WorkerPayload wp)
   {
      import serverino.databuffer : DataBuffer;
      static DataBuffer!char packet;

      packet.clear();
      packet.append((cast(char*)&wp)[0..wp.sizeof]);
      packet.append(output._internal._headersBuffer.array);
      packet.append(output._internal._sendBuffer.array);

      channel.send(packet.array);
   }

   /+ On Windows, close the channel only once the daemon has read what we sent. If there are
    + requests queued for us (worker backlog) we never read, closing the socket resets the
    + connection and the daemon can lose the data it has not read yet: the 504, for example.
    + On FIN the daemon closes its end, so the wait is short. (RCVTIMEO bounds it anyway)
    + On POSIX the daemon reads what we sent before seeing the reset: nothing to wait for.
    +/
   void closeChannelGracefully()
   {
      version(Windows)
      {
         channel.shutdown(SocketShutdown.SEND);

         ubyte[4096] buffer = void;
         while(channel.receive(buffer) > 0) { }
      }

      channel.close();
   }

   void wake(WorkerHooks h)
   {
      hooks = h;

      import std.conv : to;
      import std.format : format;
      import std.process : thisProcessID;
      import std.path : baseName;
      import core.runtime : Runtime;
      import std.datetime : msecs;
      import std.experimental.logger : LogLevel, Logger, sharedLog;

      WorkerConfig cfg = WorkerConfig();
      cfg.maxRequestTime = environment.get("SERVERINO_WORKER_CONFIG_MAX_REQUEST_TIME").to!ulong.msecs;
      cfg.maxHttpWaiting = environment.get("SERVERINO_WORKER_CONFIG_MAX_HTTP_WAITING").to!ulong.msecs;
      cfg.maxWorkerLifetime = environment.get("SERVERINO_WORKER_CONFIG_MAX_WORKER_LIFETIME").to!ulong.msecs;
      cfg.maxWorkerIdling = environment.get("SERVERINO_WORKER_CONFIG_MAX_WORKER_IDLING").to!ulong.msecs;
      cfg.maxDynamicWorkerIdling = environment.get("SERVERINO_WORKER_CONFIG_MAX_DYNAMIC_WORKER_IDLING").to!ulong.msecs;
      cfg.keepAlive = environment.get("SERVERINO_WORKER_CONFIG_KEEP_ALIVE") == "1";
      cfg.user = environment.get("SERVERINO_WORKER_CONFIG_USER");
      cfg.group = environment.get("SERVERINO_WORKER_CONFIG_GROUP");
      cfg.serverSignature = environment.get("SERVERINO_WORKER_CONFIG_ENABLE_SERVER_SIGNATURE") == "1";

      (cast(Logger)sharedLog).logLevel = environment.get("SERVERINO_WORKER_CONFIG_LOG_LEVEL").to!LogLevel;

      WorkerConfigPtr config = &cfg;

      isDynamic = environment.get("SERVERINO_DYNAMIC_WORKER") == "1";
      daemonProcess = new ProcessInfo(environment.get("SERVERINO_DAEMON_PID").to!int);

      version(Posix)
      {
         auto base = baseName(Runtime.args[0]);

         setProcessName
         (
            [
               base ~ " / worker [daemon: " ~ environment.get("SERVERINO_DAEMON_PID") ~ "]",
               base ~ " / worker",
               base ~ " [WK]"
            ]
         );
      }

      version(linux) auto socketAddress = new UnixAddress("\0%s".format(environment.get("SERVERINO_SOCKET")));
      else
      {
         import std.path : buildPath;
         import std.file : tempDir;
         auto socketAddress = new UnixAddress(buildPath(tempDir, environment.get("SERVERINO_SOCKET")));
      }

      channel = new Socket(AddressFamily.UNIX, SocketType.STREAM);
      channel.connect(socketAddress);
      channel.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 1.seconds);
      channel.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDBUF, 64*1024);
      channel.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVBUF, 64*1024);

      version(Windows) { }
      else channel.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVLOWAT, 1);

      ubyte[1] ack = ['\0'];
      channel.send(ack);

      request._internal = new Request.RequestImpl();
      output._internal = new Output.OutputImpl();

      version(Windows)
      {
         log("Worker started.");
      }
      else
      {
         import core.sys.posix.pwd;
         import core.sys.posix.grp;
         import core.sys.posix.unistd;
         import core.stdc.string : strlen;

         // Resolve everything first: the lookups may need privileges we're about to drop.
         bool changeGroup = false;
         bool changeUser = false;
         gid_t newGid;
         uid_t newUid;

         if (config.group.length > 0)
         {
            auto gi = getgrnam(config.group.toStringz);
            if (gi is null) fatal("Can't find group ", config.group);
            newGid = gi.gr_gid;
            changeGroup = true;
         }

         if (config.user.length > 0)
         {
            auto pw = getpwnam(config.user.toStringz);
            if (pw is null) fatal("Can't find user ", config.user);
            newUid = pw.pw_uid;
            changeUser = true;

            // No group given: use the user's primary group, not the one of the daemon (root?)
            if (!changeGroup)
            {
               newGid = pw.pw_gid;
               changeGroup = true;
            }
         }

         // Order matters: supplementary groups and gid can't be changed after setuid().
         if (changeGroup)
         {
            // Drop the supplementary groups inherited from the daemon (e.g. root's gid 0).
            if (geteuid() == 0 && setgroups(1, &newGid) != 0)
               fatal("Can't drop supplementary groups (setgroups failed)");

            if (setgid(newGid) != 0)
               fatal("Can't switch to group ", newGid, " (setgid failed)");
         }

         if (changeUser)
         {
            if (setuid(newUid) != 0)
               fatal("Can't switch to user ", config.user, " (setuid failed)");

            // If we were root, getting it back must be impossible now.
            if (newUid != 0 && setuid(0) == 0)
               fatal("Privileges were not dropped: setuid(0) still works");
         }

         auto ui = getpwuid(getuid());
         auto gr = getgrgid(getgid());

         if (ui is null || gr is null) log("Worker started. (user=", getuid(), " group=", getgid(), ")");
         else if (ui.pw_uid == 0) critical("Worker running as root. Is this intended? Set user/group from config to run worker as unprivileged user.");
         else log("Worker started. (user=", ui.pw_name[0..ui.pw_name.strlen], " group=", gr.gr_name[0..gr.gr_name.strlen], ")");

      }

      // Prevent read from stdin
      {
         import std.stdio : stdin, fopen;
         import core.stdc.stdio : fclose;

         version(Windows)  auto nullSink = fopen("NUL", "r");
         version(Posix)    auto nullSink = fopen("/dev/null", "r");

         assert(nullSink !is null, "Too many open files. Can't open the null device.");
         auto ret = dup2(fileno(nullSink), fileno(stdin.getFP));
         assert(ret != -1, "Too many open files. Can't redirect stdin to /dev/null.");

         // stdin is a copy now: this one is not needed anymore
         fclose(nullSink);
      }

      hooks.start();

      import std.string : chomp;

      import core.thread : Thread;
      import core.stdc.stdlib : exit;
      __gshared bool justSent = false;

      new Thread({

         Thread.getThis().isDaemon = true;
         Thread.getThis().priority = Thread.PRIORITY_MIN;

         while(true)
         {
            Thread.yield();

            CoarseTime st = atomicLoad(processedStartedAt);

            if (st != CoarseTime.zero)
            {
               auto timeout = output._internal._maxRequestTime;
               if (timeout == 0.seconds) timeout = config.maxRequestTime;

               if (timeout > 0.seconds && CoarseTime.currTime - st > timeout)
                  break;
            }

            Thread.sleep(1.seconds);
         }

         warning("Killing worker. [REASON: request timeout]");

         if (cas(&justSent, false, true))
         {
            WorkerPayload wp;

            output._internal.clear();
            output.status = 504;
            output._internal.buildHeaders();
            wp.flags = WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
            atomicStore(processedStartedAt, CoarseTime.zero);
            wp.contentLength = output._internal._headersBuffer.array.length + output._internal._sendBuffer.array.length;

            sendPayload(wp);
         }

         closeChannelGracefully();
         exit(0);
      }).start();

      startedAt = CoarseTime.currTime;
      while(true)
      {
         import std.string : chomp;

         justSent = false;
         output._internal.clear();
         request._internal.clear();

         ubyte[DEFAULT_BUFFER_SIZE] buffer = void;

         idlingAt = CoarseTime.currTime;

         import serverino.databuffer;

         uint size;
         uint requestFlags;
         uint bodyLength;
         bool sizeRead = false;
         ptrdiff_t recv = -1;
         static DataBuffer!ubyte data;
         static DataBuffer!ubyte header;
         static DataBuffer!ubyte carry;
         data.clear();
         header.clear();

         // With the worker backlog the daemon can send the next request while we are
         // still busy with this one: whatever came after it has been kept aside.
         header.append(carry.array);
         carry.clear();

         while(sizeRead == false || size > data.length)
         {
            if (sizeRead == false && header.length >= DaemonToWorkerHeader.sizeof)
            {
               auto hdr = *(cast(DaemonToWorkerHeader*)(header.array.ptr));
               size = hdr.length;
               requestFlags = hdr.requestFlags;
               bodyLength = hdr.bodyLength;
               data.reserve(size);
               data.append(header.array[DaemonToWorkerHeader.sizeof..$]);
               header.clear();
               sizeRead = true;
               continue;
            }

            while(true)
            {
               recv = channel.receive(buffer);

               // Ok, data received
               if (recv >= 0) break;

               // receive() returns -1 for any error: only a timeout (or a signal) means
               // that we just have to keep waiting.
               bool interrupted = false;
               version(Posix)
               {
                  import core.stdc.errno : errno, EINTR;
                  interrupted = (errno == EINTR);
               }

               // Recv timeout, check if we need to kill the worker
               if (wouldHaveBlocked || interrupted)
               {
                  immutable tm = CoarseTime.currTime;

                  if (tm - idlingAt > config.maxWorkerIdling) log("Shutting down worker. [REASON: maxWorkerIdling]");
                  else if (tm - startedAt > config.maxWorkerLifetime) log("Shutting down worker. [REASON: maxWorkerLifetime]");
                  else if (isDynamic && tm - idlingAt > config.maxDynamicWorkerIdling) log("Shutting down worker. [REASON: cooling down]");

                  // Its end of the socket could outlive it (on Windows a child process can
                  // inherit it): don't wait for the socket to tell us.
                  else if (daemonProcess.isTerminated()) log("Killing worker. [REASON: daemon is not running]");
                  else continue; // Nothing received, but still waiting for data
               }

               // Socket error
               else warning("Killing worker. [REASON: socket error]");

               // Exit the worker
               hooks.stop();
               channel.close();
               exit(0);
            }

            if (recv == 0) break;

            // The header is tiny, but on a stream socket it could still be split across two reads
            else if (sizeRead == false) header.append(buffer[0..recv]);
            else data.append(buffer[0..recv]);
         }

         if (sizeRead && data.length > size)
         {
            carry.append(data.array[size..$]);
            data.length = size;
         }

         // Nothing, or only part of a request, before the socket was closed: don't run the
         // endpoints on a truncated request.
         if(data.array.length == 0 || !sizeRead || data.array.length < size)
         {
            if (daemonProcess.isTerminated()) log("Killing worker. [REASON: daemon is not running]");
            else log("Killing worker. [REASON: socket closed?]");

            hooks.stop();
            channel.close();
            exit(0);
         }

         ++requestId;

         WorkerPayload wp = WorkerPayload
         (
            parseHttpRequest(config, data.array, requestFlags, bodyLength),
            output._internal._sendBuffer.array.length + output._internal._headersBuffer.array.length
         );

         if (cas(&justSent, false, true))
            sendPayload(wp);
      }


   }

   typeof(WorkerPayload.flags) parseHttpRequest(WorkerConfigPtr config, ubyte[] data, uint requestFlags, uint bodyLength)
   {

      scope(exit) {
         output._internal.buildHeaders();
         if (output._internal._zeroBody || output._internal._doNotSendBody)
            output._internal._sendBuffer.clear();
      }

      import std.utf : UTFException;

      version(debugRequest) log("-- START RECEIVING");
      try
      {
         size_t			contentLength = 0;

         char[]			method;
         char[]			path;
         char[]			httpVersion;

         char[]			requestLine;
         char[]			headers;

         headers = cast(char[]) data;
         auto headersEnd = headers.indexOfSeparator;

         bool valid = true;

         // Headers completed?
         if (headersEnd > 0)
         {
            version(debugRequest) log("-- HEADERS COMPLETED");

            headers.length = headersEnd;
            data = data[headersEnd+4..$];

            auto headersLines = headers.newlineSplitter;

            requestLine = headersLines.front;

            {
               auto fields = requestLine.splitter(' ');

               method = fields.front;
               fields.popFront;
               path = fields.front;
               fields.popFront;
               httpVersion = fields.front;

               static immutable string[] knownMethods = ["CONNECT", "DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT", "TRACE"];

               if (knownMethods.assumeSorted.contains(method) == false)
               {
                  debug warning("HTTP method unknown: ", method);
                  output._internal._httpVersion = (httpVersion == "HTTP/1.1")?HttpVersion.HTTP11:HttpVersion.HTTP10;
                  output._internal._zeroBody = true;
                  output.status = 400;
                  return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
               }
            }

            headersLines.popFront;

            contentLength = bodyLength;

            // If no content-length, we don't read body.
            if (contentLength == 0)
            {
               version(debugRequest) log("-- NO CONTENT LENGTH, SKIP DATA");
               data.length = 0;
            }

            else if (data.length >= contentLength)
            {
               version(debugRequest) log("-- DATA ALREADY READ.");
               data.length = contentLength;
            }
         }
         else return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;

         version(debugRequest) log("-- PARSING DATA");

         {
            import std.algorithm : max;
            import std.uni : sicmp;

            request._internal._requestId      = requestId;
            request._internal._httpVersion    = (httpVersion == "HTTP/1.1")?(HttpVersion.HTTP11):(HttpVersion.HTTP10);
            request._internal._data           = cast(char[])data;
            request._internal._rawHeaders     = cast(string)headers;
            request._internal._rawRequestLine = cast(string)requestLine;

            output._internal._httpVersion = request._internal._httpVersion;
            output._internal._signature = config.serverSignature;

            // path[0..pathLen] is the path, path[queryStart..queryEnd] the query string.
            // A fragment (#...) should never be sent by a client: if it is, it's dropped.
            size_t pathLen = path.length;
            size_t queryStart = path.length;
            size_t queryEnd = path.length;
            bool insidePath = true;

            foreach(i, const x; path)
            {
               if (x == '#')
               {
                  if (insidePath)
                  {
                     pathLen = i;
                     queryStart = i;
                  }

                  queryEnd = i;
                  break;
               }
               else if (insidePath && x == '?')
               {
                  pathLen = i;
                  queryStart = i+1;
                  insidePath = false;
               }
            }

            // Just to prevent uri attack like
            // GET /../../non_public_file
            auto normalize(string uri)
            {
               // Fast path for simple URIs without dots. 
               if (uri.indexOf('.') < 0)
               {
                  if (uri.startsWith("/")) return uri;
                  else return "/" ~ uri;
               }

               import std.range : retro, join;
               import std.algorithm : filter;
               import std.array : array;
               import std.typecons : tuple;
               size_t skips = 0;
               string norm = uri
                  .splitter('/')
                  .retro
                  .map!(
                     (x)
                     {
                        if (x == "..") skips++;
                        else if(x != ".")
                        {
                           if (skips == 0) return tuple(x, true);
                           else skips--;
                        }

                        return tuple(x, false);
                     }
                  )
                  .filter!(x => x[1] == true)
                  .map!(x => x[0])
                  .array
                  .retro
                  .join('/');

                  if (norm.startsWith("/")) return norm;
                  else return "/" ~ norm;
            }

            request._internal._path           = normalize(cast(string)path[0..pathLen]);
            request._internal._rawQueryString = cast(string)path[queryStart..queryEnd];
            request._internal._method         = cast(string)method;
            request._internal._isSecure       = (requestFlags & DaemonToWorkerHeader.Flags.SECURE) != 0;

            if (request._internal._method == "HEAD") output._internal._doNotSendBody = true;

            import std.uri : URIException;
            try { request._internal.process(); }
            catch (URIException e)
            {
               output.status = 400;
               output._internal._zeroBody = true;
               return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
            }

            import std.algorithm : canFind;

            // Websocket handling
            // ------------------
            if (
               sicmp(request.header.read("upgrade"), "websocket") == 0 &&
               request.header.read("connection").splitter(",").map!(x => x.strip.toLower).canFind("upgrade")
            )
            {
               immutable accepted = hooks.acceptWebsocket(request);

               // Check if user accepted the upgrade in the @onWebSocketUpgrade handler
               if (!accepted)
               {
                  output.status = 403;
                  output._internal._zeroBody = true;
                  return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
               }

               else
               {
                  import std.string : indexOf;
                  import std.base64 : Base64;
                  import std.digest.sha : sha1Of;

                  // Serverino supports only WebSocket version 13
                  if (request.header.read("sec-websocket-version").indexOf("13") < 0)
                  {
                     output.status = 400;
                     output._internal._zeroBody = true;
                     output.addHeader("Sec-WebSocket-Version", "13");
                     return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
                  }

                  import std.process : pipeProcess, Redirect, Config;
                  import std.uuid : randomUUID;

                  // Create a random address.
                  auto uuid = "serverino-" ~ randomUUID().toString()[$-12..$] ~ ".ws";

                  // We use a unix socket on both linux and macos/windows but ...
                  version(linux) auto socketAddress = new UnixAddress("\0%s".format(uuid));
                  else
                  {
                     import std.path : buildPath;
                     import std.file : tempDir;
                     auto socketAddress = new UnixAddress(buildPath(tempDir, uuid));
                  }

                  // We start a new process and pass the socket address to it.
                  import serverino.daemon : Daemon;
                  string[string] env = environment.toAA.dup;
                  env["SERVERINO_SOCKET"]    = uuid;
                  env["SERVERINO_COMPONENT"] = "WS";
                  env["SERVERINO_REQUEST"] = request._internal.serialize();

                  import std.process : pipeProcess, Redirect, Config;
                  import core.thread : Thread;

                  import std.range : repeat;
                  import std.array : array;

                  // Start the process
                  version(Posix) const pname = [exePath, cast(char[])(' '.repeat(30).array)];
                  else const pname = exePath;

                  auto pipes     = pipeProcess(pname, Redirect.stdin, env, Config.detached);
                  bool done      = false;
                  size_t tries   = 0;

                  Socket s = new Socket(AddressFamily.UNIX, SocketType.STREAM);

                  // Wait for the process to start
                  while(true)
                  {
                     try
                     {
                        // Check connection with websocket.
                        s.connect(socketAddress);
                     }
                     catch(Exception e)
                     {
                        import std.datetime : usecs;
                        Thread.sleep(100.usecs);
                        ++tries;

                        if(tries > 200) break;
                        else continue;
                     }

                     done = true;
                     break;
                  }

                  // No response from the process
                  if (!done)
                  {
                     output.status = 500;
                     output._internal._zeroBody = true;
                     return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
                  }


                  // Ok, let's upgrade the connection
                  immutable reply = Base64.encode(sha1Of(request.header.read("sec-websocket-key") ~ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"));

                  output.status = 101;
                  output.addHeader("Upgrade", "websocket");
                  output.addHeader("Connection", "Upgrade");
                  output.addHeader("Sec-WebSocket-Accept", reply);
                  output.addHeader("X-Serverino-WebSocket", uuid);   // Send the address to the communicator
                  output.addHeader("X-Serverino-WebSocket-Pid", pipes.pid.processID.to!string);

                  output._internal._zeroBody = true;
                  output._internal._websocket = true;

                  return WorkerPayload.Flags.WEBSOCKET_UPGRADE;
               }

            }

            // Http request handling
            // ---------------------

            output._internal._keepAlive =
               config.keepAlive &&
               output._internal._httpVersion == HttpVersion.HTTP11 &&
               sicmp(request.header.read("connection", "keep-alive"), "keep-alive") == 0;

            version(debugRequest)
            {
               log("-- PATH: ", request.path);
               log("-- PARSING STATUS: ", request._internal._parsingStatus);

               try { log("-- REQUEST: \n", request); }
               catch (Exception e ) {log("EX:", e);}
            }

            if (request._internal._parsingStatus == Request.ParsingStatus.OK)
            {
               try
               {
                  Exception exception = null;

                  {
                     scope(exit) {
                        hooks.resetRequestScopedVars();
                        atomicStore(processedStartedAt, CoarseTime.zero);
                     }

                     hooks.resetRequestScopedVars();
                     atomicStore(processedStartedAt, CoarseTime.currTime);

                     try { hooks.callHandlers(request, output); }
                     catch (Exception e) { exception = e; }

                     switch(request._internal._method)
                     {
                        case "CONNECT": case "TRACE":  output._internal._zeroBody = true; break;
                        case "HEAD": output._internal._doNotSendBody = true; break;
                        default: break;
                     }

                     if (exception !is null)
                     {
                        // If an exception is thrown, we try to call the exception handler if any.
                        immutable handled = hooks.onException(request, output, exception);

                        // Rethrow if no handler found or handler returned false
                        if (!handled) throw exception;
                     }
                  }

                  if (!output._internal._dirty)
                  {
                     output.status = 404;
                     output._internal._zeroBody = true;
                  }

                  // The endpoint could have deleted the file after serveFile()
                  if (output._internal._sendFile.length > 0)
                  {
                     import std.file : getSize;

                     try output._internal._sendFileSize = output._internal._sendFile.getSize.to!size_t;
                     catch (Exception e)
                     {
                        warning("The file to serve is not there anymore: ", e.msg);
                        output._internal._sendFile = null;
                        output._internal._zeroBody = true;
                        output.status = 404;
                     }
                  }

                  WorkerPayload.Flags flags = (output._internal._keepAlive?WorkerPayload.Flags.HTTP_KEEP_ALIVE:WorkerPayload.Flags.init);

                  /+ A HEAD that asked for a file gets the headers and nothing else.
                   + The content-length in them is already the size of the file, and
                   + the daemon is not told to open it: the send buffer carries the
                   + file *name*, and the scope(exit) below empties it for a HEAD,
                   + which used to leave the daemon opening "" and answering 404.
                   +
                   + Note that serveFile!(OnFileServed.DeleteFile) does not delete on
                   + a HEAD: nothing was served, so nothing is consumed.
                  +/
                  if (output._internal._sendFile.length == 0 || output._internal._doNotSendBody)
                  {
                     if(output._internal._sendBuffer.length > 1024*1024)
                        warning("Sending a big response. Consider using `serveFile` to avoid memory issues.");

                     flags |= WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
                  }
                  else
                  {
                     flags |= WorkerPayload.Flags.HTTP_RESPONSE_FILE;
                     output._internal._sendBuffer.clear();
                     output._internal._sendBuffer.append(output._internal._sendFile);

                     if (output._internal._deleteOnClose)
                        flags |= WorkerPayload.Flags.HTTP_RESPONSE_FILE_DELETE;
                  }

                  import serverino.daemon : Daemon;
                  if (Daemon.isExiting) flags |= WorkerPayload.Flags.DAEMON_SHUTDOWN;
                  else if (Daemon.isSuspended) flags |= WorkerPayload.Flags.DAEMON_SUSPEND;

                  return flags;

               }

               // Unhandled Exception escaped from user code
               catch (Exception e)
               {
                  critical(format("%s:%s Uncaught exception: %s", e.file, e.line, e.msg));
                  critical(format("-------\n%s",e.info));

                  // Drop whatever the endpoint left behind (partial body, headers, a file to serve):
                  // a file's content-length with an inline body would desync the connection.
                  immutable savedHttpVersion = output._internal._httpVersion;
                  output._internal.clear();
                  output._internal._httpVersion = savedHttpVersion;
                  output.status = 500;
                  output._internal._zeroBody = true;
                  return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
               }

               // Even worse.
               catch (Throwable t)
               {
                  critical(format("%s:%s Throwable: %s", t.file, t.line, t.msg));
                  critical(format("-------\n%s",t.info));

                  // Rethrow
                  throw t;
               }
            }
            else
            {
               debug warning("Parsing error: ", request._internal._parsingStatus);

               output.status = 400;
               output._internal._zeroBody = true;
               return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
            }

         }
      }
      catch(UTFException e)
      {
         output.status = 400;
         output._internal._zeroBody = true;
         debug warning("UTFException: ", e.toString);
      }
      catch(Exception e) {

         output.status = 500;
         output._internal._zeroBody = true;
         debug critical("Unhandled exception: ", e.toString);
      }

      return WorkerPayload.Flags.HTTP_RESPONSE_INLINE;
   }

   void callHandlers(modules...)(Request request, Output output)
   {
      import std.traits : getUDAs, ParameterStorageClass, ParameterStorageClassTuple, fullyQualifiedName, getSymbolsByUDA;

      auto getUntaggedHandlers()
      {
         FunctionPriority[] fps;
         static foreach(m; modules)
         {{
            alias globalNs = m;

            foreach(sy; __traits(allMembers, globalNs))
            {
               import std.traits : hasUDA;
               alias s = __traits(getMember, globalNs, sy);

               // `!is(s)`: a type whose constructor takes a Request or an Output compiles too, but it's not a handler
               static if
               (
                  !is(s) &&
                  (
                     __traits(compiles, s(request, output)) ||
                     __traits(compiles, s(request)) ||
                     __traits(compiles, s(output))
                  )
                  && !hasUDA!(s, endpoint)
               )
               {
                  static if (getUDAs!(s, onWebSocketUpgrade).length == 0)
                  {
                     static foreach(p; ParameterStorageClassTuple!s)
                     {
                        static if (p == ParameterStorageClass.ref_)
                        {
                           static if(!is(typeof(ValidSTC)))
                              enum ValidSTC = false;
                        }
                     }

                     static if(!is(typeof(ValidSTC)))
                        enum ValidSTC = true;


                     static if (ValidSTC)
                     {
                        FunctionPriority fp;
                        fp.name = __traits(identifier,s);
                        fp.priority = 0;
                        fp.mod = fullyQualifiedName!m;

                        fps ~= fp;
                     }
                  }
               }
            }
         }}

         return sortByPriority(fps);
      }

      auto getTaggedHandlers()
      {
         FunctionPriority[] fps;

         static foreach(m; modules)
         {{
            alias globalNs = m;

            foreach(s; getSymbolsByUDA!(globalNs, endpoint))
            {
               static if
               (
                  !__traits(compiles, s(request, output)) &&
                  !__traits(compiles, s(request)) &&
                  !__traits(compiles, s(output))
               )
               {
                  import serverino.interfaces : WebSocket;
                  WebSocket o;

                  static if (!__traits(compiles, s(request, o)) && !__traits(compiles, s(o)))
                     static assert(0, fullyQualifiedName!s ~ " is not a valid endpoint. Wrong params. Try to change its signature to `" ~ __traits(identifier,s) ~ "(Request request, Output output)`.");

                  continue;
               }
               else {

                  static foreach(p; ParameterStorageClassTuple!s)
                  {
                     static if (p == ParameterStorageClass.ref_)
                     {
                        static assert(0, fullyQualifiedName!s ~ " is not a valid endpoint. Wrong storage class for params. Try to change its signature to `" ~ __traits(identifier,s) ~ "(Request request, Output output)`.");
                     }
                  }

                  FunctionPriority fp;

                  fp.name = __traits(identifier,s);
                  fp.mod = fullyQualifiedName!m;

                  static if (getUDAs!(s, priority).length > 0 && !is(getUDAs!(s, priority)[0]))
                     fp.priority = getUDAs!(s, priority)[0].priority;


                  fps ~= fp;
               }
            }
         }}

         return sortByPriority(fps);

      }

      static immutable taggedHandlers = getTaggedHandlers();
      static immutable untaggedHandlers = getUntaggedHandlers();

      // The fully qualified names used by `request.route` only serve debugging purposes:
      // build them once at compile time instead of concatenating them on every request.
      static immutable(string)[] buildRouteNames(immutable FunctionPriority[] handlers)
      {
         string[] names;
         names.reserve(handlers.length);
         foreach(ff; handlers) names ~= ff.mod ~ "." ~ ff.name;
         return names.idup;
      }


      static if (taggedHandlers !is null && taggedHandlers.length>0)
      {
         bool callUntilIsDirty(FunctionPriority[] taggedHandlers)()
         {
            static if (untaggedHandlers !is null && untaggedHandlers.length > 0)
            {
               static bool untaggedWarningShown = false;

               if (!untaggedWarningShown)
               {
                  untaggedWarningShown = true;

                  static foreach(ff; untaggedHandlers)
                  {
                     {
                        mixin(`import ` ~ ff.mod ~ ";");
                        alias currentMod = mixin(ff.mod);
                        alias f = __traits(getMember,currentMod,ff.name);

                        import std.traits : hasUDA;
                        static if (hasUDA!(f, priority) || hasUDA!(f, route))
                        {
                           import std.logger : critical;
                           critical("Function `", ff.mod ~ "." ~ ff.name, "` is not tagged with `@endpoint`. It will be ignored.");
                        }
                     }
                  }

               }
            }

            static foreach(ff; taggedHandlers)
            {
               {
                  mixin(`import ` ~ ff.mod ~ ";");
                  alias currentMod = mixin(ff.mod);
                  alias f = __traits(getMember,currentMod, ff.name);

                  import std.traits : hasUDA, TemplateOf, getUDAs;

                  static if (hasUDA!(f, route))
                  {
                     // If one of the route UDAs returns true, we will launch the function.
                     bool willLaunchFunc()()
                     {
                        static foreach(attr;  getUDAs!(f, route))
                        {
                           { if(attr.apply(request)) return true; }
                        }

                        return false;
                     }

                     bool willLaunch = willLaunchFunc();
                  }
                  else enum willLaunch = true;

                  request._internal.addRoute();

                  if (willLaunch)
                  {
                     // Temporarily set the dirty flag to false. It will be restored at the end of the function.
                     bool wasDirty = output._internal._dirty;
                     if (wasDirty) output._internal._dirty = false;
                     scope(exit) if (wasDirty) output._internal._dirty = true;

                     import std.meta : AliasSeq;

                     // Get the parameters of the function
                     static if (__traits(compiles, f(request, output))) auto params = AliasSeq!(request, output);
                     else static if (__traits(compiles, f(request))) auto params = AliasSeq!(request);
                     else auto params = AliasSeq!(output);

                     // Check if the function has a fallthrough return value
                     Fallthrough tmpFt;
                     enum withFallthrough = __traits(compiles,  tmpFt = f(params));

                     static if (withFallthrough)
                     {
                        if (f(params) == Fallthrough.No) return true;
                     }
                     else
                     {
                        f(params);
                        if (output._internal._dirty) return true;
                     }

                  }
               }
            }

            return false;
         }

         static immutable routeNames = buildRouteNames(taggedHandlers);
         request._internal.setRouteNames(routeNames);

         callUntilIsDirty!taggedHandlers;
      }
      else static if (untaggedHandlers !is null)
      {
         static if (untaggedHandlers.length != 1)
         {
            static assert(0, "Please tag each valid endpoint with @endpoint UDA.");
         }
         else
         {
            {
               mixin(`import ` ~ untaggedHandlers[0].mod ~ ";");
               alias currentMod = mixin(untaggedHandlers[0].mod);
               alias f = __traits(getMember,currentMod, untaggedHandlers[0].name);

               if (!output._internal._dirty)
               {
                  static if (__traits(compiles, f(request, output))) f(request, output);
                  else static if (__traits(compiles, f(request))) f(request);
                  else f(output);

                  static immutable routeNames = buildRouteNames(untaggedHandlers);
                  request._internal.setRouteNames(routeNames);
                  request._internal.addRoute();
               }
            }
         }
      }
      else
      {
         static bool warningShown = false;

         if (!warningShown)
         {
            warningShown = true;
            warning("No handlers found. Try `@endpoint your_function(Request r, Output output) { output ~= \"Hello World!\"; }` to handle requests.");
         }
      }
   }

   private shared static this() { exePath = thisExePathWithFallback(); }
   private static string exePath;

   __gshared:

   WorkerHooks    hooks;
   ProcessInfo    daemonProcess;

   Request        request;
   Output         output;

   CoarseTime     startedAt;
   CoarseTime     idlingAt;

   Socket         channel;

   size_t        requestId = 0;
   bool          isDynamic = false;

   shared CoarseTime    processedStartedAt = CoarseTime.zero;

}


bool acceptWebsocket(Modules...)(Request request)
{
   import std.traits : getSymbolsByUDA, isFunction, ReturnType;
   bool result = false;

   static foreach(m; Modules)
   {
      static foreach(f; getSymbolsByUDA!(m, onWebSocketUpgrade))
      {
         version(serverino_disable_websockets) static assert(false, "You compiled with -version=serverino_disable_websockets. You need to remove it to use WebSockets.");
         static if (__VERSION__ < 2102) static assert(false, "You need at least DMD 2.102 to use WebSockets.");

         static assert(isFunction!f, "`" ~ __traits(identifier, f) ~ "` is marked with @onWebSocketUpgrade but it is not a function");
         static assert(is(ReturnType!f == bool), "`" ~ __traits(identifier, f) ~ "` is " ~ ReturnType!f.toString ~ " but should be `bool`");
         static if(__traits(compiles, f(request))) result = f(request);

         static if (!__traits(compiles, hasSocketUpgrade)) { enum hasSocketUpgrade; }
         else static assert(0, "You can't mark more than one function with @onWebSocketUpgrade");
      }
   }

   if (!__traits(compiles, hasSocketUpgrade))
   {
      static warningShown = false;

      if (!warningShown)
      {
         warningShown = true;
         warning("A websocket request has been received but you have not defined any @onWebSocketUpgrade handler. The request will be rejected. Try to define a function like `@onWebSocketUpgrade(Request request) { return true; }` to accept the upgrade.");
      }
   }

   return result;
}

void tryInit(Modules...)()
{
   import std.traits : getSymbolsByUDA, isFunction;

   static foreach(m; Modules)
   {
      static foreach(f;  getSymbolsByUDA!(m, onWorkerStart))
      {{
         static assert(isFunction!f, "`" ~ __traits(identifier, f) ~ "` is marked with @onWorkerStart but it is not a function");

         static if (__traits(compiles, f())) f();
         else static assert(0, "`" ~ __traits(identifier, f) ~ "` is marked with @onWorkerStart but it is not callable");

      }}
   }
}

void tryUninit(Modules...)()
{
   import std.traits : getSymbolsByUDA, isFunction;

   static foreach(m; Modules)
   {
      static foreach(f;  getSymbolsByUDA!(m, onWorkerStop))
      {{
         static assert(isFunction!f, "`" ~ __traits(identifier, f) ~ "` is marked with @onWorkerStop but it is not a function");

         static if (__traits(compiles, f())) f();
         else static assert(0, "`" ~ __traits(identifier, f) ~ "` is marked with @onWorkerStop but it is not callable");

      }}
   }
}

void resetRequestScopedVars(Modules...)()
{
   import std.traits : getSymbolsByUDA, isFunction;

   static foreach(m; Modules)
   {
      static foreach(v; getSymbolsByUDA!(m, requestScope))
      {{
         static assert(!isFunction!v,
            "`" ~ __traits(identifier, v) ~ "` is marked with @requestScope but it is a function. Only global variables are allowed.");

         static assert(__traits(compiles, destroy(v)),
            "`" ~ __traits(identifier, v) ~ "` is marked with @requestScope but `" ~ __traits(identifier, v) ~ " = " ~ __traits(identifier, v) ~ ".init` does not compile. Only assignable global variables are allowed.");

         destroy(v);
      }}
   }
}

// An endpoint, as collected at compile time by callHandlers()
package struct FunctionPriority
{
   string   name;
   long     priority;
   string   mod;
}

// Not a template: otherwise every app would compile its own sort
package FunctionPriority[] sortByPriority(FunctionPriority[] fps)
{
   import std.algorithm : sort;
   import std.array : array;
   return fps.sort!((a,b) => a.priority > b.priority).array;
}

// The user's code, as seen by the worker: the only part that depends on the user's modules
package struct WorkerHooks
{
   void function() start;
   void function() stop;
   void function() resetRequestScopedVars;
   void function(Request, Output) callHandlers;
   bool function(Request) acceptWebsocket;
   bool function(Request, Output, Exception) onException;
}

package WorkerHooks workerHooks(Modules...)()
{
   return WorkerHooks(&tryInit!Modules, &tryUninit!Modules, &resetRequestScopedVars!Modules,
      &Worker.callHandlers!Modules, &acceptWebsocket!Modules, &callExceptionHandler!Modules);
}

// Returns true if a function marked with @onWorkerException handled the exception
bool callExceptionHandler(Modules...)(Request request, Output output, Exception exception)
{
   bool handled = false;

   import std.meta : AliasSeq;
   import std.traits : moduleName, getSymbolsByUDA, isFunction, ReturnType, Parameters;
   alias allModules = AliasSeq!Modules;

   // Search for a function marked with @onWorkerException
   static foreach(m; allModules)
   {
      static foreach(f; getSymbolsByUDA!(m, onWorkerException))
      {
         static assert(isFunction!f, "`" ~ __traits(identifier, f) ~ "` is marked with @onWorkerException but it is not a function");
         static assert(is(ReturnType!f == bool), "`" ~ __traits(identifier, f) ~ "` is " ~ ReturnType!f.toString ~ " but should be `bool`");

         static if (is(Parameters!f == AliasSeq!(Request, Output, Exception))) handled = f(request, output, exception);
         else static assert(0, "`" ~ __traits(identifier, f) ~ "` is marked with @onWorkerException but it is not callable");

         static if (!__traits(compiles, hasExceptionHandler)) { enum hasExceptionHandler; }
         else static assert(0, "You can't mark more than one function with @onWorkerException");
      }
   }

   return handled;
}
