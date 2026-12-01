// Session timing: the clock mapping Erlang supplies, a stream's line on the
// Session timeline, the servo that keeps a device position on it, a bounded
// error summary and two-way clock measurement between engines.
#pragma once
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <initializer_list>
#include <mutex>
#include <vector>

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

// One moment on both of an engine's clocks: its host clock and the Session
// time Erlang maps it to (nanoseconds).
struct Stamp {
    int64_t host = 0, session = 0;
};

// Two-way timing samples with one stream's sender (PLAN "Playback clock",
// measurement step) and their summary. Only a round trip is measurable: the
// offset assumes both directions take equally long, so lopsided paths stay
// in it. Queueing only adds delay, so the lowest round trips are the most
// even. Samples arrive on the packet thread; status reads the summary.
class ProbeStats {
   public:
    // t1 listener sends, t2 sender receives, t3 sender replies, t4 listener receives.
    void add(Stamp t1, Stamp t2, Stamp t3, Stamp t4) {
        const int64_t rtt = (t4.host - t1.host) - (t3.host - t2.host);
        if (rtt < 0 || rtt > 2000000000 || t3.host < t2.host) return;
        const Sample s{t4.host, rtt, ((t2.host - t1.host) + (t3.host - t4.host)) / 2,
                       ((t2.session - t1.session) + (t3.session - t4.session)) / 2};
        std::lock_guard<std::mutex> lock(mutex_);
        samples_[total_ % Size] = s;
        ++total_;
    }

    // Over the last Size samples (about a minute): round trips; the sender's
    // Session clock minus this one's, from the lowest round trips; how far the
    // host clocks drift apart; and the spread of offsets around that drift,
    // from the better half of samples and from all of them.
    json summary() const {
        std::vector<Sample> all;
        uint64_t total = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            total = total_;
            all.assign(samples_.begin(), samples_.begin() + long(std::min<uint64_t>(total_, Size)));
        }
        json out = {{"samples", total}};
        if (all.size() < 4) return out;
        std::sort(all.begin(), all.end(), [](const Sample &a, const Sample &b) { return a.rtt < b.rtt; });
        const size_t n = all.size();
        const std::vector<Sample> best(all.begin(), all.begin() + long(std::max<size_t>(3, n / 2)));
        // Least-squares line through the better half's host offsets over time.
        double mt = 0, mo = 0;
        for (const auto &s : best) mt += double(s.at - best[0].at), mo += double(s.host - best[0].host);
        mt /= double(best.size()), mo /= double(best.size());
        double cov = 0, var = 0;
        for (const auto &s : best) {
            const double t = double(s.at - best[0].at) - mt;
            cov += t * (double(s.host - best[0].host) - mo), var += t * t;
        }
        const double slope = var > 0 ? cov / var : 0;
        const auto spread = [&](const std::vector<Sample> &set) {
            double sum = 0;
            for (const auto &s : set) {
                const double r = double(s.host - best[0].host) - (mo + slope * (double(s.at - best[0].at) - mt));
                sum += r * r;
            }
            return std::sqrt(sum / double(set.size()));
        };
        std::vector<int64_t> session;
        for (size_t i = 0; i < std::max<size_t>(1, n / 4); ++i) session.push_back(all[i].session);
        std::nth_element(session.begin(), session.begin() + long(session.size() / 2), session.end());
        int64_t first = all[0].at, last = all[0].at;
        for (const auto &s : all) first = std::min(first, s.at), last = std::max(last, s.at);
        const auto us = [](double ns) { return int64_t(std::llround(ns / 1000.0)); };
        out["window"] = n, out["span_ms"] = (last - first) / 1000000;
        out["rtt_min_us"] = us(double(all[0].rtt)), out["rtt_p50_us"] = us(double(all[n / 2].rtt));
        out["rtt_p90_us"] = us(double(all[n * 9 / 10].rtt));
        out["offset_session_us"] = us(double(session[session.size() / 2]));
        out["spread_us"] = us(spread(best)), out["spread_all_us"] = us(spread(all));
        out["drift_ppb"] = int64_t(std::llround(slope * 1e9));
        return out;
    }

    // The sender's Session clock minus this one's now: the median of the
    // lowest-round-trip quarter of the last Recent samples (about 8 s).
    // False until at least four samples have arrived.
    bool recent_offset(int64_t &offset_ns) const {
        std::vector<Sample> recent;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            for (uint64_t i = total_ > Recent ? total_ - Recent : 0; i < total_; ++i) recent.push_back(samples_[i % Size]);
        }
        if (recent.size() < 4) return false;
        std::sort(recent.begin(), recent.end(), [](const Sample &a, const Sample &b) { return a.rtt < b.rtt; });
        std::vector<int64_t> best;
        for (size_t i = 0; i < std::max<size_t>(1, recent.size() / 4); ++i) best.push_back(recent[i].session);
        std::nth_element(best.begin(), best.begin() + long(best.size() / 2), best.end());
        offset_ns = best[best.size() / 2];
        return true;
    }

   private:
    struct Sample {
        int64_t at = 0, rtt = 0, host = 0, session = 0;  // at: t4 on the host clock
    };
    static constexpr uint64_t Recent = 32;
    static constexpr uint64_t Size = 256;  // about a minute at four a second
    mutable std::mutex mutex_;
    std::array<Sample, Size> samples_{};
    uint64_t total_ = 0;
};
}  // namespace ba
