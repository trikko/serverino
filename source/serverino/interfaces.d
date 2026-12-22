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

/// Everything you need to communicate.
module serverino.interfaces;

import std.conv : to;
import std.string : format, representation, indexOf, toLower, strip;
import std.range : empty;
import std.algorithm : map, canFind, splitter, startsWith;
import std.range : assumeSorted;
import core.thread : Thread;
import std.datetime : SysTime, Clock, seconds, Duration;
import std.experimental.logger : log, warning;
import std.socket : Address, Socket, SocketShutdown, socket_t, SocketOptionLevel, SocketOption, Linger, AddressFamily;

import serverino.databuffer;
import serverino.common;

/++ A cookie. Use `Cookie("key", "value")` to create a cookie. You can chain methods.
+ ---
+ auto cookie = Cookie("name", "value").path("/").domain("example.com").secure().maxAge(1.days);
+ output.setCookie(cookie);
+ ---
+/
struct Cookie
{
   /// Cookie SameSite flag
   enum SameSite
   {
      NotSet = "NotSet",   /// SameSite flag will not be set.
      Strict = "Strict",   /// Strict value. Cookie will be sent only if the request is from the same site.
      Lax = "Lax",         /// Lax value. Cookie will be sent only if the request is from the same site, except for links from external sites.
      None = "None"        /// None value. Cookie will be sent always. Secure flag will be set.
   }

   @disable this();

   /// Build a cookie with name and value
   @safe @nogc nothrow this(string name, string value) { _name = name; _value = value; _valid = true; }

   /// Set cookie path
   @safe @nogc nothrow @property ref Cookie path(string path) scope return { _path = path; return this; }

   /// Set cookie domain
   @safe @nogc nothrow @property ref Cookie domain(string domain) scope return { _domain = domain; return this; }

   /// Set cookie secure flag. This cookie will be sent only thru https.
   @safe @nogc nothrow @property ref Cookie secure(bool secure = true) scope return { _secure = secure; return this; }

   /// Set cookie httpOnly flag. This cookie will not be accessible from javascript.
   @safe @nogc nothrow @property ref Cookie httpOnly(bool httpOnly = true) scope return { _httpOnly = httpOnly; return this; }

   /// Set cookie expire time. It overrides maxAge.
   @safe @nogc nothrow @property ref Cookie expire(SysTime expire) scope return { _maxAge = Duration.zero; _expire = expire; return this; }

   /// Set cookie max age. It overrides expire.
   @safe @nogc nothrow @property ref Cookie maxAge(Duration maxAge) scope return { _expire = SysTime.init; _maxAge = maxAge; return this; }

   /// Set cookie SameSite flag
   @safe @nogc nothrow @property ref Cookie sameSite(SameSite sameSite) scope return { _sameSite = sameSite; return this; }

   /// Invalidate cookie. It will be deleted from browser on output.setCookie() request.
   @safe @nogc nothrow @property ref Cookie invalidate() scope return
   {
      _value = string.init;
      _expire = SysTime.init;
      _maxAge = Duration.min;
      return this;
   }

   private:

   string   _name;
   string   _value;
   string   _path;
   string   _domain;
   bool     _secure     = false;
   bool     _httpOnly   = false;
   SysTime  _expire     = SysTime.init;
   Duration _maxAge     = Duration.zero;
   SameSite _sameSite   = SameSite.NotSet;

   bool _valid = false;
}

/// HTTP version used in request
enum HttpVersion
{
   HTTP10 = "HTTP/1.0",
   HTTP11 = "HTTP/1.1"
}

/++ A request from user. Do not store ref to this struct anywhere.
+ ---
+ void handler(Request request, Output output)
+ {
+    info("You asked for ", request.path, " with method ", request.method, " and params ", request.get.data);
+ }
+ ---
+/
struct Request
{
   /// Print request data
   @safe string dump()(bool html = true) const
   {
      import std.string : replace;
      string d = toString();

      if (html) d = `<img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAACXBIWXMAAA7DAAAOwwHHb6hkAAAAGXRFWHRTb2Z0d2FyZQB3d3cuaW5rc2NhcGUub3Jnm+48GgAAB9hJREFUeNrdm01sG8cVx/9vdi3RJiWurG9bYiQHNhK0hYT20hiITBRJ0aBFouaaQ9W0QNBT5AYoihxiAs0pJ6GnAgVixQbSopd8FOilaCzLKIIYtUsrjms4qUjJli1bojQkJfNzZ3rgkuJS/N5diu67iCsuhvP7z5s3b97OkpQSThrnG5NQ2CSkHIMkPwhjAJ4qezPJG5AUBmQQREHoyoKmadzJ/pETAvB4ZAYS0wD8ALwWe3gDkoIQSkDTtHDbCsA516Do05AIVBxh6/YBhJzXtL6FthGAcz4GpgcATFse7XpN4jIY5rSu3o8PTADOuWaAv4mDMonLkDJgxSOaEoDHI9OQmG/ZiNclhDLdTMBkDcPHNgOQ+Kht4AGAcAZMD3K+MemYBxguPw/gFbSvRUGY1bp6520VIBfhswuQNIEnwQg/r1cE9n8Hn4sJ53lsa9ayBzyR8A16QnUPIP3jJxY+7wnxyHRTAvBYZA6EM3jSTWK+2upQdgoYufx5O/uxEU9iayeN0l+7tHi1qfZ+MjWB0eH++vcTuuovlyeo5VNbzNkBnRECy492scqT0CuEmvOfXmmq7W+dGMZgrxcdHR11eAFNgOlzAGZqT4HcjZaTnGgyg3/+dwuh7crwVi2RSCCVStd7+8843/RXFcC44RU74K+GOZJZ6fgUTyYTSKfrFEHZ79lmDyAKWO1QLJXF1TB3bNTLi5CsTwRJE6VewExz34aov3Qv2lL43LgRUqlUfSIwminvAUyftdqR/zyIYjeZbik8Y3sIqVQK2Wy2jljAx0wCcM61chGyUbu2yhHaSoJEtuXw+eu6RGDZGbMHsOys1ch/+2EcO2kBAC0RgRhVFCOdTtcQgWaNQc8lQjwWCcNiHe9vNx9gdTtp+t/4URckM6caw26Goy6lcB1aWdvX1tOj/fAc7mxo5IvjQd46OjqgqmolEc5q3UfnVCPxsVzELIXPe0KxCMNuhjGvuUMTp0Ysu30pfP5v3gvKiyAnc1NA0f1W4e9HkxW/y0+HwwoQ29y2fc5Xgi8WQdf1cs35cwJITDodrLZ2M/jss2sI3d1oKXzeKojwFOd8TIXEJMg5eG+ngtvXb2FtfRtr69vo8R7B8b7uvXS2q9d0v1uVGPfYB5+/zgugKEqxNGMqyDkPKIbP2ycLt0z3LH/35fKbHU1ioFPiZR9wwmMNnohARBBCmEVg8KtwqLpbDr4R+4oTvgLh0kNg3AO8/W2BIXfz8HkTQoCIDCFpjNkBe8zrshV+XyDdAd78F8OX29bgc1UygtBFzhsk7BEAAHw9Lkfg8/Y4C7y7BDxKWoMvLIJCQkpJtgkwMaLB63IGvliEP96RluGLVgf7BDiuHUb87ppj8AAgkru4/N5buPrvm5bgC/cq5GV2dvCl08/C1ak6Bp/50ztYC4dw4c9/tQxv1AeitgowOqThNzMvwNWhOgYPAP+48gXi8V1r8ERQGJPM7pHyDffg3K9ewtOjvY7AF2oP34QswQOAkGJFBRC1Oxfo7/Hgt6+/iDuhB/jiyxXc24hj+V7ENvhiwGbhjY9hFRJBJx6AEBFOjQ/j+EB3IQ29/yiGRCpr2s8nuoRRqWK4yYEPl2vDF/9Gs/AAIHW5oIIQBJx5AkREcLvd2N3dha7rODbQXTW3/04P8DAB/D1UG37k2IAleCIgq1OYGQI4WrB0u92F/LvWxmaiOw3P53+Bb3S0arsjx4YswQNydXBwMMSgKwutqNq63W4cOnSo5q4ucnsJ6+sP8fVGEs89P1W2vWdOnrAID0iJy1JKqWqaFuaxyIqVklgskUGspBpc7qm7hEQmnYWQAszIwdbvrxc6tfM4bXpUlhfh8yuLpnZ+6P++JfjcZxYECs8G5TxA55oV4NZ9juv3mjvQ+f4fPqz6fTkRXjjznEV4ijIcOr9XFRbqnLEctqV9vZHE6alcnO7yuPHsqfGm4XPeKX7v9Xq3CwIYj43n0cZ251ECp6fO4L1zZy3BExEU6iyw7kUhocyhzW1wxIcXDfdvFl4IcdHr9S7vE8A4iPxBOwvw69d+ZAleSgmVdQZMK5E591QC7QjuOeLCxXffwHC/ZgmeQJ8Wj/4+AdrRC06ODuHi797ASd+QJXgAyKTF2dL29+9bhRIA01t38rvKqP/4+Qn88qd+dB1xWYZnjF0YGOhd3pek2XFIanVrB3c34+U7Wdi1ma/zFrx2Yy+lMb4a6tMw9b1n0H3EZXnOG98txaMJv8/n265LAMA4JtfAUfhMJoNUKmXqpNXqrT3wFNUzmR/09Q1fL5umVz0pGo0sNLJVzmazSKVSbQMPAExhr2pdvR9V6nP1ipBUpkHyRr0CqKqKzs7OtoEH8Itq8DUF0DSNQ1f9jYpQfHbv4ODpraNa//s1d6pOHZfXdR2ZTObARr4e+NpToNQTgE/qFUBRFNP+v1UBjynK6/XC1+0B5tVhM9DI1lnX9cJJDSfhGWMr2XT61UrR3jYBjDyhoZem8iKUlsNsG3nQYjz2eLrcOu+IAIW40MBrc7quF57P2wVPoEUCAprWd6npcl0rX5wUQkDoomzNsCF4gUWm0lytJa4lAphXitqvzpaK0Ag8Y+yCypR5j0e7BJvsQF6eFkJAColqtHuXcolAQUYdAa/XG7K7r3RQr8+bRKD8RkguEViYGIK6EMHdWHKhmcDWiP0P46Di9O0V6JMAAAAASUVORK5CYII=" alt="" style="display:flex;margin-right:auto; text-align: center;margin-bottom:10px;"><pre style="width:auto;border-radius:4px;padding:10px;background:#eff1ecff;overflow-x:auto">` ~ d.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;") ~ "</pre>";

      return d;
   }

   /// ditto
   @safe string toString()() const
   {
      string output;
      output ~= format("Serverino %s.%s.%s\n\n", SERVERINO_MAJOR, SERVERINO_MINOR, SERVERINO_REVISION);
      output ~= format("Worker ID:  %s\n", worker.to!string);
      output ~= format("Request ID: %s\n", id());

      output ~= "\n";
      output ~= "Request:\n";
      output ~= format(" • Method: %s\n", method.to!string);
      output ~= format(" • Path: %s\n", path);

      if (!_internal._user.empty)
         output ~= format(" • Authorization: user => `%s` password => `%s`\n",_internal._user,_internal._password.map!(x=>'*'));

      if (!get.data.empty)
      {
         output ~= "\nQuery Params:\n";
         foreach(k,v; get)
         {
            output ~= format(" • %s => %s\n", k, v);
         }
      }

      if (!body.data.empty)
         output ~= "\nContent-type: " ~ body.contentType ~ " (size: %s bytes)\n".format(body.data.length);

      if (!post.data.empty)
      {
         output ~= "\nPost Params:\n";
         foreach(k,v; post)
         {
            output ~= format(" • %s => %s\n", k, v);
         }
      }

      if (!form.data.empty)
      {
         output ~= "\nForm Data:\n";
         foreach(k,v; form)
         {
            import std.file : getSize;

            if (v.isFile) output ~= format(" • `%s` (content-type: %s, size: %s bytes, path: %s)\n", k, v.contentType, getSize(v.path), v.path);
            else output ~= format(" • `%s` (content-type: %s, size: %s bytes)\n", k, v.contentType, v.data.length);
         }
      }

      if (!cookie.data.empty)
      {
         output ~= "\nCookies:\n";
         foreach(k,v; cookie)
         {
            output ~= format(" • %s => %s\n", k, v);
         }
      }

      output ~= "\nHeaders:\n";
      foreach(k,v; header)
      {
         output ~= format(" • %s => %s\n", k, v);
      }

      return output;
   }

   /// HTTP methods
   public enum Method
	{
		Get, /// GET
      Post, /// POST
      Head, /// HEAD
      Put, /// PUT
      Delete, /// DELETE
      Connect, /// CONNECT
      Options, /// OPTIONS
      Patch, /// PATCH
      Trace, /// TRACE
      Unknown = -1 /// Unknown method
	}

   /// The request ID. It is unique for each request.
   @safe @property public auto id() const
   {
      auto hash = simpleNotSecureCompileTimeHash(worker.to!string ~ "." ~ _internal._requestId.to!string)[0..8];
      return hash[0..4] ~ format("-%04d", _internal._requestId%10000);
   }

   /++ Params from query string
    + ---
    + request.get.has("name"); // true for http://localhost:8000/page?name=hello
    + request.get.read("name", "blah") // returns "Karen" for http://localhost:8000/page?name=Karen
    + request.get.read("name", "blah") // returns "blah" for http://localhost:8000/page?test=123
    + ---
    +/
   @safe @nogc @property nothrow public auto get() const { return SafeAccess!string(_internal._get); }

   /++ Params from post if content-type is "application/x-www-form-urlencoded"
   + ---
   + request.post.has("name");
   + request.post.read("name", "Anonymous") // returns "Anonymous" if name was not posted
   + ---
   +/
   @safe @nogc @property nothrow public auto post()  const { return SafeAccess!string(_internal._post); }

   /++
    + The fields from a form. Only if content-type is "multipart/form-data".
    + ---
    + FormData fd = request.form.read("form_id");
    + if (fd.isFile)
    + {
    +   // We have a file attached
    +   info("File name: ", fd.filename);
    +   info("File path: ", fd.path);
    + }
    + else
    + {
    +   // We have data inlined
    +   into("Content-Type: ", fd.contentType, " Size: ", fd.data.length, " bytes")
    +   info("Data: ", fd.data);
    + }
    ---
    +/
   @safe @nogc @property nothrow public auto form() const { return SafeAccess!FormData(_internal._form); }

   /++ Raw posted data
   ---
   import std.experimental.logger;
   info("Content-Type: ", request.body.contentType, " Size: ", request.body.data.length, " bytes");
   ---
   +/
   @safe @nogc @property nothrow public auto body() const { import std.typecons: tuple; return tuple!("data", "contentType")(_internal._data,_internal._postDataContentType); }

   /++
   Http headers, always lowercase
   ---
   request.header.read("user-agent");
   ---
   +/
   @safe @nogc @property nothrow public auto header() const { return SafeAccess!(string)(_internal._header); }

   /// Cookies received from user
   @safe @nogc @property nothrow public auto cookie() const { return SafeAccess!string(_internal._cookie); }

   /++ The path requested by user.

      It is already normalized: `.` and `..` segments are collapsed away, so it
      can't escape upwards. It is **not** percent-decoded, though: don't decode
      it yourself, or a request like `/%2e%2e/%2e%2e/etc/passwd` turns back into
      a traversal *after* the normalization that would have stopped it. If you
      need a decoded path, normalize (or confine) it again afterwards.
   +/
   @safe @nogc @property nothrow public const(string) path() const { return _internal._path; }

   /++
      The raw, original Request-Target (URI) exactly as received from the client.
      Includes the query string.
      Attention: Do not use directly for file system paths without sanitization!
   +/
   @safe @nogc @property nothrow public string rawUri() const
   {
      import std.string : indexOf;
      ptrdiff_t start = _internal._rawRequestLine.indexOf(' ');
      assert(start != -1);
      
      ptrdiff_t end = _internal._rawRequestLine.indexOf(' ', start + 1);
      assert(end != -1);
      
      return _internal._rawRequestLine[start + 1 .. end];
   }

   /// Which worker is processing this request?
   @safe @nogc @property nothrow public auto worker() const { return _internal._worker; }

   /// The host that received the request
   @safe @nogc @property nothrow public auto host() const { return _internal._host; }

   /// Use at your own risk! Raw data from user.
   @safe @nogc @property nothrow public auto requestLine() const { return _internal._rawRequestLine; }

   /++ Is this request coming from a TLS (https) listener?
    + The flag is set by the daemon on its private channel to the worker, so a client can't forge it.
    + ---
    + @endpoint void forceHttps(Request request, Output output)
    + {
    +    if (request.isSecure) return;
    +    output.status = 301;
    +    output.addHeader("location", "https://" ~ request.host ~ request.path);
    + }
    + ---
   +/
   @safe @nogc @property nothrow public bool isSecure() const { return _internal._isSecure; }

   /// Basic http authentication user. Safe only if sent thru https!
   @safe @nogc @property nothrow public auto user() const { return _internal._user; }

   /// Basic http authentication password. Safe only if sent thru https!
   @safe @nogc @property nothrow public auto password() const { return _internal._password; }

   /// The sequence of endpoints called so far
   @safe @nogc @property nothrow public auto route() const { return _internal._routeNames[0.._internal._routeLength]; }

	/// HTTP method
   @safe @property @nogc nothrow public Method method() const
	{
		switch(_internal._method)
		{
			case "GET": return Method.Get; /// GET
			case "POST": return Method.Post; /// POST
			case "HEAD": return Method.Head; /// HEAD
			case "PUT": return Method.Put; /// PUT
			case "DELETE": return Method.Delete; /// DELETE
         case "CONNECT": return Method.Connect; /// CONNECT
         case "OPTIONS": return Method.Options; /// OPTIONS
         case "PATCH": return Method.Patch; /// PATCH
         case "TRACE": return Method.Trace; /// TRACE
         default: return Method.Unknown; /// Unknown
		}
	}


   package enum ParsingStatus
   {
      OK = 0,                 ///
      MaxUploadSizeExceeded,  ///
      InvalidBody,            ///
      InvalidRequest          ///
   }

   /++ A single key-value parameter inside SafeAccess.
   +/
   struct SafeAccessParam(T)
   {
      string key;
      T value;
   }

   /++ Range returned by readAll to iterate over all parameters with the same key.
   +/
   struct SafeAccessReadAllRange(T)
   {
      const(SafeAccessParam!T)[] data;
      string key;

      @safe @nogc nothrow:

      this(const(SafeAccessParam!T)[] data, string key) {
         this.data = data;
         this.key = key;
         advance();
      }

      @property bool empty() const { return data.length == 0; }
      @property const(T) front() const { 
          return data[0].value;
           
      }
      void popFront() {
         data = data[1..$];
         advance();
      }

      private void advance() {
         while (data.length > 0 && data[0].key != key) {
            data = data[1..$];
         }
      }
   }

   /++ Simple structure to safely access data from an associative array.
   + ---
   + // request.cookie returns a SafeAccess!string
   + // get a cookie named "user", default to "anonymous"
   + auto user = request.cookie.read("user", "anonymous");
   +
   + // Access the underlying AA
   + auto data = request.cookie.data;
   + foreach(k,v; data) info(k, " => ", v);
   + ---
   +/
   struct SafeAccess(T)
   {
      public:
      alias Param = SafeAccessParam!T;

      /++
         Read a value. Return defaultValue if key does not exist.
         ---------
         request.cookie.read("user", "anonymous");
         ---------
      +/
      @safe @nogc nothrow auto read(string key, T defaultValue = T.init) const
      {
         foreach(ref p; _data)
         {
            if (p.key == key) {
                return p.value;
                
            }
         }
         return defaultValue;
      }

      /// Check if value exists
      @safe @nogc nothrow bool has(string key) const
      {
         foreach(ref p; _data)
         {
            if (p.key == key) return true;
         }
         return false;
      }

      /// Read all values for a given key, returns a @nogc range
      @safe @nogc nothrow auto readAll(string key) const
      {
         return SafeAccessReadAllRange!T(_data, key);
      }

      /// Return the underlying array
      @safe @nogc nothrow @property auto data() const { return _data; }

      auto toString() const { import std.conv: to; return _data.to!string; }

      int opApply(scope int delegate(string key, ref const(T) value) @safe dg) const @safe
      {
         int result = 0;
         foreach (ref p; _data)
         {
            result = dg(p.key, p.value);
            if (result) break;
         }
         return result;
      }

      int opApply(scope int delegate(string key, ref const(T) value) dg) const
      {
         int result = 0;
         foreach (ref p; _data)
         {
            result = dg(p.key, p.value);
            if (result) break;
         }
         return result;
      }

      private:

      @safe @nogc nothrow this(const ref Param[] data) { _data = data; }
      const Param[] _data;
   }

   /++ Data sent through multipart/form-data.
   +/
   public struct FormData
   {
      string name;         /// Form field name

      string contentType;  /// Content type
      char[] data;         /// Data, if inlined (empty if `isFile() == true`)

      string filename;     /// We have a file attached. Its name.
      string path;         /// If we have a file attached, here it is saved.

      /// Is it a file or is data inlined?
      @safe @nogc nothrow @property bool isFile() const { return !filename.empty; }
   }

   package struct RequestImpl
   {

      pragma(inline, true)
      private string getHeader(string key) {
         foreach(item; _header) if (item.key == key) return item.value;
         return null;
      }

      @safe @nogc nothrow void setRouteNames(immutable(string)[] names) { _routeNames = names; }
      @safe @nogc nothrow void addRoute() { _routeLength++; }

      void process()
      {
         import std.algorithm : splitter;
         import std.string : split, strip;
         import std.process : thisProcessID;
         import std.range : dropOne;

         static string myPID;
         if (myPID.length == 0) myPID = thisProcessID().to!string;

         _headersCopy.clear();
         _headersCopy.append(_rawHeaders);
         immutable headersCopy = cast(string) _headersCopy.array;

         foreach(h; headersCopy.newlineSplitter.dropOne)
         {
            auto colon = h.indexOf(":");
            _header ~= SafeAccessParam!(string)(h[0..colon], h[colon+1..$]);
         }

         _worker = myPID;

         if (auto h = getHeader("host")) _host = h;
         else if (_httpVersion == HttpVersion.HTTP11)
         {
            // Host header is required in HTTP/1.1
            _parsingStatus = ParsingStatus.InvalidRequest;
            return;
         }

         // Read get params
         if (!_rawQueryString.empty)
            parseArgsString(_rawQueryString, _get);

         // Read post params
         try
         {
            import std.algorithm : filter, endsWith, countUntil;
            import std.range : drop, takeOne;
            import std.array : array;

            // The content-type of the body is known for every method (PUT, PATCH, ...),
            // but forms are parsed only for POST, as before.
            if (_method == "POST" || _data.length > 0)
            {
               auto contentType = "application/octet-stream";

               if (auto ct = getHeader("content-type")) {
                  if (!ct.empty) contentType = ct;
               }

               auto cSplitted = contentType.splitter(";");

               _postDataContentType = cSplitted.front.toLower.strip;
               cSplitted.popFront();

               if (_method != "POST") { }
               else if (_postDataContentType == "application/x-www-form-urlencoded")
               {
                  // Ok that's easy...
                  parseArgsString(_data, _post);
               }
               else if (_postDataContentType == "multipart/form-data")
               {
                  // The hard way
                  string boundary;

                  // Usually they declare the boundary (any parameter, any case)
                  foreach(param; parseHeaderParams(contentType.afterFirst(';')))
                     if (param[0] == "boundary") boundary = param[1];

                  // Sometimes they write it on the first line.
                  if (boundary.empty)
                  {
                     auto lines = _data.newlineSplitter.filter!(x => !x.empty).takeOne;

                     if (!lines.empty)
                     {
                        auto firstLine = lines.front;

                        if (firstLine.length < 512 && firstLine.startsWith("--"))
                           boundary = firstLine[2..$].to!string;
                     }
                  }

                  if (!boundary.empty)
                  {
                     bool lastBoundary = false;
                     foreach(chunk; _data.splitter("--" ~ boundary))
                     {
                        // The last one is --boundary--, maybe followed by CRLF and an epilogue
                        if (chunk.startsWith("--"))
                        {
                           lastBoundary = true;
                           break;
                        }

                        // All chunks must end with \r\n (the one before the next delimiter)
                        if (!chunk.endsWith("\r\n"))
                           continue;

                        chunk = chunk[0..$-2];

                        // All chunks must start with \r\n
                        if (!chunk.startsWith("\r\n"))
                           continue;

                        chunk = chunk[2..$];

                        string content_disposition;
                        string content_type = "text/plain";

                        // Part headers, then an empty line, then the content
                        char[] partHeaders;
                        if (chunk.startsWith("\r\n")) chunk = chunk[2..$]; // No headers at all
                        else
                        {
                           auto headersEnd = chunk.indexOf("\r\n\r\n");

                           if (headersEnd < 0)
                              throw new Exception("Invalid boundaries delimitation.");

                           partHeaders = chunk[0..headersEnd];
                           chunk = chunk[headersEnd+4..$];
                        }

                        foreach(line; partHeaders.splitter("\r\n"))
                        {
                           auto colon = line.indexOf(':');
                           if (colon <= 0) continue;

                           auto key = line[0..colon].strip.toLower;
                           auto value = line[colon+1..$].strip;

                           if (key == "content-disposition") content_disposition = value.to!string;
                           else if (key == "content-type") content_type = value.to!string;
                           // Other headers (content-transfer-encoding, ...) are ignored
                        }

                        if (content_disposition.empty) continue;

                        // content-disposition: form-data; name="..."; filename="..."
                        string[string] form_data;
                        foreach(param; parseHeaderParams(content_disposition.afterFirst(';')))
                           form_data[param[0]] = param[1];

                        if ("name" !in form_data) continue;

                        FormData fd;
                        fd.name = form_data["name"];
                        fd.contentType = content_type;

                        if ("filename" !in form_data) fd.data = chunk.to!(char[]);
                        else
                        {
                           fd.filename = form_data["filename"];
                           import std.path : extension;
                           fd.path = saveUpload(chunk, myPID, extension(fd.filename));
                        }

                        _form ~= SafeAccessParam!(FormData)(fd.name, fd);

                     }

                     if (!lastBoundary)
                     {
                        debug warning("Can't parse multipart/form-data content");
                        _parsingStatus = ParsingStatus.InvalidBody;

                        // Something went wrong with parsing, we ignore data.
                        clearFiles();
                        _post = typeof(_post).init;
                        _form = typeof(_form).init;
                     }

                  }
               }
            }
         }
         catch (Exception e) { _parsingStatus = ParsingStatus.InvalidBody; }

         // Read cookies
         if (auto c = getHeader("cookie"))
            parseArgsString!true(c, _cookie);

         if (auto auth = getHeader("authorization"))
         {
            import std.base64 : Base64, Base64Exception;
            import std.string : indexOf;

            if (auth.length > 6 && auth[0..6].toLower == "basic ")
            {
               try
               {
                  auth = (cast(char[])Base64.decode(auth[6..$])).to!string;
                  auto delim = auth.indexOf(":");

                     if (delim < 0) _user = auth;
                     else
                     {
                        _user = auth[0..delim];

                        if (delim + 1 < auth.length)
                           _password = auth[delim+1..$];
                     }

               }
               catch(Base64Exception e)
               {
                  _user = string.init;
                  _password = string.init;
                  debug warning("Authorization header ignored. Error decoding base64.");
               }
            }
         }


      }

      void clearFiles() {
         import std.file : remove, exists;
         foreach(item; _form)
            try {if (exists(item.value.path)) remove(item.value.path); } catch(Exception e) { }
      }

      ~this() { clearFiles(); }

      // Exclusive create (no symlinks, no existing files), readable by the worker's user only
      string saveUpload(const(char)[] data, string pid, string ext)
      {
         import std.path : buildPath;
         import std.conv : octal;

         foreach(attempt; 0..100)
         {
            string path = uploadDir.buildPath("upload_%s_%05d%s".format(pid, _uploadId++, ext));

            version(Posix)
            {
               import core.sys.posix.fcntl : open, O_CREAT, O_EXCL, O_WRONLY, O_NOFOLLOW;
               import core.sys.posix.unistd : write, close;
               import core.stdc.errno : errno, EEXIST, EINTR, ENOENT;
               import std.string : toStringz;

               int fd = open(path.toStringz, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, octal!600);
               if (fd < 0)
               {
                  if (errno == EEXIST) continue; // left by a crashed worker with the same pid
                  if (errno == ENOENT && attempt == 0 && restoreUploadDir()) continue; // /tmp has been cleaned
                  throw new Exception("Can't save the uploaded file");
               }

               scope(exit) close(fd);

               while (data.length > 0)
               {
                  auto w = write(fd, data.ptr, data.length);
                  if (w < 0 && errno == EINTR) continue;
                  if (w <= 0) { import std.file : remove; try remove(path); catch (Exception e) { } throw new Exception("Can't save the uploaded file"); }
                  data = data[w..$];
               }

               return path;
            }
            else
            {
               import std.file : exists, write;
               if (exists(path)) continue;
               if (attempt == 0) restoreUploadDir();
               write(path, data);
               return path;
            }
         }

         throw new Exception("Can't save the uploaded file");
      }


      // A value on each line: `\\` and newlines are escaped (a decoded query string can contain them)
      private static string escapeLine(string s)
      {
         import std.array : replace;
         if (!s.canFind('\\') && !s.canFind('\n')) return s;
         return s.replace("\\", "\\\\").replace("\n", "\\n");
      }

      private static string unescapeLine(string s)
      {
         if (!s.canFind('\\')) return s;

         char[] result;
         result.reserve(s.length);

         for (size_t i = 0; i < s.length; i++)
         {
            if (s[i] == '\\' && i + 1 < s.length)
            {
               i++;
               result ~= (s[i] == 'n') ? '\n' : s[i];
            }
            else result ~= s[i];
         }

         return cast(string)result;
      }

      string serialize()
      {
         DataBuffer!char buffer;

         void line(string s) { buffer.append(escapeLine(s), "\n"); }

         line(_method);
         line(_path);
         line(_httpVersion);
         line(_host);
         line(_user);
         line(_password);
         line(_worker);
         line(_isSecure ? "1" : "0");

         foreach(params; [_header, _cookie, _get, _post])
         {
            line(params.length.to!string);
            foreach(item; params)
            {
               line(item.key);
               line(item.value);
            }
         }

         return cast(string)buffer.array;
      }

      void deserialize(string s)
      {
         import std.conv: to;
         import std.algorithm : splitter;

         auto lines = s.splitter("\n");

         string next()
         {
            auto l = unescapeLine(lines.front);
            lines.popFront();
            return l;
         }

         _method = next();
         _path = next();
         _httpVersion = cast(HttpVersion)next();
         _host = next();
         _user = next();
         _password = next();
         _worker = next();
         _isSecure = (next() == "1");

         foreach(params; [&_header, &_cookie, &_get, &_post])
         {
            immutable length = next().to!size_t;
            foreach(i; 0 .. length)
            {
               auto key = next();
               *params ~= SafeAccessParam!(string)(key, next());
            }
         }
      }

      unittest
      {
         RequestImpl a;
         a._method = "GET";
         a._path = "/a\\b";
         a._httpVersion = HttpVersion.HTTP11;
         a._host = "localhost";
         a._user = "user";
         a._password = "pa\nss\\n";
         a._worker = "1234";
         a._isSecure = true;
         a._header = [SafeAccessParam!string("host", "localhost"), SafeAccessParam!string("empty", "")];
         a._cookie = [SafeAccessParam!string("session", "abc")];
         a._get = [SafeAccessParam!string("x", "a\nb"), SafeAccessParam!string("y\n", "\\"), SafeAccessParam!string("", "")];

         RequestImpl b;
         b.deserialize(a.serialize());

         assert(b._method == a._method && b._path == a._path && b._httpVersion == a._httpVersion);
         assert(b._host == a._host && b._user == a._user && b._password == a._password);
         assert(b._worker == a._worker && b._isSecure == a._isSecure);
         assert(b._header == a._header);
         assert(b._cookie == a._cookie);
         assert(b._get == a._get);
         assert(b._post.length == 0);
      }

      // Fast path for decoding query string and cookies. Avoids unnecessary allocations.
      private static string decodeArg(bool plusAsSpace)(in char[] s)
      {
         import std.uri : decodeComponent;

         bool hasPlus = false;
         bool hasPercent = false;

         foreach(c; s)
         {
            if (c == '%') hasPercent = true;
            else if (c == '+') hasPlus = true;
         }

         static if (plusAsSpace)
         {
            if (hasPlus)
            {
               char[] tmp = s.dup;
               foreach(ref c; tmp) if (c == '+') c = ' ';

               if (hasPercent) return decodeComponent(tmp);
               else return () @trusted { return cast(string) tmp; }();
            }
         }

         if (hasPercent) return decodeComponent(s);
         else return s.idup;
      }

      // Cookies are not always percent-encoded (RFC 6265), and they can come from anywhere: a `%` that
      // doesn't decode is part of the text.
      private static string decodeCookie(in char[] s)
      {
         import std.uri : URIException;

         try return decodeArg!false(s);
         catch (URIException e) return s.idup;
      }

      pragma(inline, true)
      private void parseArgsString(bool isCookie = false)(in char[] s, ref SafeAccessParam!(string)[] output)
      {
         import std.uri : decodeComponent;
         import std.string : translate, split, strip;

         string key;
         size_t curIdx = 0;
         size_t lastIdx = 0;

         static if (isCookie) { bool isSeparator(in char c) { return c == ';' || c == ' '; } }
         else { bool isSeparator(in char c) { return c == '&'; } }

         // `+` is a space only in the form encoding, not in cookies (RFC 6265)
         static if (isCookie) { alias decodeKey = decodeCookie; alias decodeValue = decodeCookie; }
         else { alias decodeKey = decodeArg!false; alias decodeValue = decodeArg!true; }

         searchKey:
            if (curIdx >= s.length)
            {
               if (curIdx != lastIdx) output ~= SafeAccessParam!(string)(decodeKey(s[lastIdx..curIdx]), "");
               return;
            }
            else if(isSeparator(s[curIdx]))
            {
               if (curIdx != lastIdx) output ~= SafeAccessParam!(string)(decodeKey(s[lastIdx..curIdx]), "");

               curIdx++;
               lastIdx = curIdx;
               goto searchKey;
            }
            else if (s[curIdx] == '=')
            {
               key = decodeKey(s[lastIdx..curIdx]);
               curIdx++;
               lastIdx = curIdx;
               goto searchValue;
            }
            else
            {
               curIdx++;
               goto searchKey;
            }

         searchValue:
            if (curIdx >= s.length)
            {
               if (curIdx != lastIdx) output ~= SafeAccessParam!(string)(key, decodeValue(s[lastIdx..curIdx]));
               else output ~= SafeAccessParam!(string)(key, "");
               return;
            }
            else if(isSeparator(s[curIdx]))
            {
               if (curIdx != lastIdx) output ~= SafeAccessParam!(string)(key, decodeValue(s[lastIdx..curIdx]));
               else output ~= SafeAccessParam!(string)(key, "");

               curIdx++;
               lastIdx = curIdx;
               goto searchKey;
            }
            else
            {
               curIdx++;
               goto searchValue;
            }
      }

      unittest
      {
         import std.exception : assertThrown;
         import std.uri : URIException;

         alias P = SafeAccessParam!string;

         auto parse(bool isCookie = false)(string s)
         {
            RequestImpl r;
            P[] output;
            r.parseArgsString!isCookie(s, output);
            return output;
         }

         assert(parse("") == []);
         assert(parse("a=1&b=2") == [P("a", "1"), P("b", "2")]);
         assert(parse("a&b=&c") == [P("a", ""), P("b", ""), P("c", "")]);
         assert(parse("&&a=1&&") == [P("a", "1")]);
         assert(parse("a=1=2") == [P("a", "1=2")]);
         assert(parse("a=1&a=2") == [P("a", "1"), P("a", "2")]);

         // `+` is a space only in the values, `%xx` is decoded everywhere
         assert(parse("k+ey=hello+world") == [P("k+ey", "hello world")]);
         assert(parse("%61=b%20c%2Bd&x=%E2%82%AC") == [P("a", "b c+d"), P("x", "€")]);
         assert(parse("x=a%0Ab") == [P("x", "a\nb")]);

         // Malformed escapes: the worker answers 400
         assertThrown!URIException(parse("x=%zz"));
         assertThrown!URIException(parse("x=%"));
         assertThrown!URIException(parse("%zz=1"));

         // Cookies are separated by `;` and spaces
         assert(parse!true("a=1; b=2") == [P("a", "1"), P("b", "2")]);
         assert(parse!true("a=1;b=2;") == [P("a", "1"), P("b", "2")]);
         assert(parse!true("session=a%3Db") == [P("session", "a=b")]);
         assert(parse!true("a=b+c; d=e%2Bf%20g") == [P("a", "b+c"), P("d", "e+f g")]);
         assert(parse!true("promo=50%; b=%zz; c=%FF; d=%20") == [P("promo", "50%"), P("b", "%zz"), P("c", "%FF"), P("d", " ")]);
      }

      char[] _data;
      SafeAccessParam!(string)[]  _get;
      SafeAccessParam!(string)[]  _post;
      SafeAccessParam!(string)[]  _header;
      SafeAccessParam!(string)[]  _cookie;

      string _path;
      string _method;
      string _host;
      string _postDataContentType;
      string _worker;
      string _user;
      string _password;
      size_t _uploadId;
      size_t _requestId;

      string _rawQueryString;
      string _rawHeaders;
      string _rawRequestLine;

      DataBuffer!char _headersCopy;

      immutable(string)[]  _routeNames;
      size_t               _routeLength;

      HttpVersion _httpVersion;

      bool _isSecure = false;

      SafeAccessParam!(FormData)[] _form;
      ParsingStatus      _parsingStatus = ParsingStatus.OK;

      void clear()
      {
         clearFiles();

         // Keep the capacity of the per-request arrays: assigning null would throw it
         // away and make every request start from a fresh allocation.
         _form.length = 0;   _form.assumeSafeAppend();
         _get.length = 0;    _get.assumeSafeAppend();
         _post.length = 0;   _post.assumeSafeAppend();
         _header.length = 0; _header.assumeSafeAppend();
         _cookie.length = 0; _cookie.assumeSafeAppend();

         _data    = null;
         _path    = string.init;

         _method        = string.init;
         _host          = string.init;
         _user          = string.init;
         _password      = string.init;
         _httpVersion   = HttpVersion.HTTP10;
         _isSecure      = false;

         _rawQueryString   = string.init;
         _rawHeaders       = string.init;
         _rawRequestLine   = string.init;

         _postDataContentType = string.init;

         _parsingStatus = ParsingStatus.OK;

         // The endpoints are always visited in the same compile-time order, so the name
         // table stays valid: just rewind the cursor.
         _routeLength = 0;

         _requestId = 0;
      }
   }

   package RequestImpl* _internal;
}

// The text after the first `sep`, or nothing.
package string afterFirst(string s, char sep) @safe pure nothrow
{
   import std.string : indexOf;
   auto idx = s.indexOf(sep);
   return idx < 0 ? string.init : s[idx+1..$];
}

/+ Parameters of a header value, as in `form-data; name="a"; filename="b;c=d.txt"`
 + (pass what follows the first `;`). Keys are lowercase, values are unquoted.
 + `;` and `=` inside quotes are part of the value; `\"` is an escaped quote.
 + Parameters without `=` are skipped. RFC 9110 §5.6.6
+/
package string[2][] parseHeaderParams(string s) @safe pure
{
   import std.string : strip, toLower, indexOf;

   string[2][] result;

   while (s.length > 0)
   {
      // Find the end of this parameter: the first ; outside quotes
      bool quoted = false;
      size_t end = 0;
      for (; end < s.length; end++)
      {
         if (quoted && s[end] == '\\') { end++; continue; }
         if (s[end] == '"') quoted = !quoted;
         else if (!quoted && s[end] == ';') break;
      }

      auto param = s[0 .. end < s.length ? end : s.length];
      s = end < s.length ? s[end+1..$] : string.init;

      auto eq = param.indexOf('=');
      if (eq < 0) continue;

      string key = param[0..eq].strip.toLower;
      string value = param[eq+1..$].strip;

      if (value.length >= 2 && value[0] == '"' && value[$-1] == '"')
      {
         // Quoted string: drop the quotes and the escapes
         string unquoted;
         auto inner = value[1..$-1];
         for (size_t i = 0; i < inner.length; i++)
         {
            if (inner[i] == '\\' && i + 1 < inner.length) i++;
            unquoted ~= inner[i];
         }
         value = unquoted;
      }

      if (key.length > 0) result ~= [key, value];
   }

   return result;
}

unittest
{
   auto p = parseHeaderParams(` name="a=b"; filename="x;y.txt" ; foo=bar; Boundary="q\"z"; novalue`);
   assert(p == [["name", "a=b"], ["filename", "x;y.txt"], ["foo", "bar"], ["boundary", `q"z`]]);
   assert(parseHeaderParams("") == null);
   assert("multipart/form-data; boundary=abc".afterFirst(';') == " boundary=abc");
}

// Render an unsigned value into a caller-supplied stack buffer. Used on the hot path
// instead of to!string, which would allocate a new string for every response.
package char[] uintToChars(size_t N)(return scope ref char[N] buffer, size_t value) @safe @nogc nothrow pure
{
   size_t idx = N;

   do
   {
      buffer[--idx] = cast(char)('0' + (value % 10));
      value /= 10;
   } while (value > 0 && idx > 0);

   return buffer[idx..N];
}

unittest
{
   char[20] buffer;
   assert(uintToChars(buffer, 0) == "0");
   assert(uintToChars(buffer, 7) == "7");
   assert(uintToChars(buffer, 10) == "10");
   assert(uintToChars(buffer, 200) == "200");
   assert(uintToChars(buffer, 1_234_567) == "1234567");
   assert(uintToChars(buffer, size_t.max) == size_t.max.to!string);

   char[3] status;
   assert(uintToChars(status, 404) == "404");
}

// A header name is a token (RFC 9110, 5.1); a value can't contain CR, LF or NUL (RFC 9110, 5.5)
package bool validHeader(in char[] key, in char[] value) @safe @nogc nothrow pure
{
   import std.ascii : isAlphaNum;

   if (key.length == 0) return false;

   foreach(c; key)
   {
      if (c.isAlphaNum) continue;

      switch(c)
      {
         case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~': continue;
         default: return false;
      }
   }

   foreach(c; value)
      if (c == '\r' || c == '\n' || c == '\0')
         return false;

   return true;
}

// The domain of a cookie goes in the header as it is: no control chars, spaces or `;` (a new attribute)
package bool validCookieDomain(in char[] domain) @safe @nogc nothrow pure
{
   foreach(c; domain)
      if (c <= ' ' || c == ';' || c == 0x7f)
         return false;

   return true;
}

// For the error messages: control chars are shown as `\xNN`
package string escapeControlChars(in char[] s) @safe pure
{
   import std.format : format;

   string result;
   foreach(c; s)
      result ~= (c < ' ' || c == 0x7f) ? format("\\x%02X", c) : [c];

   return result;
}

unittest
{
   assert(validHeader("content-type", "text/html; charset=utf-8"));
   assert(validHeader("x-custom_header.1", ""));
   assert(validHeader("x-tab", "a\tb"));
   assert(validHeader("x-utf8", "città"));

   assert(!validHeader("", "value"));
   assert(!validHeader("x header", "value"));
   assert(!validHeader("x:header", "value"));
   assert(!validHeader("x-header\r\nset-cookie", "a=b"));
   assert(!validHeader("location", "/\r\nset-cookie: a=b"));
   assert(!validHeader("location", "/\nset-cookie: a=b"));
   assert(!validHeader("location", "/\r"));
   assert(!validHeader("location", "/\0"));

   assert(validCookieDomain(""));
   assert(validCookieDomain("example.com"));
   assert(validCookieDomain(".sub.example.com"));
   assert(!validCookieDomain("example.com; Secure"));
   assert(!validCookieDomain("example.com\r\nset-cookie: a=b"));
   assert(!validCookieDomain("example .com"));

   assert(escapeControlChars("a\r\nb") == "a\\x0D\\x0Ab");
}

unittest
{
   import std.exception : assertThrown, assertNotThrown;

   Output output;
   output._internal = new Output.OutputImpl();

   assertNotThrown(output.addHeader("Location", "/somewhere"));
   assertThrown(output.addHeader("location", "/\r\nset-cookie: a=b"));
   assertThrown(output.addHeader("bad header", "value"));
   assert(output._internal._headers.length == 1);

   assertNotThrown(output.setCookie(Cookie("a", "b").domain("example.com")));
   assertThrown(output.setCookie(Cookie("a", "b").domain("example.com\r\nx: y")));
   assert(output._internal._cookies.length == 1);
}

/++ A response to user. Default content-type is "text/html".
+ ---
+ // Set status code to 404
+ output.status = 404
+
+ // Send a response. Same as: output.write("Sorry, page not found.");
+ output ~= "Sorry, page not found.";
+ ---
+/
struct Output
{

	public:

   enum Status : ushort
   {
      SwitchingProtocal = 101,
      OK = 200,
      Created = 201,
      Accepted = 202,
      NonAuthoritativeInformation = 203,
      NoContent = 204,
      ResetContent = 205,
      PartialContent = 206,
      MultipleChoices = 300,
      MovedPermanently = 301,
      Found = 302,
      SeeOther = 303,
      NotModified = 304,
      UseProxy = 305,
      TemporaryRedirect = 307,
      BadRequest = 400,
      Unauthorized = 401,
      PaymentRequired = 402,
      Forbidden = 403,
      NotFound = 404,
      MethodNotAllowed = 405,
      NotAcceptable = 406,
      ProxyAuthenticationRequired = 407,
      RequestTimeout = 408,
      Conflict = 409,
      Gone = 410,
      LengthRequired = 411,
      PreconditionFailed = 412,
      RequestEntityTooLarge = 413,
      RequestURITooLong = 414,
      UnsupportedMediaType = 415,
      RequestedRangeNotSatisfiable = 416,
      ExpectationFailed = 417,
      UnprocessableEntity = 422,
      UpgradeRequired = 426,
      TooManyRequests = 429,
      InternalServerError = 500,
      NotImplemented = 501,
      BadGateway = 502,
      ServiceUnavailable = 503,
      GatewayTimeout = 504,
      HTTPVersionNotSupported = 505
   }

   /// Override ServerinoConfig.setMaxRequestTime(Duration dur) for this request
   @safe void setMaxRequestTime(Duration max) {  _internal._maxRequestTime = max; }

   deprecated("Use .setMaxRequestTime(Duration dur) instead")
   alias setTimeout = setMaxRequestTime;

   /++
   + Add a http header.
   + You can't set `content-length`, `date`, `server`, `status` or `transfer-encoding` headers. They are managed by serverino internally.
   + Throws if the name is not a valid header name or the value contains `\r`, `\n` or `\0`.
   + ---
   + // Set content-type to json, default is text/html
   + output.addHeader("content-type", "application/json");
   + output.addHeader("expire", 3.days);
   + ---
   +/
	@safe void addHeader(in string key, in string value)
   {
      string k = key.toLower;

      static immutable string[] reservedHeaders = ["content-length", "date", "server", "status", "transfer-encoding"];

      if (reservedHeaders.assumeSorted.contains(k))
      {
         warning("You can't set `", key, "` header. It's managed by serverino internally.");
         if (k == "status") warning("Use `output.status = XXX` instead.");
         else if (k == "server") warning("Use `config.enableServerSignature(true)` instead");
         return;
      }

      // A newline would end the header and start another one (or the body): see validHeader
      if (!validHeader(k, value))
         throw new Exception("Invalid header `" ~ key.escapeControlChars ~ "`: the name must be a token, the value can't contain \\r, \\n or \\0.");

      _internal._dirty = true;
      _internal._headers ~= KeyValue(k, value);
   }

   /// Ditto
   @safe void addHeader(in string key, in Duration dur) {
      import std.datetime : ClockType;
      addHeader(key, Clock.currTime!(ClockType.coarse) + dur);
   }

   /// Ditto
   @safe void addHeader(in string key, in SysTime time) { addHeader(key, toHTTPDate(time)); }

   /// Clear all headers.
   @safe void clearHeaders() { _internal._headers.length = 0; }

   /** Serve a file from disk. If you want to delete the file after serving it, use `serveFile!(OnFileServed.deleteFile)`.
    * Returns `false` if the file doesn't exist: the status is then set to 404, with an empty body.
    * The same if the worker is not allowed to read it, with status 403.
    * ---
    * // Serve a file from disk
    * output.serveFile("path/to/file.html");
    * ---
    */
   bool serveFile(OnFileServed action = OnFileServed.KeepFile)(const string path, bool guessMime = true)
   {
      import std.file : exists, getSize, isFile;
      import std.path : extension, baseName;
      import std.stdio : File;

      if (!exists(path) || !isFile(path))
      {
         warning("Trying to serve file `", baseName(path),"` (absolute path: `" ~ path ~ "`), but it doesn't exists on disk.");

         if (path.startsWith("/") && exists("." ~ path) && isFile("." ~ path))
            warning("Do you mean `." ~ path ~ "`, maybe?");

         // Answer 404 (and stop here, as for any other response). The body is left empty:
         // the caller can still write its own, or change the status, after a `false`.
         status = 404;
         return false;
      }

      // Serve only what the worker's user can read (see setWorkerUser)
      version(Posix)
      {
         import core.sys.posix.unistd : access, R_OK;
         import std.string : toStringz;

         if (access(path.toStringz, R_OK) != 0)
         {
            warning("Trying to serve file `", path, "`, but the worker is not allowed to read it.");
            status = 403;
            return false;
         }
      }

      _internal._dirty = true;

      if (!_internal._headers.canFind!(x=>x.key == "content-type"))
      {
         string header = "application/octet-stream";

         if (guessMime)
         {
            immutable mimes =
            [
               // Text/document formats
               ".html" : "text/html", ".htm" : "text/html", ".shtml" : "text/html", ".css" : "text/css", ".xml" : "text/xml",
               ".txt" : "text/plain", ".md" : "text/markdown", ".csv" : "text/csv", ".yaml" : "text/yaml", ".yml" : "text/yaml",
               ".log" : "text/plain", ".ini" : "text/plain", ".conf" : "text/plain", ".cfg" : "text/plain",
               ".toml" : "application/toml", ".tsv" : "text/tab-separated-values",
               ".vtt" : "text/vtt", ".srt" : "application/x-subrip", ".ics" : "text/calendar", ".vcf" : "text/vcard",
               ".diff" : "text/x-diff", ".patch" : "text/x-diff", ".sql" : "application/sql",
               ".jad" : "text/vnd.sun.j2me.app-descriptor", ".wml" : "text/vnd.wap.wml", ".htc" : "text/x-component",

               // Image formats
               ".gif" : "image/gif", ".jpeg" : "image/jpeg", ".jpg" : "image/jpeg", ".png" : "image/png",
               ".tif" : "image/tiff", ".tiff" : "image/tiff", ".wbmp" : "image/vnd.wap.wbmp",
               ".ico" : "image/x-icon", ".jng" : "image/x-jng", ".bmp" : "image/x-ms-bmp",
               ".svg" : "image/svg+xml", ".svgz" : "image/svg+xml", ".webp" : "image/webp",
               ".avif" : "image/avif", ".heic" : "image/heic", ".heif" : "image/heif", ".jxl" : "image/jxl",

               // Web fonts
               ".woff" : "application/font-woff", ".woff2": "font/woff2", ".ttf" : "font/ttf", ".otf" : "font/otf",
               ".eot" : "application/vnd.ms-fontobject", ".ttc" : "font/collection",

               // Archives and applications
               ".jar" : "application/java-archive", ".war" : "application/java-archive", ".ear" : "application/java-archive",
               ".json" : "application/json", ".hqx" : "application/mac-binhex40", ".doc" : "application/msword",
               ".pdf" : "application/pdf", ".ps" : "application/postscript", ".eps" : "application/postscript",
               ".ai" : "application/postscript", ".rtf" : "application/rtf", ".m3u8" : "application/vnd.apple.mpegurl",
               ".xls" : "application/vnd.ms-excel", ".ppt" : "application/vnd.ms-powerpoint", ".wmlc" : "application/vnd.wap.wmlc",
               ".kml" : "application/vnd.google-earth.kml+xml", ".kmz" : "application/vnd.google-earth.kmz",
               ".7z" : "application/x-7z-compressed", ".cco" : "application/x-cocoa",
               ".jardiff" : "application/x-java-archive-diff", ".jnlp" : "application/x-java-jnlp-file",
               ".run" : "application/x-makeself", ".pl" : "application/x-perl", ".pm" : "application/x-perl",
               ".prc" : "application/x-pilot", ".pdb" : "application/x-pilot", ".rar" : "application/x-rar-compressed",
               ".rpm" : "application/x-redhat-package-manager", ".sea" : "application/x-sea",
               ".swf" : "application/x-shockwave-flash", ".sit" : "application/x-stuffit", ".tcl" : "application/x-tcl",
               ".tk" : "application/x-tcl", ".der" : "application/x-x509-ca-cert", ".pem" : "application/x-x509-ca-cert",
               ".crt" : "application/x-x509-ca-cert", ".xpi" : "application/x-xpinstall", ".xhtml" : "application/xhtml+xml",
               ".xspf" : "application/xspf+xml", ".zip" : "application/zip",
               ".br" : "application/x-brotli", ".gz" : "application/gzip",
               ".bz2" : "application/x-bzip2", ".xz" : "application/x-xz",
               ".tar" : "application/x-tar", ".tgz" : "application/gzip", ".zst" : "application/zstd",
               ".epub" : "application/epub+zip", ".apk" : "application/vnd.android.package-archive",
               ".sh" : "application/x-sh", ".py" : "text/x-python",

               // Generic binary files
               ".bin" : "application/octet-stream", ".exe" : "application/octet-stream", ".dll" : "application/octet-stream",
               ".deb" : "application/octet-stream", ".dmg" : "application/octet-stream", ".iso" : "application/octet-stream",
               ".img" : "application/octet-stream", ".msi" : "application/octet-stream", ".msp" : "application/octet-stream",
               ".msm" : "application/octet-stream",

               // Office documents
               ".docx" : "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
               ".xlsx" : "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
               ".pptx" : "application/vnd.openxmlformats-officedocument.presentationml.presentation",
               ".odt" : "application/vnd.oasis.opendocument.text",
               ".ods" : "application/vnd.oasis.opendocument.spreadsheet",
               ".odp" : "application/vnd.oasis.opendocument.presentation",

               // Audio formats
               ".mid" : "audio/midi", ".midi" : "audio/midi", ".kar" : "audio/midi",
               ".mp3" : "audio/mpeg", ".ogg" : "audio/ogg", ".m4a" : "audio/x-m4a",
               ".ra" : "audio/x-realaudio", ".opus" : "audio/opus", ".aac" : "audio/aac",
               ".flac" : "audio/flac", ".wav" : "audio/wav", ".weba" : "audio/webm", ".m4b" : "audio/mp4",

               // Video
               ".3gpp" : "video/3gpp", ".3gp" : "video/3gpp", ".mp4" : "video/mp4",
               ".mpeg" : "video/mpeg", ".mpg" : "video/mpeg", ".mov" : "video/quicktime",
               ".webm" : "video/webm", ".flv" : "video/x-flv", ".m4v" : "video/x-m4v",
               ".mng" : "video/x-mng", ".asx" : "video/x-ms-asf", ".asf" : "video/x-ms-asf",
               ".wmv" : "video/x-ms-wmv", ".avi" : "video/x-msvideo",
               ".mkv" : "video/x-matroska", ".ogv" : "video/ogg",

               // Web development
               ".js" : "application/javascript", ".mjs" : "application/javascript", ".cjs" : "application/javascript",
               ".wasm" : "application/wasm",
               // NOTE: ".ts" is ambiguous (MPEG transport stream vs TypeScript): HLS wins, since ".m3u8" is served too.
               ".ts" : "video/mp2t",
               ".map" : "application/json", ".jsonld" : "application/ld+json",
               ".webmanifest" : "application/manifest+json", ".xslt" : "application/xslt+xml",
               ".gltf" : "model/gltf+json", ".glb" : "model/gltf-binary",
               ".atom" : "application/atom+xml", ".rss" : "application/rss+xml",
               ".mml" : "text/mathml"
            ];

            import std.uni : toLower;
            if (auto mime = path.extension.toLower in mimes)
               header = *mime;
         }

         addHeader("content-type", header);
      }

      import std.path : absolutePath;

      _internal._deleteOnClose = action == OnFileServed.DeleteFile;
      _internal._sendFile = absolutePath(path);

      return true;
    }


   /++ Add or edit a cookie.
   + To delete a cookie, use cookie.invalidate() and then setCookie(cookie)
   +/
   @safe void setCookie(Cookie c)
   {
      _internal._dirty = true;

      if (!c._valid)
         throw new Exception("Invalid cookie. Please use Cookie(name, value) to create a valid cookie.");

      // Name, value and path are encoded, the domain is written as it is
      if (!c._domain.validCookieDomain)
         throw new Exception("Invalid cookie domain `" ~ c._domain.escapeControlChars ~ "`.");

     _internal._cookies ~= c;
   }


   /// Read status.
   @safe @nogc @property nothrow ushort status() 	{ return _internal._status; }

   /// Set response status. 200 by default.
   @safe @property void status(ushort status)
   in { assert(status >= 100 && status <= 599, "Invalid status set"); }
   do {
      _internal._dirty = true;
      _internal._status = status;
   }

   /**
   * Syntax sugar. Easier way to write output.
   * Example:
   * --------------------
   * output ~= "Hello world";
   * output ~= cast(ubyte[]) read("logo.png"); // Arrays of bytes are written as they are
   * output ~= 42;                             // Anything else is converted with to!string
   * --------------------
   */
	void opOpAssign(string op, T)(T data) if (op == "~")
   {
      import std.traits : Unqual;

      // Bytes, and chars that are already UTF-8, go out as they are: to!string would
      // print an array of bytes as "[1, 2, 3]", and copy the chars
      static if (is(T : const(E)[], E) && (is(Unqual!E == ubyte) || is(Unqual!E == byte) || is(Unqual!E == char) || is(Unqual!E == void)))
         write(cast(const(void)[]) data[]);
      else
         write(data.to!string);
   }

   /**
   * Mute/unmute output. If false, serverino will not send any data to user.
   * --------------------
   * output = false; // Mute the output.
   * output ~= "Hello world"; // Serverino will not send this to user.
   * --------------------
   */
   void opAssign(in bool v) {
      _internal._zeroBody = !v;
   }

   /**
   * Clear the output buffer.
   * --------------------
   * output ~= "<html><body>Hello world</body></html>"; // Output is a simple webpage
   * output = null; // Now output is null
   * --------------------
   */
   void opAssign(in typeof(null) v) {
      clear();
   }

   /// Write data to output. You can write as many times as you want.
   @safe void write(string data = string.init) { write(data.representation); }

   /// Ditto
   @safe void write(in void[] data)
   {
      _internal._dirty = true;
      sendData(data);
   }

   /// Clear the output buffer.
   @safe void clear() { _internal._sendBuffer.clear(); }


   struct KeyValue
	{
		@safe this (in string key, in string value) { this.key = key; this.value = value; }
		string key;
		string value;
	}

   package:

   @safe void sendData(const string data) { sendData(data.representation); }
   @safe void sendData(bool force = false)(const void[] data)
   {
      _internal._dirty = true;
      _internal._sendBuffer.append(cast(const char[])data);
   }

   @safe static string toHTTPDate(SysTime t) {

      string data;
      data.reserve(32);

      // Get the time in GMT
      SysTime gmt = t.toUTC();

      // Lookup tables for days and months and time
      enum lookup_dd = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
      enum lookup_mm = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
      enum lookup_60 = ["00", "01", "02", "03", "04", "05", "06", "07", "08", "09", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20", "21", "22", "23", "24", "25", "26", "27", "28", "29", "30", "31", "32", "33", "34", "35", "36", "37", "38", "39", "40", "41", "42", "43", "44", "45", "46", "47", "48", "49", "50", "51", "52", "53", "54", "55", "56", "57", "58", "59"];

      // Format the time in GMT
      return lookup_dd[gmt.dayOfWeek] ~ ", " ~ lookup_60[gmt.day] ~ " " ~ lookup_mm[gmt.month-1] ~ " " ~ gmt.year.to!string ~ " "
         ~ lookup_60[gmt.hour] ~ ":"
         ~ lookup_60[gmt.minute] ~ ":"
         ~ lookup_60[gmt.second] ~ " GMT";
   }

   struct OutputImpl
   {
      Cookie[]        _cookies;
      KeyValue[]  	 _headers;
      bool            _keepAlive;
      string          _httpVersion;
      ushort          _status;
      Duration        _maxRequestTime;
      bool            _dirty;
      DataBuffer!char _sendBuffer;
      DataBuffer!char _headersBuffer;
      string          _sendFile;
      size_t          _sendFileSize;
      bool            _zeroBody;
      bool            _doNotSendBody;  // Send real content-length header also if !_zeroBody is false (HEAD request)
      bool            _websocket;
      bool            _deleteOnClose;
      bool            _signature;

      private static immutable string[ushort] StatusCode;

      private shared static this() {

         StatusCode = [
            101: "Switching Protocols",

            200: "OK", 201 : "Created", 202 : "Accepted", 203 : "Non-Authoritative Information", 204 : "No Content", 205 : "Reset Content", 206 : "Partial Content",

            300 : "Multiple Choices", 301 : "Moved Permanently", 302 : "Found", 303 : "See Other", 304 : "Not Modified", 305 : "Use Proxy", 307 : "Temporary Redirect",

            400 : "Bad Request", 401 : "Unauthorized", 402 : "Payment Required", 403 : "Forbidden", 404 : "Not Found", 405 : "Method Not Allowed",
            406 : "Not Acceptable", 407 : "Proxy Authentication Required", 408 : "Request Timeout", 409 : "Conflict", 410 : "Gone",
            411 : "Length Required", 412 : "Precondition Failed", 413 : "Request Entity Too Large", 414 : "Request-URI Too Long", 415 : "Unsupported Media Type",
            416 : "Requested Range Not Satisfiable", 417 : "Expectation Failed", 422 : "Unprocessable Content", 426 : "Upgrade Required",
            429 : "Too Many Requests",

            500 : "Internal Server Error", 501 : "Not Implemented", 502 : "Bad Gateway", 503 : "Service Unavailable", 504 : "Gateway Timeout", 505 : "HTTP Version Not Supported"
         ];

      }


      @safe void buildHeaders()
      {
         import std.uri : encodeComponent, encode;
         import std.array : appender;
         import std.datetime : ClockType;

         bool has_content_type = false;

         _headersBuffer.clear();

         if (_status == 200) _headersBuffer.append(_httpVersion, " 200 OK\r\n");
         else
         {
            string statusDescription;
            immutable item = _status in StatusCode;
            if (item != null) statusDescription = *item;
            else statusDescription = "Unknown";

            char[8] statusDigits = void;
            _headersBuffer.append(_httpVersion, " ", uintToChars(statusDigits, _status), " ", statusDescription, "\r\n");
         }

         version(SERVERINO_TESTS) { }
         else
         {
            import std.datetime : SysTime, seconds, Clock;
            import serverino.common : CoarseTime;

            // The date changes at most once per second: keep the whole header line cached
            // and use the (much cheaper) monotonic clock to know when it went stale.
            static CoarseTime _lastDate = CoarseTime.zero;
            static string _cachedDateLine;

            immutable _now = CoarseTime.currTime;
            if (_cachedDateLine.length == 0 || _now - _lastDate >= 1.seconds)
            {
               _cachedDateLine = "date: " ~ Output.toHTTPDate(Clock.currTime!(ClockType.coarse)) ~ "\r\n";
               _lastDate = _now;
            }
            _headersBuffer.append(_cachedDateLine);
         }

         // These headers are ignored if we are sending a websocket response
         if (!_websocket)
         {
            if (!_keepAlive) _headersBuffer.append("connection: close\r\n");
            else _headersBuffer.append("connection: keep-alive\r\n");

            if (_sendFile.length > 0)
            {
               char[24] fsDigits = void;
               _headersBuffer.append("content-length: ", uintToChars(fsDigits, _sendFileSize), "\r\n");
            }
            else if (_zeroBody) _headersBuffer.append("content-length: 0\r\n");
            else
            {
               char[24] clDigits = void;
               _headersBuffer.append("content-length: ", uintToChars(clDigits, _sendBuffer.length), "\r\n");
            }

            if (_signature)
            {
               static immutable serverino_signature_header = "server: serverino/" ~ SERVERINO_MAJOR.to!string ~ "." ~ SERVERINO_MINOR.to!string ~ "\r\n";
               _headersBuffer.append(serverino_signature_header);
            }
         }

         // send user-defined headers
         foreach(const ref header;_headers)
         {
            _headersBuffer.append(header.key, ": ", header.value, "\r\n");
            if (header.key == "content-type") has_content_type = true;
         }

         // Default content-type is text/html if not defined by user
         if (!has_content_type && !_zeroBody)
            _headersBuffer.append("content-type: text/html;charset=utf-8\r\n");

         // If required, I add headers to write cookies
         foreach(Cookie c;_cookies)
         {
            _headersBuffer.append(format("set-cookie: %s=%s", encodeComponent(c._name), encodeComponent(c._value)));

            if (c._maxAge != Duration.zero)
            {
               if (c._maxAge.isNegative) _headersBuffer.append("; Max-Age=-1");
               else _headersBuffer.append(format("; Max-Age=%s", c._maxAge.total!"seconds"));
            }
            else if (c._expire != SysTime.init)
            {
               _headersBuffer.append(format("; Expires=%s",  Output.toHTTPDate(c._expire)));
            }

            if (!c._path.length == 0) _headersBuffer.append(format("; path=%s", c._path.encode));
            if (!c._domain.length == 0) _headersBuffer.append(format("; domain=%s", c._domain));

            if (c._sameSite != Cookie.SameSite.NotSet)
            {
               if (c._sameSite == Cookie.SameSite.None) c._secure = true;
               _headersBuffer.append(format("; SameSite=%s", c._sameSite.to!string));
            }

            if (c._secure) _headersBuffer.append(format("; Secure"));
            if (c._httpOnly) _headersBuffer.append(format("; HttpOnly"));

            _headersBuffer.append("\r\n");
         }

         _headersBuffer.append("\r\n");
      }

      void clear()
      {
         // HACK
         _maxRequestTime = 0.seconds;
         _httpVersion = HttpVersion.HTTP10;
         _dirty = false;
         _status = 200;
         _cookies = null;   // Cookie has no default ctor, so its capacity can't be kept
         _headers.length = 0; _headers.assumeSafeAppend();
         _keepAlive = false;
         _headersBuffer.clear();
         _sendBuffer.clear();
         _zeroBody = false;
         _doNotSendBody = false;
         _websocket = false;
         _sendFile = null;
         _sendFileSize = 0;
         _deleteOnClose = false;
      }
   }

   OutputImpl* _internal;
}

/** A low-level representation of a WebSocket message. Probably you don't need to use this directly.
* ---
* auto msg = WebSocketMessage("Hello world");
* auto msg2 = WebSocketMessage(WebSocketMessage.OpCode.Text, "Hello world");
* auto msg3 = WebSocketMessage(WebSocketMessage.OpCode.Ping, "Ping me back!");
* auto msg4 = WebSocketMessage(WebSocketMessage.OpCode.Binary, [1, 2, 3, 4]);
* ---
**/
struct WebSocketMessage
{
   import std.traits : isSomeString, isBasicType, isArray, Unqual;
   import std.range : ElementType;

   enum OpCode : ushort
   {
      Continue = 0x0 << 8,   /// If you send a message in parts, you must use this opcode for all parts except the first one.
      Text = 0x1 << 8,       /// Text message
      Binary = 0x2 << 8,     /// Binary message
      Close = 0x8 << 8,      /// Close connection
      Ping = 0x9 << 8,       /// Ping message
      Pong = 0xA << 8,       /// Pong (response to ping)
   }

   /// Build a WebSocket message.
   this(OpCode opcode, string payload)
   {
      this._opcode = opcode;
      this.payload = payload.representation.dup;
   }

   /// Ditto
   this(OpCode opcode, ubyte[] payload)
   {
      this._opcode = opcode;
      this.payload = payload.dup;
   }

   /// Ditto
   this(T)(OpCode opcode, T payload)
   if (isSomeString!T) { this(opcode, cast(string)payload); }

   this(T)(OpCode opcode, T payload)
   if (isBasicType!T) { this(opcode, (cast(ubyte*)(&payload))[0..T.sizeof]); }

   this(T)(OpCode opcode, T payload)
   if (isArray!T && isBasicType!(ElementType!T)) { this(opcode, cast(ubyte[])payload);}

   /++ Build an empty message with the given opcode, for the control frames
    +  that carry no payload.
    +
    +  Without this overload `WebSocketMessage(OpCode.Close)` would pick the
    +  generic single-argument constructor below and build a *binary* message
    +  carrying the opcode as its payload, instead of a close frame.
   +/
   this(OpCode opcode) { this._opcode = opcode; }

   /// Ditto
   this(T)(T payload) if (!is(Unqual!T == OpCode)) { this(OpCode.Binary, payload); }

   /// Ditto
   this(string payload) { this(OpCode.Text, payload); }

   // Ditto
   this(ubyte[] payload) { this(OpCode.Binary, payload); }

   /// Return a string representation of the payload.
   string asString() const { return cast(string)cast(char[])payload; }

   /** Return the payload as a specific type.
   * ---
   * auto msg = WebSocketMessage("Hello world");
   * auto str = msg.as!string;
   * ---
   **/
   T as(T)() const
   if (!isArray!T)
   {
      static if (is(T == string)) return asString();
      else return *cast(T*)payload.ptr;
   }

   /// Ditto
   T as(T)() const
   if (isArray!T)
   {
      return cast(T)payload;
   }

   auto opcode() const { return this._opcode; }

   /// Is this message valid?
   bool     isValid = false;

   private:
   OpCode   _opcode;
   ubyte[]  payload;

   alias isValid this;
}

/** A WebSocket. You can use this to send and receive WebSocket messages.
* ---
* websocket.send("Hello world");      // Send a message to client
* auto msg = websocket.receiveMessage();  // Receive a message from client
* ---
**/
class WebSocket
{
   /// Create a WebSocket. If you are using this as client, you should pass WebSocket.Role.Client as second parameter.
   this(Socket socket, WebSocket.Role role = WebSocket.Role.Server) { _socket = socket; _role = role; }

   /// Return the underlying socket.
   Socket socket() { _isDirty = true; return this._socket; }

   /// Set a callback to be called when a message is received. Return true to propagate the message to the next callback.
   bool delegate(in WebSocketMessage msg) onMessage;

   /// Set a callback to be called when a close message is received. Return true to propagate the message to the next callback.
   bool delegate(in WebSocketMessage msg) onCloseMessage;

   /// Set a callback to be called when a text message is received. Return true to propagate the message to the next callback.
   bool delegate(in string msg) onTextMessage;

   /// Set a callback to be called when a binary message is received. Return true to propagate the message to the next callback.
   bool delegate(in ubyte[] msg) onBinaryMessage;

   /** Try to send buffered data, if any. Returns false if there is still data to send. (only for non-blocking sockets) */
   bool send() { trySend(); return _leftover.length == 0; }

   /** Send a message. You can send a string, a basic type or an array of a basic type.
   * ---
   * websocket.send(cast(int)123456);
   * websocket.send("Hello!");
   * ---
   **/
   auto send(T)(T data) {  return sendMessage(WebSocketMessage(data)); }

   /// Send a close message.
   auto sendClose() { return sendMessage(WebSocketMessage(WebSocketMessage.OpCode.Close)); }

   /// Send a ping message. The peer should reply with a pong.
   auto sendPing() {
      import std.uuid : randomUUID;
      return sendMessage(WebSocketMessage(WebSocketMessage.OpCode.Ping, randomUUID.data));
   }

   /** Send a custom message. flagFIN is true by default and should be true for most cases.
   *   You want to set it to false if you are sending a message in parts. The last part should have flagFIN set to true.
   *   The masked parameter is false by default and should be false for most cases. It is used if a message is sent from a client to a server.
   * Returns: false if the message is partially sent. The leftover data will be sent on the next sending cycle or using sendLeftover()
   * ---
   * auto msg = WebSocketMessage(WebSocketMessage.OpCode.Text, "Hello world");
   * ws.sendMessage(msg);
   * ---
   **/
   auto sendMessage(WebSocketMessage message, bool flagFIN = true)
   {
      bool masked = (_role == WebSocket.Role.Client);

      _isDirty = true;

      ubyte[] buffer = new ubyte[2 + 8 + 4 + message.payload.length];
      ubyte[4] mask = void;

      ushort header = 0;

      if (flagFIN) header |= Flags.FIN;
      header |= message.opcode;

      import std.system : endian, Endian;
      import std.bitmanip : swapEndian;
      import std.random : uniform;

      static if (endian == Endian.littleEndian)
         header = swapEndian(header);

      buffer[0..2] = (cast(ubyte*)(&header))[0..2];

      size_t curIdx = 2;

      if (message.payload.length < 126) buffer[1] = cast(ubyte)message.payload.length & ~Flags.MASK;
      else if (message.payload.length < 65_536)
      {
         static if(endian == Endian.littleEndian) const ushort len = swapEndian(cast(ushort) message.payload.length);
         else const ushort len = cast(ushort) message.payload.length;

         buffer[1] = 126 & ~Flags.MASK;
         buffer[2..4] = (cast(ubyte*)(&len))[0..2];

         curIdx = 4;
      }
      else
      {
         static if(endian == Endian.littleEndian) const ulong len = swapEndian(cast(ulong) message.payload.length);
         else const ulong len = cast(ulong) message.payload.length;

         buffer[1] = 127 & ~Flags.MASK;
         buffer[2..10] = (cast(ubyte*)(&len))[0..8];

         curIdx = 10;
      }

      if (masked)
      {
         uint rnd = uniform(0, uint.max);
         buffer[1] |= Flags.MASK;
         mask[0..4] = (cast(ubyte*)(&rnd))[0..4];
         buffer[curIdx..curIdx+4] = mask[0..4];
         curIdx += 4;
      }

      buffer[curIdx..curIdx+message.payload.length] = message.payload;

      if (masked)
         foreach(i, ref b; buffer[curIdx..$])
            b ^= mask[i % 4];

      curIdx += message.payload.length;

      return trySend(buffer[0..curIdx]);
   }

   /** If there is any data to send, it will be sent on next send() call **/
   bool isSendBufferEmpty() const { return _leftover.length == 0; }

   /** Receive a message from the WebSocket. There could be more than one message in the buffer
   *   so you should call this function in a loop until it returns an invalid message.
   * ---
   * auto msg = ws.receiveMessage();
   * if (msg.isValid) writeln("Received: ", msg.as!string);
   * ---
   **/
   WebSocketMessage receiveMessage()
   {
      import std.socket : wouldHaveBlocked;
      WebSocketMessage msg = tryParse();

      if (msg.isValid)
         return msg;

      ubyte[4096] buffer = void;
      again: auto received = _socket.receive(buffer);

      if (received == 0)
      {
         kill("connection closed");
         return WebSocketMessage.init;
      }

      if (received < 0)
      {
         version(Posix)
         {
            import core.stdc.errno : errno, EINTR;
            if (errno == EINTR) goto again;
         }

         if (!_socket.isAlive || !wouldHaveBlocked) kill("error receiving data");
         return WebSocketMessage.init;
      }

      _toParse ~= buffer[0..received];
      return tryParse();
   }

   /// Close the WebSocket connection.
   static void kill(string reason) { _killReason = reason; _kill = true; }

   /// Is the WebSocket connection closed?
   static bool killRequested() { return _kill; }

   /// Why the WebSocket connection was closed?
   static string killReason() { return _killReason; }

   /// Returns true if the WebSocket is dirty.
   bool isDirty() { return _isDirty; }

   enum Role
   {
      Server,
      Client
   }

   private:

   bool trySend(ubyte[] data = [])
   {
      import std.socket : wouldHaveBlocked;

      if (_leftover.length > 0)
      {
         leftover_again: auto ret = _socket.send(_leftover);

         // Not sent
         if (ret < 0)
         {
            version(Posix)
            {
               import core.stdc.errno : errno, EINTR;
               if (errno == EINTR) goto leftover_again;
            }

            if (wouldHaveBlocked())
            {
               _leftover ~= data;
               return true; // Partial
            }

            WebSocket.kill("error sending data");
            return false;
         }

         // Data sent
         else
         {
            _leftover = _leftover[ret..$];

            // Partial sent
            if (_leftover.length > 0)
            {
               _leftover ~= data;
               return true; // partial
            }
         }
      }

      if (data.length > 0)
      {
         again: auto ret = _socket.send(data);

         // Not sent
         if (ret < 0)
         {
            version(Posix)
            {
               import core.stdc.errno : errno, EINTR;
               if (errno == EINTR) goto again;
            }

            if (wouldHaveBlocked())
            {
               _leftover ~= data;
               return true; // Partial
            }

            WebSocket.kill("error sending data");
            return false;
         }

         // Data sent
         else
         {
            // Partial sent
            if (ret < data.length)
            {
               _leftover ~= data[ret..$];
               return true; // partial
            }
         }
      }

      _leftover.length = 0;
      return true; // All sent
   }

   WebSocketMessage tryParse()
   {
      _isDirty = true;

      while(true)
      {
         if (_toParse.length == 0) return WebSocketMessage.init;


         ubyte[] cursor = _toParse;

         if (cursor.length < 2)
         {
            return WebSocketMessage.init;
         }

         // Network byte order. Copied, not cast: cursor can start at any (unaligned) offset.
         import std.bitmanip : bigEndianToNative;

         const ushort header = bigEndianToNative!ushort(cursor[0..2]);

         cursor = cursor[2..$];

         bool flagFIN   = (header & Flags.FIN) == Flags.FIN;
         bool flagMASK  = (header & Flags.MASK) == Flags.MASK;

         auto opcode = cast(ushort)(header & (0xF << 8)); // MASK = 0xF<<8

         auto payloadLength = cast(size_t)cast(byte)(header & Flags.PAYLOAD_MASK);
         ubyte[] payload;
         ubyte[] mask = [0, 0, 0, 0];

         if (payloadLength == 126)
         {
            if (cursor.length < ushort.sizeof)
               return WebSocketMessage.init;

            payloadLength = bigEndianToNative!ushort(cursor[0..ushort.sizeof]);

            cursor = cursor[ushort.sizeof..$];
         }
         else if (payloadLength == 127)
         {
            if (cursor.length < ulong.sizeof)
               return WebSocketMessage.init;

            immutable ulong len64 = bigEndianToNative!ulong(cursor[0..ulong.sizeof]);

            // Don't let a client make us wait (and buffer) for an impossible message
            if (len64 > size_t.max / 2)
               throw new Exception("WebSocket frame too large");

            payloadLength = cast(size_t)len64;

            cursor = cursor[ulong.sizeof..$];
         }

         if (flagMASK)
         {
            if (cursor.length < 4)
               return WebSocketMessage.init;

            mask = cursor[0..4];
            cursor = cursor[4..$];
         }


         if (cursor.length < payloadLength)
            return WebSocketMessage.init;

         payload = cursor[0..payloadLength];

         if (flagMASK)
            foreach(i, ref ubyte b; payload)
               b ^= mask[i % 4];

         _toParse = cursor[payloadLength..$];

         WebSocketMessage.OpCode msgOpcode;
         ubyte[] msgData;

         // Control frames (close, ping, pong) are never fragmented, but they can arrive
         // between the fragments of a message: they must not touch the fragments.
         if ((opcode & WebSocketMessage.OpCode.Close) != 0)
         {
            msgOpcode = cast(WebSocketMessage.OpCode)opcode;
            msgData = payload.dup;
         }
         else
         {
            // Only the first fragment tells what the message is: the others are Continue.
            if (opcode != WebSocketMessage.OpCode.Continue)
               _fragmentOpcode = cast(WebSocketMessage.OpCode)opcode;

            _parsedData ~= payload;

            if (!flagFIN)
               continue;

            msgOpcode = _fragmentOpcode;
            msgData = _parsedData;

            _parsedData = null;
            _fragmentOpcode = WebSocketMessage.OpCode.Continue;
         }

         if (msgOpcode == WebSocketMessage.OpCode.Ping)
         {
            debug log("PING received, sending PONG");
            sendMessage(WebSocketMessage(WebSocketMessage.OpCode.Pong, msgData));
            continue; // Another message may already be in the buffer
         }

         auto msg = WebSocketMessage(msgOpcode, msgData);

         msg.isValid = true;

         bool propagate = true;

         switch(msgOpcode)
         {
            case WebSocketMessage.OpCode.Binary:
               if (propagate && onBinaryMessage !is null) propagate = onBinaryMessage(msg.as!(ubyte[]));
               break;

            case WebSocketMessage.OpCode.Text:
               if (propagate && onTextMessage !is null) propagate = onTextMessage(msg.as!string);
               break;

            case WebSocketMessage.OpCode.Close:
               if (propagate && onCloseMessage !is null) propagate = onCloseMessage(msg);
               break;
            default: break;
         }

         if (propagate && onMessage !is null) propagate = onMessage(msg);

         return msg;
      }

      assert(false);
   }

   enum Flags : ushort
   {
      FIN = 0x1 << 15,
      MASK = 0x1 << 7,
      PAYLOAD_MASK = 0x7F
   }

   ubyte[]   _toParse;
   ubyte[]   _parsedData;
   ubyte[]   _leftover;

   WebSocketMessage.OpCode _fragmentOpcode = WebSocketMessage.OpCode.Continue;
   Socket    _socket;

   bool      _isDirty = false;
   Role      _role = Role.Server;

   __gshared  string _killReason = string.init;
   __gshared  bool   _kill = false;
}

/// Used by Output.serveFile
enum OnFileServed
{
   KeepFile,   /// Keep the file on disk
   DeleteFile  /// Delete the file after sending it
}


/// Some useful functions to get information about the current serverino process
static struct ServerinoProcess
{
   import std.process : environment, thisProcessID;

   public static:

      /// Returns the PID of the serverino daemon
      int daemonPID() {
         import std.conv : to;
         if (ServerinoProcess.isDaemon) return thisProcessID();
         else return environment.get("SERVERINO_DAEMON_PID").to!int;
      }

      /// Returns true if the current process is the serverino daemon
      bool isDaemon() { return environment.get("SERVERINO_COMPONENT") == "D"; }

      /// Returns true if the current process is a serverino websocket
      bool isWebSocket() { return environment.get("SERVERINO_COMPONENT") == "WS"; }

      /// Returns true if the current process is a serverino worker
      bool isWorker() { return environment.get("SERVERINO_COMPONENT") == "WK"; }

      /// Returns true if the current process is a serverino dynamic component (websocket or worker)
      bool isDynamicComponent() { return isWorker() || isWebSocket(); }
}
