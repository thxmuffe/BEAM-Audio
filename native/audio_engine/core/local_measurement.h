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
    // One output device: the running output (group 0) or, in a Session
    // round, another output device opened for it. Each keeps its own sample
    // clock; its channels are numbered after the groups before it.
    struct Group {
        unsigned base = 0, channels = 0;
        uint32_t rate = 0;
        uint64_t stride = 0, position = 0, expected = 0;
        std::vector<float> clip;
        bool gap = false;
        std::atomic<bool> rendering{false};
    };
    static constexpr unsigned MaxOutputs = 8, MaxGroups = 4;
    std::array<Group, MaxGroups> groups_;
    std::atomic<unsigned> group_count_{0};
    uint32_t inputs_ = 0, outputs_ = 0, input_rate_ = 0, output_rate_ = 0;
    unsigned playing_ = 0;  // outputs this Device plays in the schedule
    // A switching shell's second group follows one silent slot.
    bool switches_ = false;
    unsigned switch_after_ = 0;
    std::atomic<unsigned> active_{0};  // the group the running output plays
    uint64_t next_host_ = 0, quiet_from_ = 0, quiet_to_ = 0;  // capture; the silent slot
    unsigned slot_of(unsigned channel) const { return channel + (switch_after_ && channel >= switch_after_ ? 1 : 0); }
    uint32_t onboard_ = 0;  // bit per output: next to this Device's microphone
    json outputs_info_ = json::array();
    std::atomic<bool> armed_{false}, hearing_{false};
    // A borrowed output keeps running after the sweep. Only the control
    // thread waits for the last render to finish before releasing the clip.
    std::atomic<bool> rendering_{false};
    bool owns_output_ = false;
    std::array<uint64_t, MaxOutputs> starts_{};
    uint64_t scheduled_ = 0;
    std::atomic<bool> capturing_{false};

    void add_group(unsigned channels, uint32_t rate) {
        Group &g = groups_[group_count_.load()];
        g.base = outputs_, g.channels = channels, g.rate = rate;
        outputs_ += channels;
        group_count_.store(group_count_.load() + 1);
    }

   public:
    static constexpr int Slot = MeasurementSlot;  // never routed to a Sender
    std::atomic<bool> open{false};

    // all: a Session round, which plays every output the shell lists.
    json start(Shell &shell, uint32_t running_rate, bool all = false) {
        if (analysis_.valid() && analysis_.wait_for(std::chrono::seconds(0)) != std::future_status::ready)
            fail("calibration analysis still running");
        owns_output_ = !running_rate;
        group_count_ = 0, outputs_ = 0, onboard_ = 0, active_ = 0;
        outputs_info_ = json::array();
        try {
            input_rate_ = shell.start_capture(Slot, "mic");
            output_rate_ = running_rate ? running_rate : shell.start_output();
            // On iOS the active audio session determines the route.
            inputs_ = shell.device_channels(true);
            const uint32_t main = shell.device_channels(false);
            if (!inputs_ || !main || inputs_ > Channels || main > Channels)
                fail("local calibration requires mono or stereo hardware");
            if ((input_rate_ != 44100 && input_rate_ != 48000) || (output_rate_ != 44100 && output_rate_ != 48000))
                fail("local calibration requires 44100 or 48000 Hz");
            const auto list = shell.outputs();
            const bool main_onboard = list.empty() || list[0].onboard;
            if (main_onboard) onboard_ |= (1u << main) - 1;
            if (!list.empty()) outputs_info_.push_back({{"name", list[0].name}, {"channels", main}, {"onboard", main_onboard}});
            add_group(main, output_rate_);
            switches_ = shell.switches_outputs();
            for (size_t i = 1; all && i < list.size() && group_count_.load() < (switches_ ? 2u : MaxGroups); ++i) {
                const unsigned n = std::min<uint32_t>(list[i].channels, Channels);
                if (!n || outputs_ + n > MaxOutputs) continue;
                const uint32_t rate = shell.start_extra_output(i, group_count_.load());
                if (rate != 44100 && rate != 48000) continue;
                if (list[i].onboard) onboard_ |= ((1u << n) - 1) << outputs_;
                outputs_info_.push_back({{"name", list[i].name}, {"channels", n}, {"onboard", list[i].onboard}});
                add_group(n, rate);
            }
        } catch (...) {
            shell.stop_extra_outputs();
            if (owns_output_) shell.stop_output();
            shell.stop_capture(Slot);
            throw;
        }
        open = true;
        json reply = {{"input_channels", inputs_}, {"output_channels", outputs_}, {"input_rate", input_rate_},
                      {"output_rate", output_rate_}, {"onboard", onboard_}};
        if (!outputs_info_.empty()) reply["outputs"] = outputs_info_;
        if (switches_ && group_count_.load() > 1) reply["switch_after"] = groups_[0].channels;
        reply["reach_mm"] = shell.onboard_reach_mm();
        return reply;
    }

    json play(const json &c) {
        if (!open || armed_.load()) fail("local measurement is not ready");
        const int ms = c.at("ms");
        if (ms < 1 || ms > 60000) fail("invalid clip duration");
        scheduled_ = c.value("start_host_ns", uint64_t(0));
        playing_ = std::min<unsigned>(c.value("channels", outputs_), outputs_);
        switch_after_ = c.value("switch_after", 0u);
        if (switch_after_ && (!switches_ || switch_after_ != groups_[0].channels)) fail("invalid output switch");
        active_ = 0, next_host_ = quiet_from_ = quiet_to_ = 0;
        if (switch_after_) {
            // From just before the switch (1.5 s into the silent slot) to the
            // next slot's analysis window, 0.3 s before its sweep.
            const uint64_t stride = uint64_t(c.at("stride_ms").get<unsigned>()) * 1000000ull;
            const uint64_t slot = c.at("start_host_ns").get<uint64_t>() + switch_after_ * stride;
            quiet_from_ = slot + 1000000000ull, quiet_to_ = slot + stride - 300000000ull;
        }
        if (scheduled_) {
            first_ = c.at("first_host_ns");
            count_ = c.at("count");
            stride_ms_ = c.at("stride_ms");
            if (!count_ || count_ > 16 || ms != 4000 || stride_ms_ < 1000 || stride_ms_ > 5000 || !playing_)
                fail("invalid sweep schedule");
            for (unsigned i = 0; i < group_count_.load(); ++i) {
                Group &g = groups_[i];
                g.stride = uint64_t(stride_ms_) * g.rate / 1000;
                g.clip = signals::sweep(20, 20000, ms, g.rate);
            }
        } else {
            Group &g = groups_[0];
            g.clip.resize(uint64_t(ms) * g.rate / 1000);
            std::ifstream file(c.at("clip").get<std::string>(), std::ios::binary);
            if (!file.read(reinterpret_cast<char *>(g.clip.data()), g.clip.size() * sizeof(float)) || file.peek() != EOF)
                fail("incomplete local clip");
        }
        starts_.fill(0);
        for (Group &g : groups_) g.position = g.expected = 0, g.gap = false;
        hearing_ = false;
        if (!mic_.start(c.at("path"), inputs_)) fail("cannot start local recording");
        armed_ = true;
        return {{"duration_ms", outputs_ * (ms + 1000)}};
    }

    // A switching shell's microphone may stop while the route changes. Inside
    // the silent slot, where nothing plays, the break becomes silence so the
    // recording keeps its time line; anywhere else it is a discontinuity.
    void capture(const float *in, uint32_t frames, uint64_t host) {
        capturing_ = true;
        if (armed_.load() && frames) {
            const uint64_t rate = std::max<uint32_t>(input_rate_, 1);
            if (next_host_ && host > next_host_ + 2000000 && host < quiet_to_ && next_host_ >= quiet_from_) {
                static const std::array<float, 2 * 256> zeros{};
                uint64_t missing = (host - next_host_) * rate / 1000000000ull, at = next_host_;
                while (missing) {
                    const uint32_t n = uint32_t(std::min<uint64_t>(missing, 256));
                    mic_.push(zeros.data(), n, at, -1, input_rate_);
                    at += n * 1000000000ull / rate, missing -= n;
                }
            }
            mic_.push(in, frames, host, -1, input_rate_);
            next_host_ = host + frames * 1000000000ull / rate;
            hearing_.store(true);
        }
        capturing_ = false;
    }

    json stop(Shell &shell) {
        if (!open) return json::object();
        armed_ = false;
        shell.stop_extra_outputs();
        if (owns_output_) shell.stop_output();
        shell.stop_capture(Slot);
        open = false;
        while (rendering_.load() || capturing_.load()) std::this_thread::yield();
        for (const Group &g : groups_)
            while (g.rendering.load()) std::this_thread::yield();
        const auto r = mic_.stop();
        bool complete = r.frames, gap = false;
        for (unsigned i = 0; i < group_count_.load(); ++i) {
            const Group &g = groups_[i];
            gap |= g.gap;
            if (scheduled_) {
                const unsigned last = std::min(g.base + g.channels, playing_);
                if (last > g.base && g.position < slot_of(last - 1) * g.stride + g.clip.size()) complete = false;
            } else if (!i && g.position < outputs_ * (g.clip.size() + g.rate) - g.rate / 2) {
                complete = false;
            }
        }
        for (Group &g : groups_) g.clip.clear();
        const unsigned played = scheduled_ ? playing_ : outputs_;
        if (!complete || std::find(starts_.begin(), starts_.begin() + played, 0) != starts_.begin() + played)
            fail("missing microphone or speaker callbacks");
        if (gap) fail("interrupted local measurement: the speaker's timing jumped");
        if (r.dropped_frames) fail("interrupted local measurement: the microphone dropped frames");
        if (r.rate_changed) fail("interrupted local measurement: the microphone's sample rate changed");
        if (r.discontinuities) fail("interrupted local measurement: the microphone stopped outside the silent slot");
        if (scheduled_) analysis_ = std::async(std::launch::async, analyse, r, inputs_, first_, count_, stride_ms_);
        return {{"first_host_ns", r.first_host_ns}, {"frames", r.frames}, {"clipped", r.clipped},
                {"output_host_ns", std::vector<uint64_t>(starts_.begin(), starts_.begin() + played)}};
    }

    // The engine has already zeroed both channels. Leave half a second on
    // either side of each sweep. Timestamp its first frame on the host clock.
    bool render(float *out, uint32_t frames, uint64_t host) {
        if (!open.load()) return false;
        rendering_ = true;
        if (armed_.load() && hearing_.load()) render_group(groups_[active_.load()], out, frames, host);
        rendering_ = false;
        return true;
    }
    // A switching shell: the running output moves to the second group's
    // route during the silent slot.
    json switch_output(Shell &shell) {
        if (!open || !armed_.load() || !switch_after_ || active_.load()) fail("no output to switch to");
        shell.switch_output(1);
        active_ = 1;
        return json::object();
    }
    // An extra output's callback; out is already zeroed.
    void render_extra(unsigned group, float *out, uint32_t frames, uint64_t host) {
        if (!open.load() || !group || group >= group_count_.load()) return;
        Group &g = groups_[group];
        g.rendering = true;
        if (armed_.load() && hearing_.load()) render_group(g, out, frames, host);
        g.rendering = false;
    }

    void render_group(Group &g, float *out, uint32_t frames, uint64_t host) {
        // Only while its sweeps play: a route switch moves the timeline before them.
        if (g.position && g.expected && std::abs(int64_t(host) - int64_t(g.expected)) > 2000000) g.gap = true;
        g.expected = host + uint64_t(frames) * 1000000000 / g.rate;
        if (scheduled_) {
            // Anchor every channel to the same hardware clock, including
            // overlapping tails. Never move a missed sweep into a later slot.
            // Use host time only to find the first frame. Callback jitter
            // must not skip or duplicate samples within a sweep.
            const int64_t first = g.position ? int64_t(g.position) :
                std::llround((int64_t(host) - int64_t(scheduled_)) * 1e-9 * g.rate);
            for (unsigned c = 0; c < g.channels; ++c) {
                const unsigned ch = g.base + c;
                if (ch >= playing_) continue;
                const int64_t offset = first - int64_t(slot_of(ch) * g.stride);
                for (int64_t i = std::max<int64_t>(0, -offset); i < frames && offset + i < int64_t(g.clip.size()); ++i) {
                    if (offset + i == 0) starts_[ch] = host + i * 1000000000 / g.rate;
                    out[i * Channels + c] = g.clip[offset + i];
                }
            }
            g.position = std::max<int64_t>(0, first + frames);
            return;
        }
        const uint64_t slot = g.clip.size() + g.rate;
        for (uint32_t i = 0; i < frames; ++i, ++g.position) {
            const uint64_t channel = g.position / slot, frame = g.position % slot;
            if (channel >= g.channels || frame < g.rate / 2) continue;
            const size_t k = frame - g.rate / 2;
            if (!k) starts_[channel] = host + uint64_t(i) * 1000000000 / g.rate;
            if (k < g.clip.size()) out[i * Channels + channel] = g.clip[k];
        }
    }
    json result() {
        if (!analysis_.valid()) fail("no calibration analysis");
        if (analysis_.wait_for(std::chrono::seconds(0)) != std::future_status::ready) return {{"pending", true}};
        return analysis_.get();
    }
};
}  // namespace ba
