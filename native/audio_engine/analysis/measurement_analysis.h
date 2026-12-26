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
inline json analyse(Recorder::Result r, unsigned inputs, uint64_t first, unsigned count, unsigned stride) {
    std::ifstream file(r.path, std::ios::binary);
    json pairs = json::array();
    // From 0.3 s before each slot's expected arrival to 1.2 s after its
    // 4 s sweep ends: a Bluetooth speaker can arrive over 0.5 s late. The
    // next slot's sweep starts 3.5 s in, so only the first 1.5 s (up to
    // 1.2 s late) is searched for this slot's direct sound.
    const size_t frames = r.rate * 55 / 10;
    std::vector<float> block(frames * inputs), mono(frames);
    for (unsigned i = 0; i < count; ++i) {
        const double expected = (int64_t(first) - int64_t(r.first_host_ns)) * 1e-9 + i * stride / 1000.0;
        const int64_t from = std::llround((expected - 0.3) * r.rate);
        if (from < 0 || from + frames > r.frames) fail("incomplete calibration window");
        file.seekg(Recorder::HeaderBytes + from * inputs * sizeof(float));
        if (!file.read(reinterpret_cast<char *>(block.data()), block.size() * sizeof(float))) fail("cannot read calibration");
        for (unsigned ch = 0; ch < inputs; ++ch) {
            for (size_t j = 0; j < frames; ++j) mono[j] = block[j * inputs + ch];
            auto response = acoustic::response(mono, r.rate, 20, 20000, 4000, r.rate * 3 / 2);
            const double onset = from + response.direct + response.fraction;
            const size_t echo = response.strongest > response.direct ? response.strongest - response.direct : 0;
            json bands = json::array();
            // Loudness: the mean of 500 Hz to 4 kHz, which every speaker plays, phones too.
            double level = 0;
            int heard = 0;
            for (const auto &b : acoustic::bands(response.impulse, response.direct, r.rate, 20, 20000)) {
                bands.push_back({{"hz", b.hz}, {"db", b.db}});
                if (b.hz >= 500 && b.hz <= 4000) level += b.db, ++heard;
            }
            pairs.push_back({{"slot", i + 1}, {"input_channel", ch + 1}, {"onset_frame", onset},
                             {"arrival_ms", (onset / r.rate - expected) * 1000}, {"ir_snr_db", response.snr},
                             {"strongest_after_ms", echo * 1000.0 / r.rate}, {"bands", bands},
                             {"level_db", level / std::max(heard, 1)}});
        }
    }
    return {{"pairs", pairs}};
}
struct RecordedInput {
    Recorder::Result recording;
    unsigned channels, base;
    std::string name;
};
inline json analyse_inputs(std::vector<RecordedInput> inputs, uint64_t first, unsigned count, unsigned stride) {
    json pairs = json::array(), issues = json::array();
    for (const auto &input : inputs) {
        try {
            const auto analysed = analyse(input.recording, input.channels, first, count, stride);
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
