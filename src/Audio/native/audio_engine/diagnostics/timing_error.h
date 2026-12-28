#pragma once
#include <atomic>
#include <cstdint>
#include "../engine/message.h"

namespace ba {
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
