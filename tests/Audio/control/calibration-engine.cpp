// Native unit test: independent hardware clocks, extra devices and failures.
// No OS audio devices, engine process, network or Device runtime is opened.
#include "../../../src/Audio/native/audio_engine/engine/device_io.h"
#include "../../../src/Audio/native/audio_engine/measurement/local_measurement.h"
#include <iostream>
#include <set>

static void require(bool value, const char *reason) {
    if (!value) throw std::runtime_error(reason);
}

struct Hardware : ba::Adapter {
    std::set<int> captures;
    std::vector<unsigned> outputs_opened;
    std::vector<int> stopped_captures;
    bool fail_listing = false;
    bool output = false;
    bool mic_present = true, speaker_present = true;
    uint32_t device_channels(bool input) const override { return input ? unsigned(mic_present) : 2u * speaker_present; }
    uint32_t capture_channels(int slot) const override { return slot == ba::MeasurementSlot ? 1 : 2; }
    uint32_t start_capture(int slot, ba::CaptureSource) override { captures.insert(slot); return 48000; }
    void stop_capture(int slot) override { stopped_captures.push_back(slot); captures.erase(slot); }
    uint32_t start_output() override { output = true; return 48000; }
    void stop_output() override { output = false; }
    std::vector<std::string> inputs() override { return {"Onboard mic", "USB mic", "Unavailable mic", "Silent mic"}; }
    uint32_t start_extra_capture(size_t index, int slot) override {
        if (index == 2) return 0;
        captures.insert(slot);
        return index == 1 ? 44100 : 48000;
    }
    std::vector<Output> outputs() override {
        if (fail_listing) throw std::runtime_error("output enumeration failed");
        return {{"Onboard", 2, true, false, -1, "onboard-1"}, {"Bluetooth", 1, false, true, -1, "bt-1"}, {"HDMI", 2, false}};
    }
    uint32_t start_extra_output(size_t index, unsigned group) override {
        outputs_opened.push_back(group);
        return index == 1 ? 44100 : 96000;
    }
    void stop_extra_outputs() override { outputs_opened.clear(); }
    std::string device_type() override { return "laptop"; }
    ba::json measurement_issues() const override {
        return ba::json::array({{{"name", "Unavailable mic"}, {"error", "device unavailable"}}});
    }
};

static std::vector<float> capture_block(uint32_t rate, uint32_t frames, uint64_t host, uint64_t first, double delay, bool over_music = false) {
    static const auto a = signals::round_sound(false, 48000).samples;
    static const auto b = signals::round_sound(false, 44100).samples;
    static const auto c = signals::round_sound(true, 48000).samples;
    const auto &run = over_music ? c : rate == 48000 ? a : b;
    std::vector<float> block(size_t(frames) * 2);
    for (uint32_t i = 0; i < frames; ++i) {
        const double seconds = (int64_t(host) - int64_t(first)) * 1e-9 + double(i) / rate - delay;
        float sample = 0;
        for (unsigned slot = 0; slot < 5; ++slot) {
            const auto frame = int64_t(std::llround((seconds - (over_music ? slot * 0.3 + (slot > 2 ? 1.2 : 0) : slot * 3.5)) * rate));
            if (frame >= 0 && size_t(frame) < run.size()) 
                sample += run[over_music && slot > 2 ? run.size() - 1 - size_t(frame) : size_t(frame)] * .2f;
        }
        block[i * 2] = sample;
        block[i * 2 + 1] = sample * .8f;
    }
    return block;
}

int main() {
    try {
        Hardware hardware;
        ba::LocalMeasurement measurement;
        hardware.mic_present = false;
        require(measurement.start(hardware, 0, true, false).at("output_channels") == 0, "missing microphone");
        hardware.mic_present = true;
        hardware.speaker_present = false;
        require(measurement.start(hardware, 0, true).at("output_channels") == 0, "missing speaker");
        hardware.speaker_present = true;
        const auto speaker = measurement.start(hardware, 0, true, false);
        require(speaker.at("input_channels") == 0 && hardware.captures.empty(), "speaker opened a mic");
        measurement.play({{"path", ""}, {"first_host_ns", 2000000000}, {"starts_ms", {0, 3500}}, {"own_slot", 0}, {"channels", 1}});
        for (unsigned tick = 0; tick < 110; ++tick) {
            std::vector<float> out(4800);
            measurement.render(out.data(), 2400, 1000000000ull + uint64_t(tick) * 50000000);
        }
        require(measurement.stop(hardware).at("outputs").size() == 3 && hardware.stopped_captures.empty(),
                "speaker-only round touched capture");
        const auto format = measurement.start(hardware, 0, true);
        require(format.at("output_channels") == 5, "not all outputs opened");
        require(format.at("device_type") == "laptop", "device type missing");
        require(format.at("outputs")[0].at("id") == "onboard-1" && format.at("outputs")[1].at("id") == "bt-1", "output IDs missing");
        require(format.at("input_channels") == 5, "not all available microphones opened");
        require(format.at("inputs").size() == 3, "microphone metadata missing");
        require(hardware.outputs_opened == std::vector<unsigned>({1, 2}), "extra outputs not started");
        require(hardware.captures == std::set<int>({-2, -3, -4}), "extra capture slots incorrect");
        const uint64_t base = 1000000000, first = base + 700000000;
        measurement.play({{"path", "measurement.wav"}, {"first_host_ns", first},
                          {"starts_ms", {0, 3500, 7000, 10500, 14000, 17500}}, {"own_slot", 0}});
        for (unsigned tick = 0; tick < 450; ++tick) {
            const uint64_t host = base + uint64_t(tick) * 50000000;
            auto a = capture_block(48000, 2400, host, first, .030);
            auto b = capture_block(44100, 2205, host + 5000000, first, .080);
            measurement.capture(a.data(), 2400, host);
            measurement.capture(b.data(), 2205, host + 5000000, 1);
            // The third successfully opened microphone supplies no callbacks.
            std::vector<float> out(4800 * 2);
            measurement.render(out.data(), 2400, host);
            measurement.render_extra(1, out.data(), 2205, host);
            measurement.render_extra(2, out.data(), 4800, host);
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        const auto recording = measurement.stop(hardware);
        require(hardware.captures.empty() && hardware.outputs_opened.empty() && !hardware.output, "devices leaked");
        require(recording.at("clipped") == 0, "unexpected clipping");
        require(recording.at("input_errors").size() == 1, "silent microphone not reported");
        ba::json result;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(60);
        do {
            result = measurement.result();
            require(std::chrono::steady_clock::now() < deadline, "analysis timed out");
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        } while (result.value("pending", false));
        require(result.at("pairs").size() == 15, "missing microphone/output pairs");
        bool onboard = false, usb = false;
        for (const auto &pair : result.at("pairs")) {
            require(pair.at("reference_input") == (pair.at("input_channel") == 1), "microphone origin lost");
            if (pair.at("slot") != 1) continue;
            const double arrival = pair.at("arrival_ms");
            if (pair.at("input_channel") == 1) onboard = std::abs(arrival - 30) < 2;
            if (pair.at("input_channel") == 2) usb = std::abs(arrival - 80) < 2;
        }
        require(onboard && usb, "independent sample rates/timestamps were mixed");
        require(result.at("pairs")[0].contains("level_db"), "loudness missing");
        // Over music: the run is added to what plays, only a microphone on air
        // goes silent, only while the runs sound, and no loudness is told.
        measurement.start(hardware, 48000, true, true, true);
        require(measurement.over_music() && !measurement.mutes(first, true), "muted before the round");
        measurement.play({{"path", "music.wav"}, {"first_host_ns", first}, {"starts_ms", {0, 300, 600, 2100, 2400, 2700}}, {"falls_from", 3}, {"own_slot", 2}, {"channels", 2}});
        require(measurement.mutes(first, true) && !measurement.mutes(first, false), "the wrong source is muted");
        require(!measurement.mutes(first - 1, true) && !measurement.mutes(first + 3700000000, true), "muted while no run sounds");
        // Own runs are slots 2 and 3, at 0.6 and 2.1 s, each 1 s long.
        require(!measurement.ducks(first - 901000000) && measurement.ducks(first - 899000000) &&
                measurement.ducks(first + 3599000000) && !measurement.ducks(first + 3601000000), "wrong room for own runs");
        const auto run = signals::solfeggio_run(48000);
        bool added = true;
        for (unsigned tick = 0; tick < 120; ++tick) {
            const uint64_t host = base + uint64_t(tick) * 50000000;
            auto heard = capture_block(48000, 2400, host, first, .030, true);
            for (size_t i = 0; i < heard.size(); ++i) heard[i] += .1f * float(std::sin(double(tick * 4800 + i) * .05));
            measurement.capture(heard.data(), 2400, host);
            std::vector<float> out(4800, .5f), other(9600);
            measurement.render(out.data(), 2400, host);
            measurement.render_extra(1, other.data(), 2205, host);
            measurement.render_extra(2, other.data(), 4800, host);
            const int64_t at = (int64_t(host) - int64_t(first)) * 48 / 1000000 - 28800;
            for (int64_t i = 0; i < 2400; ++i) {
                const float sound = at + i >= 0 && at + i < int64_t(run.size()) ? run[size_t(at + i)] : 0;
                // The right channel is the next slot, 1.5 s later: it falls.
                const int64_t back = int64_t(run.size()) - 1 - (at + i - 72000);
                const float fall = back >= 0 && back < int64_t(run.size()) ? run[size_t(back)] : 0;
                added &= std::abs(out[size_t(i) * 2] - .5f - sound) < 1e-5f && std::abs(out[size_t(i) * 2 + 1] - .5f - fall) < 1e-5f;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        require(added, "the run did not add to the music");
        measurement.stop(hardware);
        require(!measurement.over_music() && !measurement.mutes(first, true), "still over music after the round");
        do {
            result = measurement.result();
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        } while (result.value("pending", false));
        for (const auto &pair : result.at("pairs"))
            require(!pair.contains("level_db") && std::abs(pair.at("arrival_ms").get<double>() - 30) < 1, "wrong over music");
        // A second round borrows the running output and must leave it running.
        measurement.start(hardware, 96000, false);
        require(hardware.captures == std::set<int>({-2}), "single-input compatibility broken");
        try { measurement.stop(hardware); } catch (const ba::CommandError &) {}
        require(hardware.captures.empty(), "failed measurement leaked capture");
        Hardware failure;
        failure.fail_listing = true;
        try { measurement.start(failure, 0, false); } catch (const std::runtime_error &) {}
        require(failure.stopped_captures == std::vector<int>({ba::MeasurementSlot}), "cleanup stopped an unopened capture");
        require(failure.captures.empty() && !failure.output, "failed open leaked hardware");
        // A running output moves to the chosen speaker; a failed move is tried again.
        struct Moving : Hardware {
            bool moved = false, broken = false;
            bool output_moved() override { return moved; }
            uint32_t start_output() override {
                if (broken) throw std::runtime_error("speaker unavailable");
                output = true;
                return moved ? 44100 : 48000;
            }
        } moving;
        ba::DeviceIO io{moving};
        require(io.follow_output() == 0 && !moving.output, "an unused output was opened");
        require(io.start_output() == 48000 && io.follow_output() == 48000, "output did not start or moved by itself");
        moving.moved = moving.broken = true;
        try { io.follow_output(); require(false, "a failed move was hidden"); } catch (const std::runtime_error &e) {
            require(std::string(e.what()) == "speaker unavailable", e.what());
        }
        moving.output = false;
        moving.broken = false;
        require(io.follow_output() == 44100 && moving.output, "the move was not tried again");
        io.stop_output();
        require(!moving.output && io.follow_output() == 0, "the last user left the output open");
        std::cout << "PASS: all outputs, independent microphones/rates, partial failure, cleanup and repeated measurement\n";
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
