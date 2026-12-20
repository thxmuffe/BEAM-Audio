// One Device's exclusive acoustic measurement. The synth renders a mono clip
// offline. Play it once per output, keeping one continuous input sample clock.
// Control owns the devices. Callbacks touch no files and never wait.
#pragma once
#include "common.h"
#include "recorder.h"
#include "../../analysis/response.h"
#include <future>
#include <array>
#include <cstdio>
#include <fstream>
#include <thread>
#include <vector>

namespace ba {
class LocalMeasurement {
    struct Input {
        Recorder mic;
        uint32_t rate = 0, channels = 0, base = 0;
        std::string name;
        uint64_t next_host = 0;
        std::atomic<bool> hearing{false};
    };
    std::vector<std::unique_ptr<Input>> inputs_list_;
    static bool measurement_rate(uint32_t rate) { return rate >= 44100 && rate <= 192000; }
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
    struct RecordedInput {
        Recorder::Result recording;
        unsigned channels, base;
        std::string name;
    };
    static json analyse_inputs(std::vector<RecordedInput> inputs, uint64_t first, unsigned count, unsigned stride) {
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
    // One output device: the running output (group 0) or, in a Session
    // round, another output device opened for it. Each keeps its own sample
    // clock; its channels are numbered after the groups before it.
    struct Group {
        unsigned base = 0, channels = 0;
        uint32_t rate = 0;
        uint64_t stride = 0, position = 0, expected = 0;
        std::vector<float> clip;
        bool gap = false;
        // The first jump: how far the callback's host time was from where the
        // last one ended, its size, and how far into the sweeps it came.
        int64_t jump_ns = 0;
        uint32_t jump_frames = 0;
        uint64_t jump_position = 0;
        std::atomic<bool> rendering{false};
    };
    static constexpr unsigned MaxOutputs = 16, MaxGroups = 16;
    std::array<Group, MaxGroups> groups_;
    std::atomic<unsigned> group_count_{0};
    uint32_t inputs_ = 0, outputs_ = 0, input_rate_ = 0, output_rate_ = 0;
    unsigned playing_ = 0;  // outputs this Device plays in the schedule
    // A switching shell's second group follows one silent slot.
    bool switches_ = false;
    unsigned switch_after_ = 0;
    std::atomic<unsigned> active_{0};  // the group the running output plays
    uint64_t quiet_from_ = 0, quiet_to_ = 0;  // capture; the silent slot
    unsigned slot_of(unsigned channel) const { return channel + (switch_after_ && channel >= switch_after_ ? 1 : 0); }
    uint32_t onboard_ = 0;  // bit per output: next to this Device's microphone
    uint32_t bluetooth_ = 0;  // bit per output: a Bluetooth speaker
    json outputs_info_ = json::array();
    std::atomic<bool> armed_{false}, hearing_{false};
    // A borrowed output keeps running after the sweep. Only the control
    // thread waits for the last render to finish before releasing the clip.
    std::atomic<bool> rendering_{false};
    bool owns_output_ = false;
    std::array<uint64_t, MaxOutputs> starts_{};
    uint64_t scheduled_ = 0;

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
        group_count_ = 0, outputs_ = 0, onboard_ = 0, bluetooth_ = 0, active_ = 0;
        inputs_list_.clear();
        outputs_info_ = json::array();
        json skipped = json::array();
        try {
            input_rate_ = shell.start_capture(Slot, "mic");
            output_rate_ = running_rate ? running_rate : shell.start_output();
            // On iOS the active audio session determines the route.
            inputs_ = shell.capture_channels(Slot);
            const uint32_t main = shell.device_channels(false);
            if (!inputs_ || !main || inputs_ > Channels || main > Channels)
                fail("local calibration requires mono or stereo hardware");
            if (!measurement_rate(input_rate_) || !measurement_rate(output_rate_))
                fail("calibration requires a sample rate between 44100 and 192000 Hz");
            const auto microphones = shell.inputs();
            auto input = std::make_unique<Input>();
            input->rate = input_rate_, input->channels = inputs_;
            input->name = microphones.empty() ? "Default microphone" : microphones[0];
            inputs_list_.push_back(std::move(input));
            for (size_t i = 1; all && i < microphones.size(); ++i) {
                const int slot = Slot - int(inputs_list_.size());
                const uint32_t rate = shell.start_extra_capture(i, slot);
                const uint32_t channels = rate ? shell.capture_channels(slot) : 0;
                if (!rate) continue;
                if (!channels || channels > Channels || !measurement_rate(rate)) {
                    shell.stop_capture(slot);
                    skipped.push_back({{"name", microphones[i]}, {"error", "unsupported microphone format"}});
                    continue;
                }
                auto extra = std::make_unique<Input>();
                extra->rate = rate, extra->channels = channels, extra->base = inputs_, extra->name = microphones[i];
                inputs_ += channels;
                inputs_list_.push_back(std::move(extra));
            }
            const auto list = shell.outputs();
            const bool main_onboard = list.empty() || list[0].onboard;
            if (main_onboard) onboard_ |= (1u << main) - 1;
            if (!list.empty() && list[0].bluetooth) bluetooth_ |= (1u << main) - 1;
            if (!list.empty()) outputs_info_.push_back({{"name", list[0].name}, {"channels", main}, {"onboard", main_onboard},
                                                        {"bluetooth", list[0].bluetooth}});
            add_group(main, output_rate_);
            switches_ = shell.switches_outputs();
            for (size_t i = 1; all && i < list.size(); ++i) {
                const unsigned n = std::min<uint32_t>(list[i].channels, Channels);
                if (!n || outputs_ + n > MaxOutputs || group_count_.load() >= (switches_ ? 2u : MaxGroups)) {
                    skipped.push_back({{"name", list[i].name}, {"error", "calibration output capacity reached"}});
                    continue;
                }
                const uint32_t rate = shell.start_extra_output(i, group_count_.load());
                if (!measurement_rate(rate)) continue;
                if (list[i].onboard) onboard_ |= ((1u << n) - 1) << outputs_;
                if (list[i].bluetooth) bluetooth_ |= ((1u << n) - 1) << outputs_;
                outputs_info_.push_back({{"name", list[i].name}, {"channels", n}, {"onboard", list[i].onboard},
                                         {"bluetooth", list[i].bluetooth}});
                add_group(n, rate);
            }
        } catch (...) {
            shell.stop_extra_outputs();
            if (owns_output_) shell.stop_output();
            for (size_t i = 1; i < inputs_list_.size(); ++i) shell.stop_capture(Slot - int(i));
            shell.stop_capture(Slot);
            throw;
        }
        open = true;
        json reply = {{"input_channels", inputs_}, {"output_channels", outputs_}, {"input_rate", input_rate_},
                      {"output_rate", output_rate_}, {"onboard", onboard_},
                      {"bluetooth", bluetooth_}};
        if (!outputs_info_.empty()) reply["outputs"] = outputs_info_;
        reply["inputs"] = json::array();
        for (const auto &input : inputs_list_)
            reply["inputs"].push_back({{"name", input->name}, {"channels", input->channels},
                                       {"first_channel", input->base + 1}, {"rate", input->rate}});
        reply["skipped_devices"] = skipped;
        for (const auto &issue : shell.measurement_issues()) reply["skipped_devices"].push_back(issue);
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
        active_ = 0, quiet_from_ = quiet_to_ = 0;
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
            if (!count_ || count_ > 128 || ms != 4000 || stride_ms_ < 1000 || stride_ms_ > 5000 || !playing_)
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
        for (Group &g : groups_) g.position = g.expected = 0, g.gap = false, g.jump_ns = 0, g.jump_frames = 0, g.jump_position = 0;
        hearing_ = false;
        const std::string path = c.at("path");
        for (size_t i = 0; i < inputs_list_.size(); ++i) {
            auto &input = *inputs_list_[i];
            input.hearing = false;
            input.next_host = 0;
            if (!input.mic.start(i ? path + ".input-" + std::to_string(i + 1) + ".wav" : path, input.channels)) {
                for (auto &started : inputs_list_) started->mic.stop();
                fail("cannot start local recording");
            }
        }
        armed_ = true;
        return {{"duration_ms", outputs_ * (ms + 1000)}};
    }

    // A route switch may interrupt each microphone only inside the silent slot.
    void capture(const float *in, uint32_t frames, uint64_t host, unsigned group = 0) {
        if (!open.load() || !armed_.load() || group >= inputs_list_.size()) return;
        auto &input = *inputs_list_[group];
        if (frames) {
            const uint64_t rate = std::max(input.rate, 1u);
            if (input.next_host && host > input.next_host + 2000000 && host < quiet_to_ && input.next_host >= quiet_from_) {
                static const std::array<float, 512> zeros{};
                uint64_t missing = (host - input.next_host) * rate / 1000000000ull, at = input.next_host;
                while (missing) {
                    const uint32_t n = uint32_t(std::min<uint64_t>(missing, 256));
                    input.mic.push(zeros.data(), n, at, -1, input.rate);
                    at += n * 1000000000ull / rate, missing -= n;
                }
            }
            input.mic.push(in, frames, host, -1, input.rate);
            input.next_host = host + frames * 1000000000ull / rate;
            input.hearing = true;
            hearing_.store(true);
        }
    }

    json stop(Shell &shell) {
        if (!open) return json::object();
        armed_ = false;
        shell.stop_extra_outputs();
        if (owns_output_) shell.stop_output();
        for (size_t i = 0; i < inputs_list_.size(); ++i) shell.stop_capture(Slot - int(i));
        open = false;
        while (rendering_.load()) std::this_thread::yield();
        for (const Group &g : groups_)
            while (g.rendering.load()) std::this_thread::yield();
        std::vector<RecordedInput> recordings;
        json input_errors = json::array();
        uint64_t clipped = 0;
        for (auto &input : inputs_list_) {
            const auto r = input->mic.stop();
            clipped += r.clipped;
            if (r.frames && !r.dropped_frames && !r.discontinuities && !r.rate_changed)
                recordings.push_back({r, input->channels, input->base, input->name});
            else {
                const char *reason = !r.frames ? "missing microphone callbacks" :
                    r.dropped_frames ? "the microphone dropped frames" :
                    r.rate_changed ? "the microphone's sample rate changed" :
                    "the microphone stopped outside the silent slot";
                input_errors.push_back({{"name", input->name}, {"error", reason}});
            }
        }
        bool complete = !recordings.empty(), gap = false;
        std::string jump;
        for (unsigned i = 0; i < group_count_.load(); ++i) {
            const Group &g = groups_[i];
            if (g.gap && !gap) {
                char text[200];
                std::snprintf(text, sizeof text, " by %.1f ms on output group %u (channels %u-%u), %u frames at %u Hz, %.2f s into its sweeps",
                              g.jump_ns / 1e6, i + 1, g.base + 1, g.base + g.channels, g.jump_frames, g.rate,
                              g.rate ? double(g.jump_position) / g.rate : 0.0);
                jump = text;
            }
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
        if (gap) fail("interrupted local measurement: the speaker's timing jumped" + jump);
        const auto &r = recordings.front().recording;
        if (scheduled_) analysis_ = std::async(std::launch::async, analyse_inputs, recordings, first_, count_, stride_ms_);
        return {{"first_host_ns", r.first_host_ns}, {"frames", r.frames}, {"clipped", clipped}, {"input_errors", input_errors},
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
        // The silent slot's route switch moves the output timeline: allowed there,
        // as the microphone's break is (iOS restarts the unit's clock at 8.5 s).
        const bool quiet = host >= quiet_from_ && host < quiet_to_;
        if (g.position && g.expected && !g.gap && !quiet && std::abs(int64_t(host) - int64_t(g.expected)) > 2000000) {
            g.gap = true;
            g.jump_ns = int64_t(host) - int64_t(g.expected), g.jump_frames = frames, g.jump_position = g.position;
        }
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
