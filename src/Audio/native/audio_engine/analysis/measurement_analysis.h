// Analysis of one local measurement's recordings (LocalMeasurement): for
// each sweep slot and microphone channel, the impulse response's direct
// arrival, its signal-to-noise ratio, the strongest echo and the frequency
// bands. Runs on its own thread after the recording ends.
#pragma once
#include "../engine/common.h"
#include "../recording/recorder.h"
#include "../../analysis/response.h"
#include <fstream>
#include <string>
#include <vector>

namespace ba::measurement {
// Read one time window at a time. Neither the engine control thread nor
// the real-time callbacks perform FFTs or wait for the full recording.
// starts: when each slot starts, in ms after first, and when the last one ends.
// falls_from: the first slot that plays the sound backwards.
// over_music: the solfeggio run, and other sound played too, so what arrived
// tells no loudness. Otherwise the sweep.
inline json analyse(Recorder::Result r, unsigned inputs, uint64_t first, const std::vector<unsigned> &starts, bool over_music,
                    size_t falls_from = SIZE_MAX) {
    std::ifstream file(r.path, std::ios::binary);
    json pairs = json::array();
    // The sounds overlap, and all are the same: a slot's own arrives before the
    // next one can, and at most 1.2 s late, as a Bluetooth speaker may. The window
    // reaches 0.3 s before the slot, and the sound's length after its last arrival.
    const signals::RoundSound sound = signals::round_sound(over_music, r.rate);
    const std::vector<float> &run = sound.samples, falling(run.rbegin(), run.rend());
    const size_t lead = r.rate * 3 / 10, early = size_t(sound.early_ms * r.rate / 1000);
    const auto respond = [&](const std::vector<float> &y, size_t to, bool falls = false) {
        return acoustic::response_to(y, r.rate, falls ? falling : run, lead - early, to, sound.floor);
    };
    // The sound is not equally loud at every frequency: what its own response shows is 0 dB.
    std::vector<float> self(lead + run.size() + r.rate / 5);
    std::copy(run.begin(), run.end(), self.begin() + lead);
    const auto played = respond(self, lead + r.rate / 20);
    const auto flat = acoustic::bands(played.impulse, played.direct, r.rate, sound.low, sound.high);
    for (size_t i = 0; i + 1 < starts.size(); ++i) {
        const size_t late = std::min<size_t>(size_t(starts[i + 1] - starts[i]) * r.rate / 1000 - r.rate / 20, r.rate * 12 / 10);
        const size_t frames = lead + late + run.size();
        std::vector<float> block(frames * inputs), mono(frames);
        const double expected = (int64_t(first) - int64_t(r.first_host_ns)) * 1e-9 + starts[i] / 1000.0;
        const int64_t from = std::llround((expected - 0.3) * r.rate);
        if (from < 0 || from + frames > r.frames) fail("incomplete calibration window");
        file.seekg(Recorder::HeaderBytes + from * inputs * sizeof(float));
        if (!file.read(reinterpret_cast<char *>(block.data()), block.size() * sizeof(float))) fail("cannot read calibration");
        for (unsigned ch = 0; ch < inputs; ++ch) {
            for (size_t j = 0; j < frames; ++j) mono[j] = block[j * inputs + ch];
            const auto response = respond(mono, lead + late, i >= falls_from);
            const double onset = from + response.direct + response.fraction;
            const size_t echo = response.strongest > response.direct ? response.strongest - response.direct : 0;
            json bands = json::array();
            // Loudness: the mean of 500 Hz to 4 kHz, which every speaker plays, phones too.
            double level = 0;
            int heard = 0;
            const auto measured = acoustic::bands(response.impulse, response.direct, r.rate, sound.low, sound.high);
            for (size_t b = 0; !over_music && b < measured.size(); ++b) {
                const double db = measured[b].db - flat[b].db;
                bands.push_back({{"hz", measured[b].hz}, {"db", std::round(db * 10) / 10}});
                if (measured[b].hz >= 500 && measured[b].hz <= 4000) level += db, ++heard;
            }
            pairs.push_back({{"slot", i + 1}, {"input_channel", ch + 1}, {"onset_frame", onset},
                             {"arrival_ms", (onset / r.rate - expected) * 1000}, {"ir_snr_db", response.snr},
                             {"strongest_after_ms", echo * 1000.0 / r.rate}, {"bands", bands}});
            if (heard) pairs.back()["level_db"] = level / heard;
        }
    }
    return {{"pairs", pairs}};
}
struct RecordedInput {
    Recorder::Result recording;
    unsigned channels, base;
    std::string name;
};
inline json analyse_inputs(std::vector<RecordedInput> inputs, uint64_t first, std::vector<unsigned> starts, bool over_music,
                           size_t falls_from) {
    json pairs = json::array(), issues = json::array();
    for (const auto &input : inputs) {
        try {
            const auto analysed = analyse(input.recording, input.channels, first, starts, over_music, falls_from);
            for (auto pair : analysed.at("pairs")) {
                pair["input_channel"] = pair.at("input_channel").get<unsigned>() + input.base;
                pair["input_device"] = input.name;
                pair["reference_input"] = input.base == 0;
                pairs.push_back(std::move(pair));
            }
        } catch (const std::exception &error) {
            issues.push_back({{"name", input.name}, {"error", error.what()}});
        }
    }
    if (pairs.empty()) fail("no microphone produced a complete calibration recording");
    return {{"pairs", pairs}, {"input_errors", issues}};
}
}  // namespace ba::measurement
