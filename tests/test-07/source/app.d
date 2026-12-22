// Tests that need a daemon of their own, one for each group (POSIX only): connections, headers,
// files, slow clients, start of the workers, arguments.
// Without arguments this program is the test, with `--server` it's a server.
module app;

import serverino;

import std;
import core.thread : Thread;

mixin ServerinoMain;

enum BIG_SIZE = 24 * 1024 * 1024;

@onServerInit
ServerinoConfig conf(string[] args)
{
   if (args.length < 4 || args[1] != "--server")
   {
      int result = 0;

      try { test(); writeln("All tests passed!"); }
      catch (Throwable t) { writeln("Test failed\n", t); result = 1; }

      return ServerinoConfig.create().setReturnCode(result, true);
   }

   // --server <port> <daemon instances>
   return ServerinoConfig
      .create()
      .addListener("127.0.0.1", args[2].to!ushort)
      .setDaemonInstances(args[3].to!size_t)
      .setMaxWorkers(1)
      .setMaxDynamicWorkerIdling(1.seconds)
      .setMaxOpenFiles(1024)
      .enableWorkerBacklog(environment.get("SERVERINO_TEST_BACKLOG") == "1" ? 4 : 0);
}

@endpoint
void handler(Request r, Output o)
{
   switch (r.path)
   {
      case "/slow": Thread.sleep(500.msecs); o ~= "slow"; break;
      case "/file": o.serveFile(bigFile, false); break;
      case "/inline": o ~= new ubyte[](BIG_SIZE); break;
      case "/secret": o.serveFile(environment["TEST07_SECRET"]); break;
      case "/upload": o ~= r.form.read("f").path.readText; break;
      case "/upload-dir": o ~= environment.get("SERVERINO_UPLOAD_DIR"); break;
      case "/args": o ~= Base64.decode(environment.get("SERVERINO_ARGS")).assumeUTF.replace("\0", " "); break;
      case "/cookie": o ~= r.cookie.read("promo") ~ "|" ~ r.cookie.read("b"); break;
      case "/header": o ~= r.header.read("x-test"); break;

      case "/deleted":
         immutable file = buildPath(tempDir, "serverino-test-07-%s.txt".format(thisProcessID));
         std.file.write(file, "x");
         o.serveFile(file);
         remove(file);
         break;

      default: o ~= "ok";
   }
}

string bigFile() { return buildPath(tempDir, "serverino-test-07.bin"); }

// ----------------------------------------------------------------------------

struct Server
{
   ushort port;
   Pid pid;

   this(ushort port, string exe = thisExePath, int instances = 1, string[string] env = null)
   {
      this.port = port;
      pid = spawnProcess([exe, "--server", port.to!string, instances.to!string], env);

      foreach (_; 0..500)
      {
         try { connect().close(); return; }
         catch (Exception e) { Thread.sleep(10.msecs); }
      }

      assert(false, "the server did not start");
   }

   bool isAlive() { return !tryWait(pid).terminated; }

   void stop()
   {
      if (isAlive) { kill(pid); wait(pid); }
   }

   Socket connect(int receiveBuffer = 0)
   {
      auto s = new TcpSocket();
      if (receiveBuffer > 0) s.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVBUF, receiveBuffer);
      s.connect(new InternetAddress("127.0.0.1", port));
      s.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 15.seconds);
      return s;
   }

   // Sends a request, returns everything that comes back until the connection is closed
   string send(string request)
   {
      auto s = connect();
      scope(exit) s.close();
      s.send(request);
      return readAll(s);
   }

   string get(string path, string headers = "")
   {
      return send("GET " ~ path ~ " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" ~ headers ~ "\r\n");
   }

   string upload()
   {
      enum data = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nhey\r\n--B--\r\n";
      return send("POST /upload HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" ~
         "Content-Type: multipart/form-data; boundary=B\r\nContent-Length: " ~ data.length.to!string ~ "\r\n\r\n" ~ data);
   }
}

string readAll(Socket s)
{
   auto result = appender!(char[]);
   auto buffer = new char[](256 * 1024);

   while (true)
   {
      immutable received = s.receive(buffer);
      if (received <= 0) break;
      result ~= buffer[0..received];
   }

   return cast(string) result.data;
}

string content(string response) { return response.findSplitAfter("\r\n\r\n")[1]; }
bool hasStatus(string response, int status) { return response.length > 12 && response[9..12] == status.to!string; }

void test()
{
   version(Posix)
   {
      std.file.write(bigFile, new ubyte[](BIG_SIZE));
      scope(exit) remove(bigFile);

      connections();
      headers();
      files();
      slowClients();
      failedStart();
      arguments();
   }
}

void connections()
{
   auto server = Server(18110);
   scope(exit) server.stop();

   foreach (request; ["GET /slow HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n", "GET /slow HTTP/1.0\r\n\r\n"])
   {
      auto s = server.connect();
      s.send(request);
      Thread.sleep(100.msecs);
      s.close();
      Thread.sleep(100.msecs);
      assert(server.isAlive);

      s = server.connect();
      s.send(request);
      Thread.sleep(100.msecs);
      s.send("garbage");
      immutable response = readAll(s);
      s.close();
      assert(server.isAlive);
      assert(response.content == "slow", response);
   }

   assert(server.get("/").content == "ok");
}

void headers()
{
   auto server = Server(18111);
   scope(exit) server.stop();

   // Values are UTF-8, names are tokens
   foreach (h; ["X-Test: \xff\r\n", "X-Test: a\xff\r\n", "\xffX-Test: a\r\n", "X-Test\xff: a\r\n", "Connection: \xff\r\n"])
   {
      immutable response = server.get("/", h);
      assert(response.hasStatus(400), response);
   }

   assert(server.get("/header", "X-Test: \t città \t\r\n").content == "città");
   assert(server.get("/", "X-Test: a\x7f\r\n").hasStatus(400));

   // Spaces around the name of a header
   assert(server.get("/", "X-Test : a\r\n").hasStatus(400));
   assert(server.get("/", " X-Test: a\r\n").hasStatus(400));

   // Cookies that are not percent-encoded
   assert(server.get("/cookie", "Cookie: promo=50%; b=a%20b\r\n").content == "50%|a b");
}

void files()
{
   immutable secret = buildPath(tempDir, "serverino-test-07-secret.txt");
   std.file.write(secret, "secret");
   scope(exit) remove(secret);
   version(Posix) secret.setAttributes(0);

   auto server = Server(18112, thisExePath, 1, ["TEST07_SECRET" : secret]);
   scope(exit) server.stop();

   // The file is deleted by the endpoint after serveFile(): the same worker goes on
   assert(server.get("/deleted").hasStatus(404));

   // A file the worker can't read (root can read everything)
   version(Posix)
   {
      import core.sys.posix.unistd : geteuid;
      if (geteuid() != 0) assert(server.get("/secret").hasStatus(403));
   }

   // The directory of the uploads is removed while the server is running
   assert(server.upload().content == "hey");
   rmdirRecurse(server.get("/upload-dir").content);
   assert(server.upload().content == "hey", "upload directory not restored");
}

void slowClients()
{
   auto server = Server(18113);
   scope(exit) server.stop();

   foreach (path; ["/file", "/inline"])
   {
      auto s = server.connect(4096);
      scope(exit) s.close();
      s.send("GET " ~ path ~ " HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
      Thread.sleep(500.msecs);

      // There is just one worker: it must not wait for the slow client
      immutable start = MonoTime.currTime;
      assert(server.get("/").content == "ok");
      assert(MonoTime.currTime - start < 2.seconds, "worker held by a slow client");

      // Meanwhile the worker exits, as it's idle: the download must not notice
      Thread.sleep(3.seconds);
      immutable response = readAll(s);
      assert(response.content.length == BIG_SIZE, path ~ ": " ~ response.content.length.to!string ~ " bytes");
   }
}

void failedStart()
{
   immutable dir = buildPath(tempDir, "serverino-test-07-" ~ thisProcessID.to!string);
   mkdir(dir);
   scope(exit) rmdirRecurse(dir);

   immutable exe = buildPath(dir, "server");
   void install(string from) { if (exe.exists) remove(exe); copy(from, exe, Yes.preserveAttributes); }

   install(thisExePath);
   auto server = Server(18114, exe);
   scope(exit) server.stop();

   // The executable is missing, then it's there but exits at once: requests wait for the good one
   foreach (broken; ["", "true"])
   {
      if (broken.length == 0) remove(exe);
      else install(["/usr/bin/true", "/bin/true"].find!exists.front);

      auto s = server.connect();
      scope(exit) s.close();
      s.send("GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
      Thread.sleep(1500.msecs);
      assert(server.isAlive, "the daemon must go on");

      install(thisExePath);
      immutable response = readAll(s);
      assert(response.content == "ok", response);

      Thread.sleep(3.seconds); // Let the worker exit: the next request needs a new one
   }
}

void arguments()
{
   // Every daemon must listen on the port given as argument, and its workers must know the arguments
   auto server = Server(18115, thisExePath, 3);
   scope(exit) server.stop();
   Thread.sleep(1.seconds);

   version(linux)
   {
      // SO_REUSEPORT: one listening socket for each daemon
      immutable listening = readText("/proc/net/tcp").splitLines.count!(l => l.canFind(":%04X 00000000:0000 0A".format(server.port)));
      assert(listening == 3, listening.to!string ~ " daemons listening");
   }

   foreach (_; 0..12)
   {
      immutable args = server.get("/args").content;
      assert(args.endsWith("--server 18115 3"), args);
   }
}
