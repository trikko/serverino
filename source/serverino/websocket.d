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

module serverino.websocket;

import serverino.common;
import serverino.config;
import serverino.daemon;
import serverino.interfaces : Request, WebSocket, WebSocketMessage;

import std.socket : Socket, AddressFamily, SocketType, socket_t, SocketShutdown;
import std.experimental.logger : critical, log, warning;
import std.file : tempDir;
import std.path : buildPath;

version(Posix) import std.socket : UnixAddress;

import std.process : environment;

struct WebSocketWorker
{
   package:
   static:

   void wake(Modules...)()
   {
      import std.conv : to;
      import std.format : format;

      import core.thread : Thread;
      import core.stdc.stdlib : exit;

      import core.runtime : Runtime;
      import std.path : baseName;
      import std.datetime : seconds;

      version(Posix)
      {
         auto base = baseName(Runtime.args[0]);

         setProcessName
         (
            [
               base ~ " / websocket [daemon: " ~ environment.get("SERVERINO_DAEMON_PID") ~ "]",
               base ~ " / websocket",
               base ~ " [WS]"
            ]
         );
      }

      __gshared bool inited = false;
      __gshared ProcessInfo daemonProcess;

      daemonProcess = new ProcessInfo(environment.get("SERVERINO_DAEMON_PID").to!int);

      new Thread({

         Thread.getThis().isDaemon = true;
         Thread.getThis().priority = Thread.PRIORITY_MIN;

         // Check if connection is established
         foreach(i; 0..5)
         {
            if (inited)
               break;

            Thread.sleep(1.seconds);
         }

         if (!inited)
         {
            warning("Killing websocket. [REASON: not inited, timeout]");
            exit(0);
         }


         // Check if the server is still alive
         while (!WebSocket.killRequested)
         {
            Thread.sleep(1.seconds);
            Thread.yield();

            if (!daemonProcess.isRunning)
            {
               log("Shutting down websocket. [REASON: daemon is not running]");
               exit(0);
            }
         }

         log("Shutting down websocket. [REASON: " ~ WebSocket.killReason ~ "]");

         exit(0);

      }).start();

      version(linux) auto socketAddress = new UnixAddress("\0%s".format(environment.get("SERVERINO_SOCKET")));
      else auto socketAddress = new UnixAddress(buildPath(tempDir, environment.get("SERVERINO_SOCKET")));

      Socket client = null;
      Socket channel = null;
      Socket listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);

      listener.bind(socketAddress);

      // Wait for the connection check
      // Just to be sure that we are ready to accept the connection
      listener.listen(5);

      // The canary only tells the worker we're ready: it may already be closed on the other
      // side, and on macOS accept() then fails (setsockopt on a dead socket). That's fine.
      Socket dummySkt = null;
      try dummySkt = listener.accept();
      catch (Exception e) { }

      // Wait for the daemon connection
      channel = listener.accept();

      // We don't need this canary connection
      if (dummySkt !is null)
      {
         dummySkt.shutdown(SocketShutdown.BOTH);
         dummySkt.close();
      }

      // Nobody else will connect: on Linux the address is abstract, elsewhere it's a file to remove.
      listener.close();
      version(linux) { }
      else
      {
         import std.file : remove;
         try remove(buildPath(tempDir, environment.get("SERVERINO_SOCKET")));
         catch (Exception e) { }
      }

      // Wait for socket transfer frpm the daemon
      version(Windows)
      {
         WSAPROTOCOL_INFOW wi;
         channel.receive((cast(ubyte*)&wi)[0..wi.sizeof]);
      }
      else
      {
         auto handle = socketTransferReceive(channel);

         if (handle <= 0)
            throw new Exception("Invalid socket transfer");
      }

       // Wait for socket protocol (AF_INET or AF_INET6)
      ushort af_raw;
      auto recv = channel.receive((&af_raw)[0..1]);
      if (recv != af_raw.sizeof) throw new Exception("Can't receive the socket protocol from the daemon");
      AddressFamily af = cast(AddressFamily)af_raw;

      // Wait for headers
      ubyte[DEFAULT_BUFFER_SIZE] buffer = void;
      recv = channel.receive(buffer);
      if (recv <= 0) throw new Exception("Can't receive the headers from the daemon");
      char[] headers = cast(char[])buffer[0..recv];

      // We don't need the channel anymore
      channel.shutdown(SocketShutdown.BOTH);
      channel.close();

      version(Windows) auto handle = WSASocketW(-1, -1, -1, &wi, 0, WSA_FLAG_OVERLAPPED);

      log("WebSocket started.");
      scope(exit) log("WebSocket stopped.");

      // Sending connection upgrade response to the client
      client = new Socket(cast(socket_t)handle, af);

      // The socket comes from the daemon, where it's non-blocking: switch first, then send it all.
      client.blocking = true;
      for (size_t sent = 0; sent < headers.length; )
      {
         immutable n = client.send(headers[sent..$]);
         if (n <= 0) throw new Exception("Can't send the upgrade response to the client");
         sent += n;
      }

      auto proxy = new WebSocket(client);

      Request r = Request();
      r._internal = new Request.RequestImpl();
      r._internal.deserialize(environment.get("SERVERINO_REQUEST"));

      inited = true;

      try {
         tryInit!(Modules)();
         callHandlers!Modules(r, proxy);
      }
       // Unhandled Exception escaped from user code
      catch (Exception e)
      {
         critical(format("%s:%s Uncaught exception: %s", e.file, e.line, e.msg));
         critical(format("-------\n%s",e.info));
      }
      // Even worse.
      catch (Throwable t)
      {
         critical(format("%s:%s Throwable: %s", t.file, t.line, t.msg));
         critical(format("-------\n%s",t.info));

         // Rethrow
         throw t;
      }

      tryUninit!(Modules)();

      // Send a close message to the client
      proxy.sendClose();
      proxy.socket.shutdown(SocketShutdown.BOTH);
      proxy.socket.close();
   }

   void callHandlers(modules...)(Request request, WebSocket socket)
   {
      import std.algorithm : sort;
      import std.array : array;
      import std.traits : getUDAs, ParameterStorageClass, ParameterStorageClassTuple, fullyQualifiedName, getSymbolsByUDA;

      struct FunctionPriority
      {
         string   name;
         long     priority;
         string   mod;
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
                  !__traits(compiles, s(request, socket)) &&
                  !__traits(compiles, s(request)) &&
                  !__traits(compiles, s(socket))
               )
               {
                  import serverino.interfaces : Output;
                  Output o = Output.init;

                  static if (!__traits(compiles, s(request, o)) && !__traits(compiles, s(o)))
                     static assert(0, fullyQualifiedName!s ~ " is not a valid endpoint. Wrong params. Try to change its signature to `" ~ __traits(identifier,s) ~ "(Request request, WebSocket socket)`.");

                  continue;
               }
               else
               {
                  version(serverino_disable_websockets) static assert(false, "You compiled with -version=serverino_disable_websockets. You need to remove it to use WebSockets.");
                  static if (__VERSION__ < 2102) static assert(false, "You need at least DMD 2.102 to use WebSockets.");

                  static foreach(p; ParameterStorageClassTuple!s)
                  {
                     static if (p == ParameterStorageClass.ref_)
                     {
                        static assert(0, fullyQualifiedName!s ~ " is not a valid endpoint. Wrong storage class for params. Try to change its signature to `" ~ __traits(identifier,s) ~ "(Request request, WebSocket socket)`.");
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

         return fps.sort!((a,b) => a.priority > b.priority).array;

      }

      static immutable taggedHandlers = getTaggedHandlers();

      static if (taggedHandlers !is null && taggedHandlers.length>0)
      {
         bool callUntilIsDirty(FunctionPriority[] taggedHandlers)()
         {
            static foreach(ff; taggedHandlers)
            {
               {
                  mixin(`import ` ~ ff.mod ~ ";");
                  alias currentMod = mixin(ff.mod);
                  alias f = __traits(getMember,currentMod, ff.name);

                  import std.traits : hasUDA, TemplateOf, getUDAs;

                  bool willLaunch = true;
                  static if (hasUDA!(f, route))
                  {
                     willLaunch = false;
                     static foreach(attr;  getUDAs!(f, route))
                     {
                        {
                           if(attr.apply(request)) willLaunch = true;
                        }
                     }
                  }

                  if (willLaunch)
                  {
                     static if (__traits(compiles, f(request, socket))) f(request, socket);
                     else static if (__traits(compiles, f(request))) f(request);
                     else f(socket);
                  }
               }

               if (socket.isDirty) return true;
            }

            return false;
         }

        callUntilIsDirty!taggedHandlers;
      }
      else
      {
         static bool warningShown = false;

         if (!warningShown)
         {
            warningShown = true;
            warning("No handlers found. Try `@endpoint your_function(Request r, WebSocket socket) { socket.send(\"Hello Websocket!\"); }` to handle requests.");
         }
      }
   }

}



void tryInit(Modules...)()
{
   import std.traits : getSymbolsByUDA, isFunction;

   static foreach(m; Modules)
   {
      static foreach(f;  getSymbolsByUDA!(m, onWebSocketStart))
      {{
         static assert(isFunction!f, "`" ~ __traits(identifier, f) ~ "` is marked with @onWebSocketStart but it is not a function");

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
      static foreach(f;  getSymbolsByUDA!(m, onWebSocketStop))
      {{
         static assert(isFunction!f, "`" ~ __traits(identifier, f) ~ "` is marked with @onWebSocketStop but it is not a function");

         static if (__traits(compiles, f())) f();
         else static assert(0, "`" ~ __traits(identifier, f) ~ "` is marked with @onWebSocketStop but it is not callable");

      }}
   }
}
