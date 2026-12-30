// The speaker mix's level (src/Audio/native/audio_engine/mixer/mix.h), without an engine:
// equal-power shares, and the limiter keeps in-phase sums at -1 dBFS.
#include <cassert>
#include <cmath>
#include <cstdio>
#include <vector>

#include "../../../src/Audio/native/audio_engine/mixer/mix.h"

constexpr uint32_t Rate = 48000, Channels = 2, Block = 256;
constexpr double Pi = 3.141592653589793;

// Runs `seconds` of a 440 Hz sine of amplitude `amplitude` (the streams'
// sum, as the engine hands it over) through the mix; returns the last
// 100 ms's peak and the loudest sample overall.
static std::pair<float, float> run(ba::Mix &mix, unsigned inputs, float amplitude, double seconds) {
    std::vector<float> block(Block * Channels);
    float last = 0, loudest = 0;
    const uint32_t total = uint32_t(seconds * Rate);
    for (uint32_t at = 0; at < total; at += Block) {
        for (uint32_t f = 0; f < Block; ++f)
            for (uint32_t k = 0; k < Channels; ++k) block[f * Channels + k] = amplitude * float(std::sin(2 * Pi * 440 * (at + f) / Rate));
        mix.apply(block.data(), Block, Channels, inputs, Rate, 0.02);
        for (uint32_t f = 0; f < Block; ++f) {
            const float v = std::fabs(block[f * Channels]);
            loudest = std::max(loudest, v);
            if (at + f >= total - Rate / 10) last = std::max(last, v);
        }
    }
    return {last, loudest};
}

int main() {
    ba::Mix mix;
    // One stream below the ceiling passes untouched.
    auto [one, one_max] = run(mix, 1, 0.5f, 0.5);
    assert(std::fabs(one - 0.5f) < 1e-3 && mix.take_deepest() == 1.0f);
    // Four streams: each gets half (equal power), reached by a ramp.
    run(mix, 4, 0.4f, 0.5);
    assert(std::fabs(mix.share() - 0.5f) < 1e-6);
    // Four identical full-scale streams in phase sum to 4.0; at half each, 2.0:
    // the limiter holds every sample at -1 dBFS.
    auto [held, loudest] = run(mix, 4, 4.0f, 1.0);
    const float deepest = mix.take_deepest();
    std::printf("in phase: loudest %.4f, last %.4f, deepest limit %.1f dB\n", loudest, held, 20 * std::log10(deepest));
    assert(loudest <= ba::Mix::Ceiling + 1e-6f && held > ba::Mix::Ceiling - 0.01f && deepest < 0.5f);
    // When the loud part ends, it lets go within half a second.
    auto [after, after_max] = run(mix, 4, 1.0f, 0.5);
    std::printf("after: %.4f (expected 0.5)\n", after);
    assert(std::fabs(after - 0.5f) < 0.5f * 0.12f);
    (void)one_max, (void)after_max;
    // The room made for a round's runs: 7 dB down over a second, and back.
    ba::Duck duck;
    std::vector<float> other(Rate * Channels, 1.0f);
    duck.apply(other.data(), Rate / 2, Channels, true, Rate);
    assert(std::fabs(20 * std::log10(other[Rate - 1]) + 3.5f) < 0.05f);
    duck.apply(other.data() + Rate, Rate / 2, Channels, true, Rate);
    assert(std::fabs(20 * std::log10(other.back()) + 7) < 0.05f);
    std::fill(other.begin(), other.end(), 1.0f);
    duck.apply(other.data(), Rate, Channels, false, Rate);
    assert(std::fabs(other.back() - 1) < 1e-3f);
    std::puts("PASS: one stream untouched; four get an equal-power half each; in-phase sums held at -1 dBFS; released after");
}
