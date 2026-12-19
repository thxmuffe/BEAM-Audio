// One Device's exclusive acoustic measurement. The synth renders a mono clip
// offline. Play it once per output, keeping one continuous input sample clock.
// Control owns the devices. Callbacks touch no files and never wait.
#pragma once
#include "common.h"
#include "recorder.h"
#include <array>
#include <fstream>
#include <vector>

namespace ba {
class LocalMeasurement {
    Recorder mic_;
    std::vector<float> clip_;
    uint32_t inputs_ = 0, outputs_ = 0, input_rate_ = 0, output_rate_ = 0;
    std::atomic<bool> armed_{false}, hearing_{false};
    // Output callback only until stop_output joins it.
    uint64_t position_ = 0, expected_ = 0;
    std::array<uint64_t, Channels> starts_{};
    bool gap_ = false;

   public:
    static constexpr int Slot = -1;  // never routed to a Sender
    bool open = false;              // control thread only

    json start(Shell &shell) {
        inputs_ = shell.device_channels(true);
        outputs_ = shell.device_channels(false);
        if (!inputs_ || !outputs_ || inputs_ > Channels || outputs_ > Channels)
            fail("local calibration requires mono or stereo hardware");
        try {
            input_rate_ = shell.start_capture(Slot, "mic");
            output_rate_ = shell.start_output();
            if ((input_rate_ != 44100 && input_rate_ != 48000) || (output_rate_ != 44100 && output_rate_ != 48000))
                fail("local calibration requires 44100 or 48000 Hz");
        } catch (...) {
            shell.stop_output();
            shell.stop_capture(Slot);
            throw;
        }
        open = true;
        return {{"input_channels", inputs_}, {"output_channels", outputs_}, {"input_rate", input_rate_}, {"output_rate", output_rate_}};
    }

    json play(const json &c) {
        if (!open || armed_.load()) fail("local measurement is not ready");
        const int ms = c.at("ms");
        if (ms < 1 || ms > 60000) fail("invalid clip duration");
        clip_.resize(uint64_t(ms) * output_rate_ / 1000);
        std::ifstream file(c.at("clip").get<std::string>(), std::ios::binary);
        if (!file.read(reinterpret_cast<char *>(clip_.data()), clip_.size() * sizeof(float)) || file.peek() != EOF)
            fail("incomplete local clip");
        starts_.fill(0);
        position_ = expected_ = 0;
        gap_ = false;
        hearing_ = false;
        if (!mic_.start(c.at("path"), inputs_)) fail("cannot start local recording");
        armed_ = true;
        return {{"duration_ms", outputs_ * (ms + 1000)}};
    }

    void capture(const float *in, uint32_t frames, uint64_t host) {
        if (!armed_.load() || !frames) return;
        mic_.push(in, frames, host, -1, input_rate_);
        hearing_.store(true);
    }

    // The engine has already zeroed both channels. Leave half a second on
    // either side of each sweep. Timestamp its first frame on the host clock.
    bool render(float *out, uint32_t frames, uint64_t host) {
        if (!armed_.load()) return false;
        if (!hearing_.load()) return true;
        if (expected_ && std::abs(int64_t(host) - int64_t(expected_)) > 2000000) gap_ = true;
        expected_ = host + uint64_t(frames) * 1000000000 / output_rate_;
        const uint64_t slot = clip_.size() + output_rate_;
        for (uint32_t i = 0; i < frames; ++i, ++position_) {
            const uint64_t channel = position_ / slot, frame = position_ % slot;
            if (channel >= outputs_ || frame < output_rate_ / 2) continue;
            const size_t k = frame - output_rate_ / 2;
            if (!k) starts_[channel] = host + uint64_t(i) * 1000000000 / output_rate_;
            if (k < clip_.size()) out[i * Channels + channel] = clip_[k];
        }
        return true;
    }

    json stop(Shell &shell) {
        if (!open) return json::object();
        armed_ = false;
        shell.stop_output();
        shell.stop_capture(Slot);
        open = false;
        const auto r = mic_.stop();
        const uint64_t end = outputs_ * (clip_.size() + output_rate_) - output_rate_ / 2;
        clip_.clear();
        if (!r.frames || position_ < end || !starts_[outputs_ - 1])
            fail("missing microphone or speaker callbacks");
        if (gap_ || r.dropped_frames || r.discontinuities || r.rate_changed)
            fail("interrupted local measurement");
        return {{"first_host_ns", r.first_host_ns}, {"frames", r.frames}, {"clipped", r.clipped},
                {"output_host_ns", std::vector<uint64_t>(starts_.begin(), starts_.begin() + outputs_)}};
    }
};
}  // namespace ba
