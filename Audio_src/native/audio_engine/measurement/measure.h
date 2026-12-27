// Measurement cpp helper: the engine's private debug probe, separate from the
// official Device measurements in Erlang (swarm_measurements). Native code counts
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
#if defined(_MSC_VER) && !defined(__clang__)
#include <intrin.h>
#endif

#include "../engine/message.h"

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
        store(c_->last_ns[kind], now_ns);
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
        uint32_t seen = load(c_->peak_bits), bits;
        do { std::memcpy(&bits, &peak, 4); } while (as_float(seen) < peak && !swap_if(c_->peak_bits, seen, bits));
    }

    // Producer: a buffer could not be converted or copied.
    void dropped() { add(c_->dropped, 1); }

    // Reader: cumulative counters; peak covers the time since the last read.
    json snapshot(uint64_t now_ns) {
        static const char *names[Kinds] = {"video", "audio_app", "audio_mic"};
        json out = {{"samples", load(c_->samples)}, {"non_zero_samples", load(c_->non_zero)},
                    {"dropped_buffers", load(c_->dropped)},
                    {"peak", as_float(exchange(c_->peak_bits, 0))}};
        for (int k = 0; k < Kinds; ++k) {
            const uint64_t last = load(c_->last_ns[k]);
            out[names[k]] = {{"buffers", load(c_->buffers[k])}, {"frames", load(c_->frames[k])},
                             {"age_ms", last && now_ns >= last ? json((now_ns - last) / 1000000) : json(nullptr)}};
        }
        return out;
    }

   private:
    // Relaxed atomics on plain integers (shared memory needs plain layout).
#if defined(_MSC_VER) && !defined(__clang__)
    static volatile long long *p(uint64_t &v) { return reinterpret_cast<volatile long long *>(&v); }
    static volatile long *p(uint32_t &v) { return reinterpret_cast<volatile long *>(&v); }
    static void add(uint64_t &v, uint64_t n) { _InterlockedExchangeAdd64(p(v), (long long)n); }
    static void store(uint64_t &v, uint64_t n) { _InterlockedExchange64(p(v), (long long)n); }
    static uint64_t load(uint64_t &v) { return (uint64_t)_InterlockedOr64(p(v), 0); }
    static uint32_t load(uint32_t &v) { return (uint32_t)_InterlockedOr(p(v), 0); }
    static uint32_t exchange(uint32_t &v, uint32_t n) { return (uint32_t)_InterlockedExchange(p(v), (long)n); }
    static bool swap_if(uint32_t &v, uint32_t &seen, uint32_t n) {
        const uint32_t old = (uint32_t)_InterlockedCompareExchange(p(v), (long)n, (long)seen);
        return old == seen || (seen = old, false);
    }
#else
    static void add(uint64_t &v, uint64_t n) { __atomic_fetch_add(&v, n, __ATOMIC_RELAXED); }
    static void store(uint64_t &v, uint64_t n) { __atomic_store_n(&v, n, __ATOMIC_RELAXED); }
    static uint64_t load(uint64_t &v) { return __atomic_load_n(&v, __ATOMIC_RELAXED); }
    static uint32_t load(uint32_t &v) { return __atomic_load_n(&v, __ATOMIC_RELAXED); }
    static uint32_t exchange(uint32_t &v, uint32_t n) { return __atomic_exchange_n(&v, n, __ATOMIC_RELAXED); }
    static bool swap_if(uint32_t &v, uint32_t &seen, uint32_t n) {
        return __atomic_compare_exchange_n(&v, &seen, n, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
    }
#endif
    static float as_float(uint32_t bits) { float f; std::memcpy(&f, &bits, 4); return f; }
    MeasureCounts own_{};
    MeasureCounts *c_ = &own_;
};

inline Measure &measure() {
    static Measure instance;
    return instance;
}
}  // namespace ba
