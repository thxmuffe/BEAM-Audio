#pragma once
#include <atomic>
#include <cstdint>

namespace ba {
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
}  // namespace ba
