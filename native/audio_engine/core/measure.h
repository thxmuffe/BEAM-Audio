// Measurement cpp helper: the engine's private debug probe, separate from the
// official Device measurements in Erlang (ba_measurements). Native code counts
// what a platform source delivers (buffers per kind, frames, peak, non-zero
// samples) and Erlang's recorder stores each report. Audio payloads stay here:
// only counters leave. One producer thread, read by the packet thread.
#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>

#include "engine.h"

namespace ba {
class Measure {
   public:
    enum Kind { Video, AudioApp, AudioMic, Kinds };

    // Producer: one buffer of this kind arrived (video counts as one frame).
    void buffer(Kind kind, uint32_t frames, uint64_t now_ns) {
        buffers_[kind].fetch_add(1, std::memory_order_relaxed);
        frames_[kind].fetch_add(frames, std::memory_order_relaxed);
        last_ns_[kind].store(now_ns, std::memory_order_relaxed);
    }

    // Producer: the converted samples handed to the engine.
    void pcm(const float *samples, uint32_t count) {
        float peak = 0;
        uint32_t loud = 0;
        for (uint32_t i = 0; i < count; ++i) {
            const float a = std::abs(samples[i]);
            if (!std::isfinite(a)) continue;
            peak = std::max(peak, a);
            loud += a > 1e-6f;
        }
        samples_.fetch_add(count, std::memory_order_relaxed);
        non_zero_.fetch_add(loud, std::memory_order_relaxed);
        float seen = peak_.load(std::memory_order_relaxed);
        while (peak > seen && !peak_.compare_exchange_weak(seen, peak, std::memory_order_relaxed)) {}
    }

    // Producer: a buffer could not be converted or copied.
    void dropped() { dropped_.fetch_add(1, std::memory_order_relaxed); }

    // Reader: cumulative counters; peak covers the time since the last read.
    json snapshot(uint64_t now_ns) {
        static const char *names[Kinds] = {"video", "audio_app", "audio_mic"};
        json out = {{"samples", samples_.load()}, {"non_zero_samples", non_zero_.load()},
                    {"dropped_buffers", dropped_.load()}, {"peak", peak_.exchange(0)}};
        for (int k = 0; k < Kinds; ++k) {
            const uint64_t last = last_ns_[k].load();
            out[names[k]] = {{"buffers", buffers_[k].load()}, {"frames", frames_[k].load()},
                             {"age_ms", last && now_ns >= last ? json((now_ns - last) / 1000000) : json(nullptr)}};
        }
        return out;
    }

   private:
    std::atomic<uint64_t> buffers_[Kinds]{}, frames_[Kinds]{}, last_ns_[Kinds]{};
    std::atomic<uint64_t> samples_{0}, non_zero_{0}, dropped_{0};
    std::atomic<float> peak_{0};
};

inline Measure &measure() {
    static Measure instance;
    return instance;
}
}  // namespace ba
