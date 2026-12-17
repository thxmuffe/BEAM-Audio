// Tone sequences: the one implementation of the synth's samples. The synth
// (synth.cpp) plays them; the analysis (native/analysis/analysis.cpp) rebuilds
// the same samples as its reference, so the two never drift apart.
#pragma once

#include <cmath>
#include <cstdint>
#include <sstream>
#include <string>
#include <vector>

namespace tones {

constexpr uint32_t Rate = 48000;
constexpr float Amplitude = 0.25f;  // -12 dBFS
constexpr double TwoPi = 2 * 3.14159265358979323846;

struct Tone {
    double hz;
    uint64_t frames;
};

// "HZ:MS HZ:MS ..." from a stream of words.
inline std::vector<Tone> parse(std::istream &words) {
    std::vector<Tone> out;
    for (double hz, ms; words >> hz && words.get() == ':' && words >> ms;) out.push_back({hz, uint64_t(ms * Rate / 1000)});
    return out;
}

// A sequence played once from its start, then silence; one sample per call.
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

// The whole sequence's samples.
inline std::vector<float> samples(const std::vector<Tone> &sequence) {
    uint64_t total = 0;
    for (const Tone &t : sequence) total += t.frames;
    Player player(sequence);
    std::vector<float> out(total);
    for (float &s : out) s = player.next();
    return out;
}

}  // namespace tones
