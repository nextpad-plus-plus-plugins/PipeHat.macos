// macOS port of MllpTransport.cpp: Winsock -> BSD sockets. Same shape as the
// Windows build — synchronous framed send with timeout, poll-style listener
// whose accept loop observes the stop flag every 500 ms.
#include "MllpTransport.h"
#include "MllpProtocol.h"

#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>
#include <cerrno>
#include <cstring>
#include <string>

namespace {

std::string sockErr(const char* what) {
    return std::string(what) + " failed (" + strerror(errno) + ")";
}

// Wait until sock is readable (wantWrite=false) or writable (wantWrite=true),
// up to timeoutMs. Returns 1 ready, 0 timeout, -1 error.
int waitReady(int sock, bool wantWrite, int timeoutMs) {
    fd_set fds; FD_ZERO(&fds); FD_SET(sock, &fds);
    fd_set efds; FD_ZERO(&efds); FD_SET(sock, &efds);
    timeval tv;
    tv.tv_sec = timeoutMs / 1000;
    tv.tv_usec = (timeoutMs % 1000) * 1000;
    int n = select(sock + 1, wantWrite ? nullptr : &fds, wantWrite ? &fds : nullptr, &efds, &tv);
    if (n < 0) return -1;
    if (n == 0) return 0;
    if (FD_ISSET(sock, &efds)) return -1;
    return 1;
}

void setNonBlocking(int sock, bool nb) {
    int fl = fcntl(sock, F_GETFL, 0);
    if (fl < 0) return;
    fcntl(sock, F_SETFL, nb ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
}

} // namespace

namespace mllpnet {

SendResult sendSync(const std::string& host, unsigned short port,
                    const std::string& messageBytes, int timeoutMs) {
    SendResult r;

    addrinfo hints{}; hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM;
    addrinfo* res = nullptr;
    std::string portStr = std::to_string(port);
    if (getaddrinfo(host.c_str(), portStr.c_str(), &hints, &res) != 0 || !res) {
        r.error = "Could not resolve host '" + host + "'";
        return r;
    }

    int s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (s < 0) { freeaddrinfo(res); r.error = sockErr("socket"); return r; }

    // A worker thread must never die on a peer reset mid-send.
    int on = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));

    // Non-blocking connect with timeout.
    setNonBlocking(s, true);
    int c = connect(s, res->ai_addr, (socklen_t)res->ai_addrlen);
    freeaddrinfo(res);
    if (c < 0 && errno == EINPROGRESS) {
        int w = waitReady(s, /*write*/true, timeoutMs);
        if (w != 1) { close(s); r.error = (w == 0) ? "Connection timed out" : "Connection refused"; return r; }
        int soErr = 0; socklen_t len = sizeof(soErr);
        getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &len);
        if (soErr != 0) { close(s); r.error = "Connection refused"; return r; }
    } else if (c < 0) {
        close(s); r.error = sockErr("connect"); return r;
    }
    r.connected = true;
    setNonBlocking(s, false);   // back to blocking for send

    // Send the framed message in full.
    std::string framed = mllp::frame(messageBytes);
    size_t sent = 0;
    while (sent < framed.size()) {
        ssize_t n = send(s, framed.data() + sent, framed.size() - sent, 0);
        if (n <= 0) { close(s); r.error = sockErr("send"); return r; }
        sent += (size_t)n;
    }

    // Read the framed ACK, honoring the timeout across (possibly split) reads.
    mllp::StreamParser parser;
    std::vector<std::string> msgs;
    char buf[4096];
    for (;;) {
        int w = waitReady(s, /*read*/false, timeoutMs);
        if (w != 1) { r.error = r.error.empty() ? "Timed out waiting for ACK" : r.error; break; }
        ssize_t n = recv(s, buf, sizeof(buf), 0);
        if (n <= 0) { if (!r.gotAck) r.error = "Connection closed before ACK"; break; }
        parser.feed(buf, (size_t)n, msgs);
        if (!msgs.empty()) { r.gotAck = true; r.ack = msgs.front(); r.error.clear(); break; }
    }

    close(s);
    return r;
}

// ── listener ──

Listener::~Listener() { stop(); }

bool Listener::start(const std::string& bindAddr, unsigned short port,
                     Handler handler, std::string& err) {
    if (m_running.load()) { err = "Listener already running"; return false; }

    int ls = socket(AF_INET, SOCK_STREAM, 0);
    if (ls < 0) { err = sockErr("socket"); return false; }

    int reuse = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, bindAddr.c_str(), &addr.sin_addr) != 1) {
        err = "Invalid bind address '" + bindAddr + "'";
        close(ls); return false;
    }
    if (bind(ls, (sockaddr*)&addr, sizeof(addr)) < 0) {
        err = "Could not bind " + bindAddr + ":" + std::to_string(port) + " (" + strerror(errno) + ")";
        close(ls); return false;
    }
    if (listen(ls, SOMAXCONN) < 0) {
        err = sockErr("listen");
        close(ls); return false;
    }

    // Resolve the actual port (for the port-0 "OS chooses" case).
    sockaddr_in bound{}; socklen_t blen = sizeof(bound);
    if (getsockname(ls, (sockaddr*)&bound, &blen) == 0) m_port = ntohs(bound.sin_port);
    else m_port = port;

    m_listenSock = (uintptr_t)ls;
    m_bindAddr = bindAddr;
    m_handler = std::move(handler);
    m_stop.store(false);
    m_running.store(true);
    m_thread = std::thread(&Listener::run, this);
    return true;
}

void Listener::stop() {
    if (!m_running.load() && !m_thread.joinable()) return;
    m_stop.store(true);
    if (m_listenSock != ~uintptr_t(0)) {
        close((int)m_listenSock);   // unblock select/accept
        m_listenSock = ~uintptr_t(0);
    }
    if (m_thread.joinable()) m_thread.join();
    m_running.store(false);
}

void Listener::run() {
    int ls = (int)m_listenSock;
    while (!m_stop.load()) {
        // Poll the listen socket so the loop can observe the stop flag.
        int w = waitReady(ls, /*read*/false, 500);
        if (m_stop.load()) break;
        if (w != 1) continue;                 // timeout or (on stop) closed socket
        int conn = accept(ls, nullptr, nullptr);
        if (conn < 0) { if (m_stop.load()) break; continue; }
        int on = 1;
        setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
        serviceConn((uintptr_t)conn);
    }
    m_running.store(false);
}

// Service one connection: a sender typically holds the connection open and sends
// many messages, so loop until it closes. Each complete message gets an ACK.
void Listener::serviceConn(uintptr_t sockv) {
    int conn = (int)sockv;
    mllp::StreamParser parser;
    std::vector<std::string> msgs;
    char buf[8192];
    while (!m_stop.load()) {
        int w = waitReady(conn, /*read*/false, 500);
        if (w == 0) continue;                 // idle; re-check stop flag
        if (w < 0) break;
        ssize_t n = recv(conn, buf, sizeof(buf), 0);
        if (n <= 0) break;                    // closed or error
        msgs.clear();
        parser.feed(buf, (size_t)n, msgs);
        for (auto& m : msgs) {
            std::string ack = m_handler ? m_handler(m) : std::string();
            if (!ack.empty()) {
                std::string framed = mllp::frame(ack);
                size_t sent = 0;
                while (sent < framed.size()) {
                    ssize_t s = send(conn, framed.data() + sent, framed.size() - sent, 0);
                    if (s <= 0) break;
                    sent += (size_t)s;
                }
            }
        }
    }
    close(conn);
}

} // namespace mllpnet
