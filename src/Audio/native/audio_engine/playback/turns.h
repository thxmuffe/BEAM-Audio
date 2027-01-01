// Timed calibration turns: while the programme plays, this Session's sound is
// for a while quieter, later, or has a test sound added, so that a microphone
// can tell speakers apart. Set by one control thread, applied by the audio one.
#pragma once
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace ba {
struct Turn {
    uint64_t from_ns = 0, until_ns = 0;  // host time
    float gain = 1;                      // of the programme
    uint32_t delay_us = 0;               // the programme this much later
    float f1 = 0, f2 = 0;                // a sweep from f1 to f2 Hz; f1 0: noise seeded by f2
    float level = 0;                     // of the added sound, full scale 1; 0: none
};

class Turns {
   public:
    static constexpr size_t Max = 32;
    static constexpr uint32_t Channels = 2, Frames = 1u << 15;  // holds 170 ms at 192 kHz
    static constexpr uint32_t MaxDelayUs = 150000;
    static constexpr size_t MaxPoints = 48, MaxNotes = 64;
    struct Note {
        float at_s = 0, hz = 0;
    };

    // Control thread. Bell notes for a while, louder on each channel as its
    // gains (evenly spaced over the time) say: how a sound seems to move.
    void chime(uint64_t from_ns, uint64_t until_ns, const std::vector<float> &left, const std::vector<float> &right,
               const std::vector<Note> &notes) {
        points_.store(0, std::memory_order_release);
        const size_t played = std::min(notes.size(), MaxNotes);
        for (size_t i = 0; i < played; ++i) notes_[i * 2] = notes[i].at_s, notes_[i * 2 + 1] = notes[i].hz;
        note_count_ = played;
        const size_t n = std::min({left.size(), right.size(), MaxPoints});
        for (size_t i = 0; i < n; ++i) gains_[i * Channels] = left[i], gains_[i * Channels + 1] = right[i];
        chime_from_ = from_ns, chime_until_ = until_ns;
        points_.store(n, std::memory_order_release);
    }

    // Control thread. Replaces every turn.
    void set(const std::vector<Turn> &turns) {
        count_.store(0, std::memory_order_release);
        const size_t n = std::min(turns.size(), Max);
        for (size_t i = 0; i < n; ++i) slots_[i].store(turns[i]);
        count_.store(n, std::memory_order_release);
    }

    // Noise sample n of a seed, the same for whoever analyses it: +-1.
    static float noise(uint32_t seed, uint64_t n) {
        uint64_t x = (uint64_t(seed) << 40) + n + 0x9E3779B97F4A7C15ull;
        x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
        x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
        return (x ^ (x >> 31)) & 1 ? 1.f : -1.f;
    }

    // Audio thread, once per sample frame of a stereo buffer starting at host_ns.
    // silent: the Session is hushed, which wins over every turn.
    void apply(float *buffer, uint32_t frames, uint64_t host_ns, uint32_t rate, bool silent) {
        const size_t n = count_.load(std::memory_order_acquire);
        const float step = 50.f / rate;  // a 20 ms fade
        const size_t points = points_.load(std::memory_order_acquire);
        const uint64_t chime_from = chime_from_.load(std::memory_order_relaxed),
                       chime_until = chime_until_.load(std::memory_order_relaxed);
        for (uint32_t i = 0; i < frames; ++i) {
            const uint64_t at = host_ns + uint64_t(i) * 1000000000ull / rate;
            Turn turn;
            for (size_t k = 0; k < n; ++k) {
                const Turn t = slots_[k].load();
                if (at >= t.from_ns && at < t.until_ns) turn = t;
            }
            const bool chiming = points > 1 && at >= chime_from && at < chime_until;
            float note = 0, place[Channels] = {0, 0};
            if (chiming && !silent) {
                const double t = (at - chime_from) * 1e-9, length = (chime_until - chime_from) * 1e-9;
                note = bells(t, length);
                const double x = t / length * (points - 1);
                const size_t p = std::min(static_cast<size_t>(x), points - 2);
                for (uint32_t c = 0; c < Channels; ++c)
                    place[c] = static_cast<float>(gains_[p * Channels + c] * (1 - (x - p)) + gains_[(p + 1) * Channels + c] * (x - p));
            }
            // The programme makes a little room for the bells.
            const float wanted = silent ? 0.f : turn.gain * (chiming ? .5f : 1.f);
            gain_ += std::clamp(wanted - gain_, -step, step);
            const uint32_t delay = static_cast<uint32_t>(uint64_t(turn.delay_us) * rate / 1000000);
            // Fade out of one delay before taking up another, so nothing clicks.
            if (mix_ == 0) delay_ = std::min(delay, Frames - 1);
            mix_ += std::clamp((delay && delay == delay_ ? 1.f : 0.f) - mix_, -step, step);
            const float added = silent ? 0.f : sound(turn, at, rate);
            for (uint32_t c = 0; c < Channels; ++c) {
                float &sample = buffer[i * Channels + c];
                history_[head_ * Channels + c] = sample;
                const float late = history_[((head_ + Frames - delay_) % Frames) * Channels + c];
                sample = (sample * (1 - mix_) + late * mix_) * gain_ + added + note * place[c];
            }
            head_ = (head_ + 1) % Frames;
        }
    }

   private:
    // The notes sounding at t, each a struck bell ringing for about half a second.
    float bells(double t, double length) const {
        float sum = 0;
        for (size_t i = 0, n = note_count_.load(std::memory_order_relaxed); i < n; ++i) {
            const double dt = t - notes_[i * 2].load(std::memory_order_relaxed);
            if (dt < 0 || dt > .8) continue;
            const double w = 6.283185307179586 * notes_[i * 2 + 1].load(std::memory_order_relaxed) * dt;
            const double ring = std::exp(-7 * dt) * std::min(dt / .004, 1.0);
            sum += static_cast<float>(ring * (std::sin(w) + .35 * std::sin(2 * w) + .2 * std::sin(2.76 * w)));
        }
        const float fade = static_cast<float>(std::clamp((length - t) / .3, 0.0, 1.0));
        return .09f * fade * sum;
    }

    static float sound(const Turn &turn, uint64_t at, uint32_t rate) {
        if (turn.level <= 0) return 0;
        const double t = (at - turn.from_ns) * 1e-9, length = (turn.until_ns - turn.from_ns) * 1e-9;
        const float fade = static_cast<float>(std::clamp(std::min(t, length - t) / .005, 0.0, 1.0));
        if (turn.f1 <= 0) return turn.level * fade * noise(static_cast<uint32_t>(turn.f2), std::llround(t * rate));
        const double cycles = turn.f1 * t + (turn.f2 - turn.f1) * t * t / (2 * length);
        return turn.level * fade * static_cast<float>(std::sin(6.283185307179586 * cycles));
    }

    // Each field on its own: a turn read while it is replaced lasts one frame.
    struct Slot {
        std::atomic<uint64_t> from{0}, until{0};
        std::atomic<float> gain{1}, f1{0}, f2{0}, level{0};
        std::atomic<uint32_t> delay_us{0};
        void store(const Turn &t) {
            from = t.from_ns, until = t.until_ns, gain = t.gain, delay_us = t.delay_us, f1 = t.f1, f2 = t.f2, level = t.level;
        }
        Turn load() const {
            constexpr auto relaxed = std::memory_order_relaxed;
            return {from.load(relaxed), until.load(relaxed), gain.load(relaxed), delay_us.load(relaxed),
                    f1.load(relaxed), f2.load(relaxed), level.load(relaxed)};
        }
    };
    std::array<std::atomic<float>, MaxPoints * Channels> gains_{};
    std::array<std::atomic<float>, MaxNotes * 2> notes_{};  // [seconds in, Hz]
    std::atomic<size_t> note_count_{0};
    std::atomic<uint64_t> chime_from_{0}, chime_until_{0};
    std::atomic<size_t> points_{0};
    std::array<Slot, Max> slots_;
    std::atomic<size_t> count_{0};
    std::array<float, Frames * Channels> history_{};  // audio thread only, as below
    uint32_t head_ = 0, delay_ = 0;
    float gain_ = 1, mix_ = 0;
};
}  // namespace ba
