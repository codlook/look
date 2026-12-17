#pragma once

#include <string>
#include <map>
#include <vector>
#include <functional>
#include <memory>
#include "look/event_loop.h"
#include "look/websocket.h"
#include "look/sse.h"

namespace look {

// Is --mode http running with fiber dispatch (the Linux default; LOOK_FIBER_DISPATCH=0 turns it off).
bool http_fiber_dispatch_enabled();

// ── Parsed HTTP request (minimal — only what dispatch needs) ──────────────────

struct HttpRequest {
    std::string method;          // GET POST PUT DELETE PATCH
    std::string path;            // /api/users
    std::string query_string;    // id=1&sort=asc
    std::string version;         // HTTP/1.1
    std::map<std::string, std::string> headers;
    std::string body;
    std::string remote_addr;         // actual TCP peer IP (set by HttpServer)
    bool upgrade_websocket = false;  // Upgrade: websocket header present
    std::string ws_key;              // Sec-WebSocket-Key value
    bool upgrade_sse = false;        // Accept: text/event-stream
};

// ── HTTP response builder ─────────────────────────────────────────────────────

struct HttpResponse {
    int status_code       = 200;
    std::string status_text = "OK";
    std::map<std::string, std::string> headers;
    std::vector<std::string> set_cookies;  // each cookie is a separate Set-Cookie line
    std::string body;
    bool keep_alive = false;

    std::string build() const;
};

// ── Per-connection state ──────────────────────────────────────────────────────

enum class ConnState { READING_HEADERS, READING_BODY, DISPATCHING, DONE };

struct HttpConn {
    int fd = -1;
    ConnState state = ConnState::READING_HEADERS;
    std::string buf;
    HttpRequest req;
    bool keep_alive = false;
};

// ── Request handler signature ─────────────────────────────────────────────────

using HttpHandler = std::function<void(const HttpRequest&, HttpResponse&)>;
// A WS / SSE request. The handler runs the application's guards first and calls open() only when they let the
// request through: open() does the handshake and returns the connection. If open() is never called, `refused`
// is sent as an ordinary reply and the connection is closed.
using WsHandler   = std::function<void(const HttpRequest&, HttpResponse& refused,
                                       const std::function<std::shared_ptr<WsConnection>()>& open)>;
using SseHandler  = std::function<void(const HttpRequest&, HttpResponse& refused,
                                       const std::function<std::shared_ptr<SseConnection>()>& open)>;
// Is there a route for a "WS" / "SSE" connection on this path? Without one the request is not upgraded:
// it is an ordinary request (normal reply, rate limit).
using ConnRouteCheck = std::function<bool(const char* method, const std::string& path)>;

// ── HTTP server ───────────────────────────────────────────────────────────────
//
// Owns an EventLoop. Call listen() then run().
// Each accepted connection is parsed as HTTP/1.1.
// Completed requests are dispatched to the handler on a worker thread,
// response is written back on the event loop thread.

class HttpServer {
public:
    explicit HttpServer(int port, int workers, HttpHandler handler,
                        WsHandler  ws_handler  = nullptr,
                        SseHandler sse_handler = nullptr,
                        ConnRouteCheck has_conn_route = nullptr);
    ~HttpServer();

    // Start listening and enter event loop — blocks.
    void run();

    // Stop the server.
    void stop();

    // Graceful shutdown (look/shutdown.h): accepting new connections stops, idle connections
    // are closed, requests in progress finish and are answered with "Connection: close"; run() returns
    // when the workers are done. Can be called from any thread.
    void begin_shutdown();

private:
    static void ws_close_hook(int fd);   // closing the fd after ws::close (g_ws_server_close_hook)
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace look
