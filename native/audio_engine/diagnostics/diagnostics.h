// Bounded payload-free incident counters. Real-time writers only update atomics;
// JSON, text and Session publication happen on reporting/control threads.
#pragma once
#include <array>
#include <atomic>
#include "../engine/common.h"
namespace ba {
enum class Incident {
    packet_gap, missing_frames, late_packet, early_packet, unmapped_packet, decode_rejected,
    format_rejected, authentication_rejected, replay_too_old,
    recovery_deadline, recovery_attempt_limit, recovery_queue_limit,
    recovery_requested, recovery_received, history_unavailable,
    primary_stalled, primary_changed, source_clock_step, source_timeline_step,
    playback_reposition, output_callback_gap, response_time_changed,
    capture_overrun, capture_discontinuity, packet_too_large, send_failed,
    resample_failed, count
};
class Diagnostics {
    struct Counter {
        std::atomic<uint64_t> count{0}, at{0};
        std::atomic<int64_t> position{-1}, value{0};
    };
    std::array<Counter, size_t(Incident::count)> counters_{};
public:
    void record(Incident reason, uint64_t count = 1, int64_t position = -1, int64_t value = 0) {
        auto &c = counters_[size_t(reason)];
        c.position.store(position, std::memory_order_relaxed);
        c.value.store(value, std::memory_order_relaxed);
        c.at.store(host_now_ns(), std::memory_order_relaxed);
        c.count.fetch_add(count, std::memory_order_release);
    }
    json snapshot() const {
        static const char *names[] = {"packet_gap", "missing_frames", "late_packet", "early_packet", "unmapped_packet", "decode_rejected",
            "format_rejected", "authentication_rejected", "replay_too_old", "recovery_deadline", "recovery_attempt_limit",
            "recovery_queue_limit", "recovery_requested", "recovery_received", "history_unavailable", "primary_stalled",
            "primary_changed", "source_clock_step", "source_timeline_step", "playback_reposition", "output_callback_gap",
            "response_time_changed", "capture_overrun", "capture_discontinuity", "packet_too_large", "send_failed", "resample_failed"};
        static_assert(sizeof(names) / sizeof(*names) == size_t(Incident::count));
        json out = json::object();
        for (size_t i = 0; i < counters_.size(); ++i) {
            const auto &c = counters_[i];
            const auto count = c.count.load(std::memory_order_acquire);
            if (count) out[names[i]] = {{"count", count}, {"host_ns", c.at.load()}, {"position", c.position.load()}, {"value", c.value.load()}};
        }
        return out;
    }
};
} // namespace ba
