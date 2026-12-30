// The speaker mix's level: what the summed streams are scaled by before they
// reach the output.
//
// Each stream gets an equal-power share of full scale, 1/sqrt(N) for N
// streams: streams with different content, or the same content a few
// milliseconds apart, add by power, so the mix keeps one stream's loudness as
// streams join or leave (owner 2026-12-21). A share change ramps over
// FadeSeconds, never steps.
//
// Where streams do add in phase (the same content, sample-aligned; the bass),
// the sum can pass full scale. A peak limiter catches that instead of a hard
// clip: it pulls the gain down at once to keep every sample at or below
// -1 dBFS, then lets go over ReleaseSeconds. Below the ceiling it does nothing.
#pragma once
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

namespace ba {
// Every change in what plays goes through the mixer as a fade, never a cut
// (owner 2026-11-29): a re-position crossfades from the old position to the
// new one, a stream fades in when it starts and out when it stops, and gain
// changes (play/pause, mixing more streams) ramp. Over this long.
constexpr double FadeSeconds = 0.02;

class Mix {
public:
    static constexpr float Ceiling = 0.8912509f;  // -1 dBFS
    static constexpr double ReleaseSeconds = 0.1;

    // out: frames x channels, the streams already summed. inputs: how many.
    void apply(float *out, uint32_t frames, uint32_t channels, unsigned inputs, uint32_t rate, double fade_seconds) {
        const float target = inputs > 1 ? 1.0f / std::sqrt(float(inputs)) : 1.0f;
        const float step = 1.0f / std::max(1.0f, float(rate) * float(fade_seconds));
        if (rate != release_rate_) release_ = float(std::exp(-1.0 / (double(rate) * ReleaseSeconds))), release_rate_ = rate;
        for (uint32_t f = 0; f < frames; ++f) {
            share_ = share_ < target ? std::min(target, share_ + step) : std::max(target, share_ - step);
            float *frame = out + size_t(f) * channels;
            float peak = 0.0f;
            for (uint32_t k = 0; k < channels; ++k) peak = std::max(peak, std::fabs(frame[k] * share_));
            envelope_ = std::max(peak, envelope_ * release_);
            const float limit = envelope_ > Ceiling ? Ceiling / envelope_ : 1.0f;
            deepest_ = std::min(deepest_, limit);
            for (uint32_t k = 0; k < channels; ++k) frame[k] *= share_ * limit;
        }
    }
    float share() const { return share_; }
    // The deepest limiter gain since the last call (1: it never acted).
    float take_deepest() { const float d = deepest_; deepest_ = 1.0f; return d; }
    void reset() { share_ = 1.0f, envelope_ = 0.0f, deepest_ = 1.0f; }

private:
    float share_ = 1.0f, envelope_ = 0.0f, deepest_ = 1.0f, release_ = 0.0f;
    uint32_t release_rate_ = 0;
};

// Makes room for a round's runs: what else plays goes 7 dB down and back, over
// one second each way. Only this output; no volume is touched.
class Duck {
public:
    static constexpr float Depth = 7;  // dB
    static constexpr double Seconds = 1;

    void apply(float *out, uint32_t frames, uint32_t channels, bool down, uint32_t rate) {
        if (!down && db_ == 0) return;
        const float step = Depth / float(rate * Seconds);
        for (uint32_t f = 0; f < frames; ++f) {
            db_ = down ? std::max(-Depth, db_ - step) : std::min(0.f, db_ + step);
            const float gain = std::pow(10.f, db_ / 20);
            for (uint32_t k = 0; k < channels; ++k) out[size_t(f) * channels + k] *= gain;
        }
    }

private:
    float db_ = 0;
};
}  // namespace ba
