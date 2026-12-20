// One Device's exclusive acoustic measurement. The synth renders a mono clip
// offline. Play it once per output, keeping one continuous input sample clock.
// Control owns the devices. Callbacks touch no files and never wait.
#pragma once
#include "common.h"
#include "recorder.h"
#include "../../analysis/response.h"
#include <future>
#include <array>
#include <fstream>
#include <thread>
#include <vector>

namespace ba {
class LocalMeasurement {
    Recorder mic_;
    std::future<json> analysis_;
    uint64_t first_ = 0;
    unsigned count_ = 0, stride_ms_ = 0;
    // Read one time window at a time. Neither the engine control thread nor
    // the real-time callbacks perform FFTs or wait for the full recording.
    static json analyse(Recorder::Result r, unsigned inputs, uint64_t first, unsigned count, unsigned stride) {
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
                for (const auto &b : acoustic::bands(response.impulse, response.direct, r.rate, 20, 20000))
                    bands.push_back({{"hz", b.hz}, {"db", b.db}});
                pairs.push_back({{"slot", i + 1}, {"input_channel", ch + 1}, {"onset_frame", onset},
                                 {"arrival_ms", (onset / r.rate - expected) * 1000}, {"ir_snr_db", response.snr},
                                 {"strongest_after_ms", echo * 1000.0 / r.rate}, {"bands", bands}});
            }
        }
        return {{"pairs", pairs}};
    }
    std::vector<float> clip_;
    uint32_t inputs_ = 0, outputs_ = 0, input_rate_ = 0, output_rate_ = 0;
    std::atomic<bool> armed_{false}, hearing_{false};
    // A borrowed output keeps running after the sweep. Only the control
    // thread waits for the last render to finish before releasing the clip.
    std::atomic<bool> rendering_{false};
    bool owns_output_ = false;
    uint64_t position_ = 0, expected_ = 0;
    std::array<uint64_t, Channels> starts_{};
    bool gap_ = false;
    uint64_t scheduled_ = 0, stride_ = 0;
    std::atomic<bool> capturing_{false};

   public:
    static constexpr int Slot = MeasurementSlot;  // never routed to a Sender
    std::atomic<bool> open{false};

    json start(Shell &shell, uint32_t running_rate) {
        if (analysis_.valid() && analysis_.wait_for(std::chrono::seconds(0)) != std::future_status::ready)
            fail("calibration analysis still running");
        owns_output_ = !running_rate;
        try {
            input_rate_ = shell.start_capture(Slot, "mic");
            output_rate_ = running_rate ? running_rate : shell.start_output();
            // On iOS the active audio session determines the route.
            inputs_ = shell.device_channels(true);
            outputs_ = shell.device_channels(false);
            if (!inputs_ || !outputs_ || inputs_ > Channels || outputs_ > Channels)
                fail("local calibration requires mono or stereo hardware");
            if ((input_rate_ != 44100 && input_rate_ != 48000) || (output_rate_ != 44100 && output_rate_ != 48000))
                fail("local calibration requires 44100 or 48000 Hz");
        } catch (...) {
            if (owns_output_) shell.stop_output();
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
        scheduled_ = c.value("start_host_ns", uint64_t(0));
        if (scheduled_) {
            first_ = c.at("first_host_ns");
            count_ = c.at("count");
            stride_ms_ = c.at("stride_ms");
            if (!count_ || count_ > 16 || ms != 4000 || stride_ms_ < 1000 || stride_ms_ > 5000) fail("invalid sweep schedule");
            stride_ = uint64_t(stride_ms_) * output_rate_ / 1000;
            clip_ = signals::sweep(20, 20000, ms, output_rate_);
        } else {
            clip_.resize(uint64_t(ms) * output_rate_ / 1000);
            std::ifstream file(c.at("clip").get<std::string>(), std::ios::binary);
            if (!file.read(reinterpret_cast<char *>(clip_.data()), clip_.size() * sizeof(float)) || file.peek() != EOF)
                fail("incomplete local clip");
        }
        starts_.fill(0);
        position_ = expected_ = 0;
        gap_ = false;
        hearing_ = false;
        if (!mic_.start(c.at("path"), inputs_)) fail("cannot start local recording");
        armed_ = true;
        return {{"duration_ms", outputs_ * (ms + 1000)}};
    }

    void capture(const float *in, uint32_t frames, uint64_t host) {
        capturing_ = true;
        if (armed_.load() && frames) {
            mic_.push(in, frames, host, -1, input_rate_);
            hearing_.store(true);
        }
        capturing_ = false;
    }

    // The engine has already zeroed both channels. Leave half a second on
    // either side of each sweep. Timestamp its first frame on the host clock.
    bool render(float *out, uint32_t frames, uint64_t host) {
        if (!open.load()) return false;
        rendering_ = true;
        if (armed_.load() && hearing_.load()) render_sweep(out, frames, host);
        rendering_ = false;
        return true;
    }

    void render_sweep(float *out, uint32_t frames, uint64_t host) {
        if (expected_ && std::abs(int64_t(host) - int64_t(expected_)) > 2000000) gap_ = true;
        expected_ = host + uint64_t(frames) * 1000000000 / output_rate_;
        if (scheduled_) {
            // Anchor every channel to the same hardware clock, including
            // overlapping tails. Never move a missed sweep into a later slot.
            // Use host time only to find the first frame. Callback jitter
            // must not skip or duplicate samples within a sweep.
            const int64_t first = position_ ? int64_t(position_) :
                std::llround((int64_t(host) - int64_t(scheduled_)) * 1e-9 * output_rate_);
            for (unsigned ch = 0; ch < outputs_; ++ch) {
                const int64_t offset = first - int64_t(ch * stride_);
                for (int64_t i = std::max<int64_t>(0, -offset); i < frames && offset + i < int64_t(clip_.size()); ++i) {
                    if (offset + i == 0) starts_[ch] = host + i * 1000000000 / output_rate_;
                    out[i * Channels + ch] = clip_[offset + i];
                }
            }
            position_ = std::max<int64_t>(0, first + frames);
            return;
        }
        const uint64_t slot = clip_.size() + output_rate_;
        for (uint32_t i = 0; i < frames; ++i, ++position_) {
            const uint64_t channel = position_ / slot, frame = position_ % slot;
            if (channel >= outputs_ || frame < output_rate_ / 2) continue;
            const size_t k = frame - output_rate_ / 2;
            if (!k) starts_[channel] = host + uint64_t(i) * 1000000000 / output_rate_;
            if (k < clip_.size()) out[i * Channels + channel] = clip_[k];
        }
    }

    json stop(Shell &shell) {
        if (!open) return json::object();
        armed_ = false;
        if (owns_output_) shell.stop_output();
        shell.stop_capture(Slot);
        open = false;
        while (rendering_.load() || capturing_.load()) std::this_thread::yield();
        const auto r = mic_.stop();
        const uint64_t end = scheduled_ ? (outputs_ - 1) * stride_ + clip_.size() : outputs_ * (clip_.size() + output_rate_) - output_rate_ / 2;
        clip_.clear();
        if (!r.frames || position_ < end || std::find(starts_.begin(), starts_.begin() + outputs_, 0) != starts_.begin() + outputs_)
            fail("missing microphone or speaker callbacks");
        if (gap_ || r.dropped_frames || r.discontinuities || r.rate_changed)
            fail("interrupted local measurement");
        if (scheduled_) analysis_ = std::async(std::launch::async, analyse, r, inputs_, first_, count_, stride_ms_);
        return {{"first_host_ns", r.first_host_ns}, {"frames", r.frames}, {"clipped", r.clipped},
                {"output_host_ns", std::vector<uint64_t>(starts_.begin(), starts_.begin() + outputs_)}};
    }
    json result() {
        if (!analysis_.valid()) fail("no calibration analysis");
        if (analysis_.wait_for(std::chrono::seconds(0)) != std::future_status::ready) return {{"pending", true}};
        return analysis_.get();
    }
};
}  // namespace ba
