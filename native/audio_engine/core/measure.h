// Measurement cpp helper: the engine's private debug probe, separate from the
// official Device measurements in Erlang (ba_measurements). Native code counts
// what a platform source delivers (buffers per kind, frames, peak, non-zero
// samples) and Erlang's recorder stores each report. Audio payloads stay here:
// only counters leave. One producer thread, read by the packet thread.
//
// The counters are plain integers updated with atomic builtins, so a platform
// can place them in memory shared with another process (the iPhone broadcast
// extension writes, the app's engine reads): see attach().
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>

#include "engine.h"

namespace ba {
struct MeasureCounts {
    uint64_t buffers[3], frames[3], last_ns[3];
    uint64_t samples, non_zero, dropped;
    uint32_t peak_bits;  // float bits of the peak since the last snapshot
};

class Measure {
   public:
    enum Kind { Video, AudioApp, AudioMic, Kinds };

    // Use shared counters instead of the private ones. The writer resets them.
    void attach(MeasureCounts *shared, bool reset) {
        if (reset) std::memset(shared, 0, sizeof(*shared));
        c_ = shared;
    }

    // Producer: one buffer of this kind arrived (video counts as one frame).
    void buffer(Kind kind, uint32_t frames, uint64_t now_ns) {
        add(c_->buffers[kind], 1), add(c_->frames[kind], frames);
        __atomic_store_n(&c_->last_ns[kind], now_ns, __ATOMIC_RELAXED);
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
        add(c_->samples, count), add(c_->non_zero, loud);
        uint32_t seen = __atomic_load_n(&c_->peak_bits, __ATOMIC_RELAXED), bits;
        do { std::memcpy(&bits, &peak, 4); } while (as_float(seen) < peak &&
            !__atomic_compare_exchange_n(&c_->peak_bits, &seen, bits, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED));
    }

    // Producer: a buffer could not be converted or copied.
    void dropped() { add(c_->dropped, 1); }

    // Reader: cumulative counters; peak covers the time since the last read.
    json snapshot(uint64_t now_ns) {
        static const char *names[Kinds] = {"video", "audio_app", "audio_mic"};
        json out = {{"samples", load(c_->samples)}, {"non_zero_samples", load(c_->non_zero)},
                    {"dropped_buffers", load(c_->dropped)},
                    {"peak", as_float(__atomic_exchange_n(&c_->peak_bits, 0u, __ATOMIC_RELAXED))}};
        for (int k = 0; k < Kinds; ++k) {
            const uint64_t last = load(c_->last_ns[k]);
            out[names[k]] = {{"buffers", load(c_->buffers[k])}, {"frames", load(c_->frames[k])},
                             {"age_ms", last && now_ns >= last ? json((now_ns - last) / 1000000) : json(nullptr)}};
        }
        return out;
    }

   private:
    static void add(uint64_t &v, uint64_t n) { __atomic_fetch_add(&v, n, __ATOMIC_RELAXED); }
    static uint64_t load(uint64_t &v) { return __atomic_load_n(&v, __ATOMIC_RELAXED); }
    static float as_float(uint32_t bits) { float f; std::memcpy(&f, &bits, 4); return f; }
    MeasureCounts own_{};
    MeasureCounts *c_ = &own_;
};

inline Measure &measure() {
    static Measure instance;
    return instance;
}
}  // namespace ba
