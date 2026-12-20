// Native component test: the real engine/control socket with no audio devices,
// Device runtime, Session or media peers. Exercise the extension's transport.
#include "engine.h"
#include "net.h"
#include "term.h"

#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <iostream>
#include <stdexcept>

namespace ba {
uint64_t host_now_ns() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}
}
namespace {
struct TestShell : ba::Shell {
    const char *host() const override { return "test-extension"; }
    uint32_t start_output() override { throw std::runtime_error("no hardware in this test"); }
    void stop_output() override {}
    uint32_t start_capture(int, const std::string &) override { throw std::runtime_error("no capture in this test"); }
    void stop_capture(int) override {}
};
void check(bool value, const char *message) { if (!value) throw std::runtime_error(message); }
void transfer(int fd, void *data, size_t size, bool sending) {
    auto *p = static_cast<uint8_t *>(data);
    while (size) {
        ssize_t n = sending ? write(fd, p, size) : read(fd, p, size);
        check(n > 0, "control transfer failed");
        p += n, size -= size_t(n);
    }
}
void send(int fd, const ba::json &command) {
    auto encoded = ba::encode(command);
    uint32_t header = htonl(uint32_t(encoded.size()));
    transfer(fd, &header, sizeof(header), true);
    transfer(fd, encoded.data(), encoded.size(), true);
}
ba::json exchange(int fd, const ba::json &command) {
    send(fd, command);
    for (;;) {
        uint8_t header[4]; transfer(fd, header, 4, false);
        std::vector<uint8_t> body(ba::read32(header));
        transfer(fd, body.data(), body.size(), false);
        auto reply = ba::decode(body);
        if (reply.contains("id") && reply.at("id") == command.at("id")) return reply;
    }
}
int connect(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    check(fd >= 0, "socket failed");
    sockaddr_in a{}; a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK); a.sin_port = htons(port);
    check(::connect(fd, reinterpret_cast<sockaddr *>(&a), sizeof(a)) == 0, "connect failed");
    timeval timeout{3, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    return fd;
}
void rejected(uint16_t port, const ba::json &command) {
    int fd = connect(port);
    send(fd, command);
    uint8_t byte;
    check(read(fd, &byte, 1) == 0, "unauthenticated control was not closed");
    close(fd);
}
}
int main() {
    try {
        std::signal(SIGPIPE, SIG_IGN);
        TestShell shell;
        const std::string token(64, 'a');
        const uint16_t port = ba::serve_loopback(shell, nullptr, token);
        rejected(port, {{"id", 1}, {"op", "hello"}, {"token", "wrong"}});
        rejected(port, {{"id", 2}, {"op", "recovery_config"}, {"fraction", 0.9}, {"token", token}});
        int fd = connect(port);
        auto hello = exchange(fd, {{"id", 3}, {"op", "hello"}, {"token", token}});
        check(hello.at("event") == "ok" && hello.at("engine_host") == "test-extension", "authenticated hello failed");
        int id = 4;
        auto fresh = exchange(fd, {{"id", id++}, {"op", "receiver_fresh"}, {"ssrc", 42}});
        check(fresh.at("event") == "ok" && fresh.at("fresh") == false, "absent receiver reported fresh");
        check(exchange(fd, {{"id", id++}, {"op", "stream_stats"}}).at("engine_host") == "test-extension",
              "public stream measurements omitted host identity");
        for (double fraction : {0.0, 0.2, 1.0}) {
            auto reply = exchange(fd, {{"id", id++}, {"op", "recovery_config"}, {"fraction", fraction}});
            check(reply.at("event") == "ok" && reply.at("fraction") == fraction, "valid fraction rejected");
        }
        for (double fraction : {-0.1, 1.1}) {
            auto reply = exchange(fd, {{"id", id++}, {"op", "recovery_config"}, {"fraction", fraction}});
            check(reply.at("event") == "error", "invalid fraction accepted");
        }
        close(fd);
        // A new connection can authenticate after the old owner disconnects.
        fd = connect(port);
        check(exchange(fd, {{"id", id++}, {"op", "hello"}, {"token", token}}).at("event") == "ok", "reattach failed");
        auto status = exchange(fd, {{"id", id++}, {"op", "status"}});
        check(status.at("captures").empty() && status.at("speakers").empty(), "new owner inherited media");
        close(fd);
        std::cout << "PASS: authenticated control, reconnect, host identity and secondary fraction limits\n" << std::flush;
        // The embedded engine has process lifetime, as in its iOS host.
        std::_Exit(0);
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n' << std::flush;
        std::_Exit(1);
    }
}
