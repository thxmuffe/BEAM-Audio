// Erlang control connection, port framing and in-process loopback.
#include "../engine/device.h"
#include "../engine/common.h"
#include "../speaker/null_output.h"
#include "../transport/net.h"
#include "term.h"
#include <algorithm>
#include <chrono>
#include <cstring>
#include <functional>
#include <mutex>
#include <thread>
#include <srtp2/srtp.h>

#if defined(_WIN32)
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <fcntl.h>
#include <io.h>
#include <windows.h>
#include "../adapters/Windows/process_lifetime.h"
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <unistd.h>
#endif

namespace ba {
namespace {
// Raw descriptor I/O: POSIX read(2)/write(2), the CRT's _read/_write on Windows.
#if defined(_WIN32)
long fd_read(int fd, void *p, size_t n) { return _read(fd, p, unsigned(std::min<size_t>(n, 1u << 30))); }
long fd_write(int fd, const void *p, size_t n) { return _write(fd, p, unsigned(std::min<size_t>(n, 1u << 30))); }
#else
long fd_read(int fd, void *p, size_t n) { return long(read(fd, p, n)); }
long fd_write(int fd, const void *p, size_t n) { return long(write(fd, p, n)); }
#endif

// OTP {packet,4} with raw read(2)/write(2) on the control connection: stdin/
// stdout of a port program, or an in-process loopback socket on iOS. C stdio
// must never touch it; diagnostics go to stderr only.
std::mutex out_mutex;
int out_fd = -1;  // guarded by out_mutex
void write_exact(int fd, const char *p, size_t n) {
    while (n) {
        const long w = fd_write(fd, p, n);
        if (w <= 0) return;  // Erlang is gone; the read side ends this connection.
        p += w, n -= size_t(w);
    }
}
bool read_exact(int fd, uint8_t *p, size_t n) {
    while (n) {
        const long r = fd_read(fd, p, n);
        if (r <= 0) return false;
        p += r, n -= size_t(r);
    }
    return true;
}
}  // namespace

void emit(const json &event) {
    const std::string body = encode(event);
    const uint32_t n = uint32_t(body.size());
    const char header[4] = {char(n >> 24), char(n >> 16), char(n >> 8), char(n)};
    std::lock_guard<std::mutex> lock(out_mutex);
    if (out_fd < 0) return;
    write_exact(out_fd, header, 4);
    write_exact(out_fd, body.data(), n);
}

namespace {
Shell &start_engine(Shell &shell, const char *crash_file, bool null_output = false) {
    install_crash_handlers(crash_file);
    if (srtp_init() != srtp_err_status_ok) throw std::runtime_error("srtp_init failed");
    term_init();
    static NullOutputShell silent(shell);
    return null_output ? silent : shell;
}

// One owner's control connection, until it closes; then everything is released.
void serve(Shell &shell, int in, int out, const std::function<void()> &disconnected = {}, const std::string &token = {}) {
    audio_priority();
    std::vector<uint8_t> body;
    if (!token.empty()) {
        // Authenticate before attaching reporters or accepting engine commands.
        // The capability is exchanged only through the private App Group.
        uint8_t header[4];
        if (!read_exact(in, header, 4) || !read32(header) || read32(header) > 1024 * 1024) return;
        body.resize(read32(header));
        if (!read_exact(in, body.data(), body.size())) return;
        try {
            const json c = decode(body);
            if (c.value("op", "") != "hello" || c.value("token", "") != token || !c.contains("id")) return;
        } catch (...) { return; }
#if !defined(_WIN32)
        timeval timeout{};
        setsockopt(in, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
#endif
    }
    {
        std::lock_guard<std::mutex> lock(out_mutex);
        out_fd = out;
    }
    Device device(shell);
    // Publish bounded transport and playback counters to the Device without a
    // polling command. Snapshot on the packet thread; serialize outside it.
    std::atomic<bool> reporting{true};
    std::thread reporter([&] {
        while (reporting.load()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1000));
            if (!reporting.load()) break;
            report_sessions();
        }
    });
    bool first = !body.empty();
    for (;;) {
        if (!first) {
            uint8_t header[4];
            if (!read_exact(in, header, 4) || !read32(header) || read32(header) > 1024 * 1024) break;
            body.resize(read32(header));
            if (!read_exact(in, body.data(), body.size())) break;
        }
        first = false;
        const json c = decode(body);  // malformed control is a bug: crash
        json shown = c;
        if (shown.contains("key")) shown["key"] = "(redacted)";
        if (shown.contains("token")) shown["token"] = "(redacted)";
        remember_command(shown.dump(-1, ' ', false, json::error_handler_t::replace));
        const uint64_t context = c.value("context", uint64_t(0));
        json reply;
        try {
            reply = device.command(context, c);
            reply["event"] = "ok";
        } catch (const std::runtime_error &e) {  // command or OS refusal: reply; other faults crash
            reply = {{"event", "error"}, {"error", e.what()}};
        }
        reply["id"] = c.at("id");
        reply["op"] = c.at("op");
        emit_context(context, std::move(reply));
    }
    if (disconnected) disconnected();
    reporting.store(false);
    reporter.join();
    {
        std::lock_guard<std::mutex> lock(out_mutex);
        out_fd = -1;
    }
}
}  // namespace

int run(Shell &shell, int argc, const char **argv) {
    const char *crash_file = nullptr;
    bool null_output = false;
    for (int i = 1; i + 1 < argc; ++i) {
        if (!strcmp(argv[i], "--output")) {
            const std::string output = argv[i + 1];
            if (output != "null" && output != "device") throw std::runtime_error("unsupported output adapter " + output);
            null_output = output == "null";
        }
    }
    for (int i = 1; i + 1 < argc; ++i)
        if (!strcmp(argv[i], "--crash-file")) crash_file = argv[i + 1];
#if defined(_WIN32)
    DWORD parent_pid = 0;
    for (int i = 1; i + 1 < argc; ++i)
        if (!strcmp(argv[i], "--parent-pid")) parent_pid = std::stoul(argv[i + 1]);
    // Outlive the shell and Engine destructors, and exception unwinding.
    static ProcessLifetime lifetime(parent_pid);
    // The port's pipes carry binary frames; text mode would rewrite bytes 0x0A/0x1A.
    _setmode(0, _O_BINARY), _setmode(1, _O_BINARY);
#endif
    Shell &instance = start_engine(shell, crash_file, null_output);
#if defined(_WIN32)
    serve(instance, 0, 1, [&] { lifetime.disconnect(); });
#else
    serve(instance, 0, 1);  // until Erlang closes the port
#endif
    return 0;
}

#if !defined(_WIN32)
uint16_t serve_loopback(Shell &shell, const char *crash_file, const std::string &token) {
    const int listener = ::socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in a{};
    a.sin_family = AF_INET, a.sin_addr.s_addr = htonl(INADDR_LOOPBACK), a.sin_port = 0;
    socklen_t size = sizeof(a);
    if (listener < 0 || bind(listener, reinterpret_cast<sockaddr *>(&a), sizeof(a)) || listen(listener, 1) ||
        getsockname(listener, reinterpret_cast<sockaddr *>(&a), &size))
        throw std::runtime_error("engine control listener failed");
    Shell &instance = start_engine(shell, crash_file);
    std::thread([&instance, listener, token] {
        for (;;) {
            const int fd = accept(listener, nullptr, nullptr);
            if (fd < 0) continue;
            int on = 1;
#if defined(SO_NOSIGPIPE)  // Apple; Linux has no such option and uses no loopback engine
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
            // Bound an unauthenticated client's wait; ordinary controller reads
            // have no timeout, so a suspended app does not stop native media.
            timeval timeout{5, 0};
            if (!token.empty()) setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            serve(instance, fd, fd, {}, token);
            close(fd);
        }
    }).detach();
    return ntohs(a.sin_port);
}
#endif
}  // namespace ba
