// Native component test: the real engine/control socket with no audio devices,
// Device runtime, Session or media peers. Exercise the extension's transport.
#include "engine/engine.h"
#include "transport/net.h"
#include "bridge/term.h"

#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <chrono>
#include <atomic>
#include <thread>
#include <set>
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
struct TestAdapter : ba::Adapter {
    const char *host() const override { return "test-extension"; }
    std::atomic<int> outputs{0}, inputs{0};
    uint32_t start_output() override { ++outputs; return 48000; }
    void stop_output() override { --outputs; }
    uint32_t start_capture(int, ba::CaptureSource) override { ++inputs; return 48000; }
    void stop_capture(int) override { --inputs; }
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
std::set<int> capture_events;
ba::json control_exchange(int fd, const ba::json &command) {
    send(fd, command);
    for (;;) {
        uint8_t header[4]; transfer(fd, header, 4, false);
        std::vector<uint8_t> body(ba::read32(header));
        transfer(fd, body.data(), body.size(), false);
        auto reply = ba::decode(body);
        if (reply.value("event","") == "capture_started" && reply.at("ssrc") == 42)
            capture_events.insert(reply.at("context").get<int>());
        if (reply.contains("id") && reply.at("id") == command.at("id")) return reply;
    }
}
void two_sessions(int fd, TestAdapter &adapter, int leaving) {
    auto call = [&](int context, ba::json command) {
        command["context"] = context;
        command["id"] = 7;  // controllers number their calls independently
        auto reply = control_exchange(fd, command);
        check(reply.at("context") == context, "wrong Session reply");
        if (reply.at("event") != "ok") throw std::runtime_error(reply.dump());
        return reply;
    };
    for (int id : {1, 2}) {
        call(id, {{"op","hello"}});
        check(!call(id, {{"op","status"}}).at("clock_ready").get<bool>(), "inherited clock");
        check(call(id, {{"op","status"}}).at("playback_correction_ns") == 0, "inherited alignment");
        call(id, {{"op","session_alignment"}, {"ns",id == 1 ? -20000000 : 35000000}});
        const auto now = ba::host_now_ns();
        call(id, {{"op","clock_map"}, {"internal_ns",now}, {"session_ns",now + id * 1000000000LL},
                  {"correction_ppm",0.0}, {"revision",1}});
        const std::string key(30, char('a' + id));
        call(id, {{"op","start_capture"}, {"source","mic"}, {"ssrc",42}, {"key",key}});
        call(id, {{"op","start_speaker"}, {"owner","same"}, {"ssrc",43}, {"rate",48000}, {"key",key},
                  {"packet_index",0}, {"position",0}, {"delay_ms",id == 1 ? 150 : 3000}});
    }
    // The controllers give the Device's correction to every Session.
    for (int id : {1, 2}) call(id, {{"op","output_correction"}, {"ns",5000000}});
    capture_events.clear();
    float samples[2 * 192] = {};
    auto feed = [&] {
        const auto now = ba::host_now_ns();
        ba_engine_capture(0, samples, 192, now);
        ba_engine_render(samples, 192, now);
    };
    auto verify = [&](int id, int frames) {
        check(call(id, {{"op","status"}}).at("playback_correction_ns") == (id == 1 ? -15000000 : 40000000),
              "wrong hardware or Session correction");
        auto clock = call(id, {{"op","clock"}});
        auto offset = clock.at("session_ns").get<int64_t>() - clock.at("internal_ns").get<int64_t>();
        check(offset == id * 1000000000LL, "wrong Session clock");
        auto stats = call(id, {{"op","stream_stats"}});
        for (int i = 0; i < 50 && stats.at("captures").at(0).at("frames") != frames; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(2));
            stats = call(id, {{"op","stream_stats"}});
        }
        check(stats.at("captures").at(0).at("frames") == frames, "unexpected mic frame count");
        check(stats.at("speakers").size() == 1 && stats.at("captures").size() == 1, "wrong stream count");
        check(stats.at("speakers").at(0).at("delay_ms") == (id == 1 ? 150 : 3000), "wrong delay");
        check(adapter.outputs == 1 && adapter.inputs == 1, "expected one shared input and output");
    };
    feed();
    verify(1, 192);
    verify(2, 192);
    check(capture_events == std::set<int>{1,2}, "missing Session capture events");
    call(leaving, {{"op","close_context"}});
    feed();
    verify(3 - leaving, 384);
    call(3 - leaving, {{"op","output_correction"}, {"ns",0}});
    call(3 - leaving, {{"op","close_context"}});
    check(adapter.outputs == 0 && adapter.inputs == 0, "last owner did not release hardware");
}
// A restarted stream replaces its speaker; the output closes only when no
// stream plays and nothing holds it.
void stream_lifecycle(int fd, TestAdapter &adapter) {
    auto call = [&](ba::json command) {
        command["context"] = 3, command["id"] = 7;
        return control_exchange(fd, command);
    };
    auto ok = [&](const ba::json &command) {
        auto reply = call(command);
        if (reply.at("event") != "ok") throw std::runtime_error(reply.dump());
        return reply;
    };
    auto refused = [&](const ba::json &command, const char *error) {
        auto reply = call(command);
        if (reply.at("event") != "error" || reply.at("error") != error) throw std::runtime_error(reply.dump());
    };
    auto start = [&](int delay) {
        ok({{"op","start_speaker"}, {"ssrc",43}, {"rate",48000}, {"key",std::string(30, 'c')},
            {"packet_index",0}, {"position",0}, {"delay_ms",delay}});
    };
    ok({{"op","hello"}});
    const auto now = ba::host_now_ns();
    ok({{"op","clock_map"}, {"internal_ns",now}, {"session_ns",now}, {"correction_ppm",0.0}, {"revision",1}});
    start(150);
    start(3000);
    auto speakers = ok({{"op","stream_stats"}}).at("speakers");
    check(speakers.size() == 1 && speakers.at(0).at("delay_ms") == 3000, "a restart did not replace its speaker");
    check(adapter.outputs == 1, "a restart opened another output");
    ok({{"op","volume"}, {"ssrc",43}, {"gain",0.5}});
    ok({{"op","hold_output"}, {"hold",true}});
    ok({{"op","stop_speaker"}, {"ssrc",43}});
    check(adapter.outputs == 1, "a held output closed");
    ok({{"op","hold_output"}, {"hold",false}});
    check(adapter.outputs == 0, "an unused output stayed open");
    ok({{"op","hold_output"}, {"hold",false}, {"keep",true}});
    check(adapter.outputs == 1, "a kept output did not open");
    refused({{"op","stop_speaker"}, {"ssrc",43}}, "no such speaker");
    refused({{"op","volume"}, {"ssrc",43}, {"gain",0.5}}, "no such speaker");
    refused({{"op","delay"}, {"ssrc",43}, {"delay_ms",150}}, "no such speaker");
    refused({{"op","upstreams"}, {"ssrc",43}, {"conns",ba::json::array()}}, "no such receiver stream");
    refused({{"op","forward_route"}, {"ssrc",43}, {"conns",ba::json::array()}}, "no such receiver stream");
    refused({{"op","receiver_index"}, {"ssrc",43}}, "no such receiver stream");
    refused({{"op","interrupt_audio"}, {"ssrc",43}, {"duration_ms",100}}, "no such received stream");
    ok({{"op","close_context"}});
    check(adapter.outputs == 0, "closing the Session left its output open");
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
        TestAdapter adapter;
        const std::string token(64, 'a');
        const uint16_t port = ba::serve_loopback(adapter, nullptr, token);
        rejected(port, {{"id", 1}, {"op", "hello"}, {"token", "wrong"}});
        rejected(port, {{"id", 2}, {"op", "recovery_config"}, {"fraction", 0.9}, {"token", token}});
        int fd = connect(port);
        auto hello = control_exchange(fd, {{"id", 3}, {"op", "hello"}, {"token", token}});
        check(hello.at("event") == "ok" && hello.at("engine_host") == "test-extension", "authenticated hello failed");
        int id = 4;
        auto fresh = control_exchange(fd, {{"id", id++}, {"op", "receiver_fresh"}, {"ssrc", 42}});
        check(fresh.at("event") == "ok" && fresh.at("fresh") == false, "absent receiver reported fresh");
        check(control_exchange(fd, {{"id", id++}, {"op", "stream_stats"}}).at("engine_host") == "test-extension",
              "public stream measurements omitted host identity");
        for (double fraction : {0.0, 0.2, 1.0}) {
            auto reply = control_exchange(fd, {{"id", id++}, {"op", "recovery_config"}, {"fraction", fraction}});
            check(reply.at("event") == "ok" && reply.at("fraction") == fraction, "valid fraction rejected");
        }
        for (double fraction : {-0.1, 1.1}) {
            auto reply = control_exchange(fd, {{"id", id++}, {"op", "recovery_config"}, {"fraction", fraction}});
            check(reply.at("event") == "error", "invalid fraction accepted");
        }
        two_sessions(fd, adapter, 1);
        two_sessions(fd, adapter, 2);
        stream_lifecycle(fd, adapter);
        close(fd);
        // A new connection can authenticate after the old owner disconnects.
        fd = connect(port);
        check(control_exchange(fd, {{"id", id++}, {"op", "hello"}, {"token", token}}).at("event") == "ok", "reattach failed");
        auto status = control_exchange(fd, {{"id", id++}, {"op", "status"}});
        check(status.at("captures").empty() && status.at("speakers").empty(), "new owner inherited media");
        close(fd);
        std::cout << "PASS: authenticated control, reconnect, host identity, fraction limits, two isolated Sessions and stream restarts\n" << std::flush;
        // The embedded engine has process lifetime, as in its iOS host.
        std::_Exit(0);
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n' << std::flush;
        std::_Exit(1);
    }
}
