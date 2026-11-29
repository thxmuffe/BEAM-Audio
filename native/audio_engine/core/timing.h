// Session timing: the clock mapping Erlang supplies, a stream's line on the
// Session timeline, the servo that keeps a device position on it, and a
// bounded error summary.
#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <initializer_list>

#include "common.h"

namespace ba {
constexpr double JumpSeconds = 0.02;  // beyond this, re-position instead of slewing
// Every change in what plays goes through the mixer as a fade, never a cut
// (owner 2026-11-29): a re-position crossfades from the old position to the
// new one, a stream fades in when it starts and out when it stops, and gain
// changes (play/pause, mixing more streams) ramp. Over this long.
constexpr double FadeSeconds = 0.02;
// Input that does not continue where the previous callback ended is a hole or
// an overlap (a device reconfiguring), not drift: re-position at once.
constexpr int64_t GapNs = 5000000;

// session_ns = session0 + (host - host0) * rate; read from real-time threads.
class Clock {
    std::atomic<uint32_t> seq_{0};
    std::atomic<int64_t> host0_{0}, session0_{0};
    std::atomic<double> rate_{1.0};
    std::atomic<bool> ready_{false};

   public:
    bool map(uint64_t host, int64_t &session) const {
        for (;;) {
            const uint32_t s = seq_.load(std::memory_order_acquire);
            if (s & 1) continue;
            const bool ready = ready_.load(std::memory_order_relaxed);
            const int64_t h0 = host0_.load(std::memory_order_relaxed), s0 = session0_.load(std::memory_order_relaxed);
            const double rate = rate_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_.load(std::memory_order_relaxed) != s) continue;
            if (!ready) return false;
            session = s0 + int64_t(std::llround(double(int64_t(host) - h0) * rate));
            return true;
        }
    }
    // The first mapping sets the offset; later ones keep Session time continuous
    // at "now" and change only the rate (Erlang's correction converges slowly).
    void update(int64_t internal, int64_t session, double ppm) {
        int64_t h0 = internal, s0 = session;
        if (ready_.load()) {
            h0 = int64_t(host_now_ns());
            map(uint64_t(h0), s0);
        }
        seq_.fetch_add(1, std::memory_order_acq_rel);
        host0_.store(h0, std::memory_order_relaxed);
        session0_.store(s0, std::memory_order_relaxed);
        rate_.store(1.0 + ppm * 1e-6, std::memory_order_relaxed);
        ready_.store(true, std::memory_order_relaxed);
        seq_.fetch_add(1, std::memory_order_release);
    }
    bool ready() const { return ready_.load(); }
};

// A straight line from stream position to Session time: frame `pos` plays (or
// was captured) at Session time `session`, and each further frame takes `ns`.
struct Line {
    int64_t pos = 0, session = 0;
    double ns = 0;
    double at(int64_t p) const { return double(session) + double(p - pos) * ns; }
    double position(int64_t s) const { return double(pos) + double(s - session) / ns; }
};

// A received stream's line, from its sender's reports. Written by the packet
// thread, read by the render callback.
class StreamMap {
    std::atomic<uint32_t> seq_{0};
    std::atomic<int64_t> pos_{0}, session_{0};
    std::atomic<double> ns_{0};

   public:
    bool read(Line &out) const {
        for (;;) {
            const uint32_t s = seq_.load(std::memory_order_acquire);
            if (s & 1) continue;
            out.pos = pos_.load(std::memory_order_relaxed), out.session = session_.load(std::memory_order_relaxed);
            out.ns = ns_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_.load(std::memory_order_relaxed) == s) return out.ns > 0;
        }
    }
    void write(const Line &line) {
        seq_.fetch_add(1, std::memory_order_acq_rel);
        pos_.store(line.pos, std::memory_order_relaxed), session_.store(line.session, std::memory_order_relaxed);
        ns_.store(line.ns, std::memory_order_relaxed);
        seq_.fetch_add(1, std::memory_order_release);
    }
};

// Sample rates a stream may have: the capture device's own rate, never
// converted. The standard rates a FLAC frame header names.
inline bool stream_rate(uint32_t rate) {
    for (uint32_t r : {8000u, 16000u, 22050u, 24000u, 32000u, 44100u, 48000u, 88200u, 96000u, 176400u, 192000u})
        if (rate == r) return true;
    return false;
}

// Keeps a device position on the Session timeline by nudging a rate.
struct Servo {
    static constexpr double Kp = 1e-5, Ki = 2e-8, Max = 1e-3;
    double filtered = 0, integral = 0;
    bool primed = false;
    void reset() { filtered = integral = 0, primed = false; }
    // error: device position minus desired position, in stream samples.
    double correction(double error) {
        filtered = primed ? filtered + 0.05 * (error - filtered) : error;
        primed = true;
        integral = std::clamp(integral + filtered, -Max / Ki, Max / Ki);
        return std::clamp(Kp * filtered + Ki * integral, -Max, Max);
    }
};

// Timing error summary: written by one real-time thread, taken by status.
struct ErrorWindow {
    std::atomic<int64_t> max_ns{0}, sum_ns{0};
    std::atomic<uint64_t> count{0};
    void add(int64_t ns) {
        const int64_t a = ns < 0 ? -ns : ns;
        if (a > max_ns.load(std::memory_order_relaxed)) max_ns.store(a, std::memory_order_relaxed);
        sum_ns.fetch_add(a, std::memory_order_relaxed);
        count.fetch_add(1, std::memory_order_relaxed);
    }
    json take() {
        const uint64_t n = count.exchange(0);
        const int64_t sum = sum_ns.exchange(0), max = max_ns.exchange(0);
        return {{"samples", n}, {"max_us", double(max) / 1000.0}, {"mean_us", n ? double(sum) / double(n) / 1000.0 : 0.0}};
    }
};
}  // namespace ba
