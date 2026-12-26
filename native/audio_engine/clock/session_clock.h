#pragma once
#include <atomic>
#include <cmath>
#include <cstdint>
#include "../adapters/adapter.h"

namespace ba {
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
    // `step` re-anchors at once (the first-mapping case): used when the map has
    // drifted far from UTC (a host clock that stopped or jumped).
    void update(int64_t internal, int64_t session, double ppm, bool step = false) {
        int64_t h0 = internal, s0 = session;
        if (ready_.load() && !step) {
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
    // Tests only: move the map as if the host clock had stalled or jumped.
    void shift(int64_t ns) {
        seq_.fetch_add(1, std::memory_order_acq_rel);
        session0_.store(session0_.load(std::memory_order_relaxed) + ns, std::memory_order_relaxed);
        seq_.fetch_add(1, std::memory_order_release);
    }
};
}  // namespace ba
