// Test signals: the one implementation of the synth's samples. The synth
// (synth.cpp) plays them; the analysis (src/Audio/native/analysis/analysis.cpp) rebuilds
// the same samples as its reference, so the two never drift apart.
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <istream>
#include <string>
#include <vector>

namespace signals {

constexpr uint32_t Rate = 48000;
constexpr float Amplitude = 0.25f;  // -12 dBFS
constexpr double TwoPi = 2 * 3.14159265358979323846;

struct Tone {
    double hz;
    uint64_t frames;
};

// "HZ:MS HZ:MS ..." from a stream of words.
inline std::vector<Tone> parse_tones(std::istream &words) {
    std::vector<Tone> out;
    for (double hz, ms; words >> hz && words.get() == ':' && words >> ms;) out.push_back({hz, uint64_t(ms * Rate / 1000)});
    return out;
}

// A tone sequence played once from its start, then silence; one sample per call.
class Player {
    std::vector<Tone> sequence_;
    size_t at_ = 0;
    uint64_t played_ = 0;  // frames of sequence_[at_]
    double phase_ = 0;

   public:
    Player() = default;
    explicit Player(std::vector<Tone> sequence) : sequence_(std::move(sequence)) {}
    float next() {
        const double hz = at_ < sequence_.size() ? sequence_[at_].hz : 0;
        if (at_ < sequence_.size() && ++played_ >= sequence_[at_].frames) ++at_, played_ = 0;
        phase_ = std::fmod(phase_ + TwoPi * hz / Rate, TwoPi);
        return hz ? Amplitude * float(std::sin(phase_)) : 0.0f;
    }
};

// A tone sequence's samples.
inline std::vector<float> tones(const std::vector<Tone> &sequence) {
    uint64_t total = 0;
    for (const Tone &t : sequence) total += t.frames;
    Player player(sequence);
    std::vector<float> out(total);
    for (float &s : out) s = player.next();
    return out;
}

// An exponential sine sweep from f1 to f2 Hz over ms (Farina): each octave takes
// the same time, so deconvolving a recording of it gives the impulse response.
// Raised-cosine fades of 10 ms at both ends keep its edges from clicking.
inline std::vector<float> sweep(double f1, double f2, double ms, uint32_t sample_rate = Rate) {
    const size_t frames = size_t(ms * sample_rate / 1000);
    const double seconds = double(frames) / sample_rate, rate = std::log(f2 / f1) / seconds;  // ln(f2/f1) per second
    const size_t fade = std::min<size_t>(sample_rate / 100, frames / 2);
    std::vector<float> out(frames);
    for (size_t i = 0; i < frames; ++i) {
        const double t = double(i) / sample_rate;
        double gain = 1;
        if (i < fade) gain = 0.5 - 0.5 * std::cos(3.14159265358979323846 * double(i) / double(fade));
        if (frames - i <= fade) gain = 0.5 - 0.5 * std::cos(3.14159265358979323846 * double(frames - i) / double(fade));
        out[i] = Amplitude * float(gain * std::sin(TwoPi * f1 / rate * (std::exp(rate * t) - 1)));
    }
    return out;
}

}  // namespace signals
