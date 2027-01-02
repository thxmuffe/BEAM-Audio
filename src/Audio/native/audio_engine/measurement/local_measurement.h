// One Device's acoustic measurement. On its own, the synth renders a mono clip
// offline, played once per output. In a Session round every output plays the
// round's sound at its start in the plan: the sweep, or over music the solfeggio run. Keeps one continuous input sample
// clock. It owns the output, unless the round measures over music.
// Control owns the devices. Callbacks touch no files and never wait.
#pragma once
#include "../engine/common.h"
#include "../microphone/measurement_input.h"
#include "../analysis/measurement_analysis.h"
#include <future>
#include <array>
#include <cstdio>
#include <fstream>
#include <thread>
#include <vector>

namespace ba {
class LocalMeasurement {
    std::vector<std::unique_ptr<MeasurementInput>> inputs_list_;
    static bool measurement_rate(uint32_t rate) { return rate >= 44100 && rate <= 192000; }
    std::future<json> analysis_;
    // The round: its first start, when each slot starts (ms after that, and
    // when the last one ends), and which slot is this Device's first.
    std::atomic<uint64_t> first_{0}, sounding_until_{0};
    // Over music: while other sound makes room for this Device's own runs.
    std::atomic<uint64_t> duck_from_{0}, duck_until_{0};
    std::vector<unsigned> starts_ms_;
    std::vector<float> gains_, advances_;  // per channel; set before armed_
    size_t own_ = 0;
    std::atomic<bool> over_music_{false};
    size_t falls_from_ = SIZE_MAX;  // the first slot of a round that plays its sound backwards
    // One output device: the running output (group 0) or, in a Session
    // round, another output device opened for it. Each keeps its own sample
    // clock; its channels are numbered after the groups before it.
    struct Group {
        unsigned base = 0, channels = 0;
        uint32_t rate = 0;
        uint64_t position = 0, expected = 0;
        bool running = false;  // the scheduled runs, whose next frame is next
        int64_t next = 0;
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
    // A switching adapter's second group follows one silent slot.
    bool switches_ = false;
    unsigned switch_after_ = 0;
    std::atomic<unsigned> active_{0};  // the group the running output plays
    uint64_t quiet_from_ = 0, quiet_to_ = 0;  // capture; the silent slot
    // When this channel starts, in frames after the Device's first one.
    int64_t start_of(unsigned channel, uint32_t rate) const {
        const size_t slot = own_ + channel + (switch_after_ && channel >= switch_after_ ? 1 : 0);
        const float advance = channel < advances_.size() ? advances_[channel] : 0;
        return int64_t(starts_ms_[slot] - starts_ms_[own_]) * rate / 1000 - std::llround(advance * 1e-3 * rate);
    }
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

    // all: a Session round, which plays every output the adapter lists.
    // over_music: the running output keeps playing, and the runs are added to it.
    json start(Adapter &adapter, uint32_t running_rate, bool all = false, bool record = true, bool over_music = false) {
        if (all && !adapter.calibration_hardware()) return {{"output_channels", 0}};
        if (analysis_.valid() && analysis_.wait_for(std::chrono::seconds(0)) != std::future_status::ready)
            fail("calibration analysis still running");
        owns_output_ = !running_rate, over_music_ = over_music;
        first_ = sounding_until_ = duck_from_ = duck_until_ = 0;
        group_count_ = 0, outputs_ = 0, onboard_ = 0, bluetooth_ = 0, active_ = 0;
        inputs_list_.clear();
        outputs_info_ = json::array();
        json skipped = json::array();
        try {
            input_rate_ = record ? adapter.start_capture(Slot, CaptureSource::mic) : 0;
            output_rate_ = running_rate ? running_rate : adapter.start_output();
            // On iOS the active audio session determines the route.
            inputs_ = record ? adapter.capture_channels(Slot) : 0;
            const uint32_t main = adapter.device_channels(false);
            if ((record && !inputs_) || !main || inputs_ > Channels || main > Channels)
                fail("local calibration requires mono or stereo hardware");
            if ((record && !measurement_rate(input_rate_)) || !measurement_rate(output_rate_))
                fail("calibration requires a sample rate between 44100 and 192000 Hz");
            if (record) {
                const auto microphones = adapter.inputs();
                auto input = std::make_unique<MeasurementInput>();
                input->rate = input_rate_, input->channels = inputs_;
                input->name = microphones.empty() ? "Default microphone" : microphones[0];
                inputs_list_.push_back(std::move(input));
                for (size_t i = 1; all && i < microphones.size(); ++i) {
                    const int slot = Slot - int(inputs_list_.size());
                    const uint32_t rate = adapter.start_extra_capture(i, slot);
                    const uint32_t channels = rate ? adapter.capture_channels(slot) : 0;
                    if (!rate) continue;
                    if (!channels || channels > Channels || !measurement_rate(rate)) {
                        adapter.stop_capture(slot);
                        skipped.push_back({{"name", microphones[i]}, {"error", "unsupported microphone format"}});
                        continue;
                    }
                    auto extra = std::make_unique<MeasurementInput>();
                    extra->rate = rate, extra->channels = channels, extra->base = inputs_, extra->name = microphones[i];
                    inputs_ += channels;
                    inputs_list_.push_back(std::move(extra));
                }
            }
            const auto list = adapter.outputs();
            const bool main_onboard = list.empty() || list[0].onboard;
            if (main_onboard) onboard_ |= (1u << main) - 1;
            if (!list.empty() && list[0].bluetooth) bluetooth_ |= (1u << main) - 1;
            if (!list.empty()) outputs_info_.push_back({{"name", list[0].name}, {"channels", main}, {"onboard", main_onboard},
                                                        {"bluetooth", list[0].bluetooth}, {"volume", list[0].volume}, {"id", list[0].id}});
            add_group(main, output_rate_);
            switches_ = adapter.switches_outputs();
            // Switching would take the music along to the other speaker.
            for (size_t i = 1; all && !(over_music && switches_) && i < list.size(); ++i) {
                const unsigned n = std::min<uint32_t>(list[i].channels, Channels);
                if (!n || outputs_ + n > MaxOutputs || group_count_.load() >= (switches_ ? 2u : MaxGroups)) {
                    skipped.push_back({{"name", list[i].name}, {"error", "calibration output capacity reached"}});
                    continue;
                }
                const uint32_t rate = adapter.start_extra_output(i, group_count_.load());
                if (!measurement_rate(rate)) continue;
                if (list[i].onboard) onboard_ |= ((1u << n) - 1) << outputs_;
                if (list[i].bluetooth) bluetooth_ |= ((1u << n) - 1) << outputs_;
                outputs_info_.push_back({{"name", list[i].name}, {"channels", n}, {"onboard", list[i].onboard},
                                         {"bluetooth", list[i].bluetooth}, {"volume", list[i].volume}, {"id", list[i].id}});
                add_group(n, rate);
            }
        } catch (...) {
            adapter.stop_extra_outputs();
            if (owns_output_) adapter.stop_output();
            for (size_t i = 1; i < inputs_list_.size(); ++i) adapter.stop_capture(Slot - int(i));
            if (record) adapter.stop_capture(Slot);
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
        for (const auto &issue : adapter.measurement_issues()) reply["skipped_devices"].push_back(issue);
        if (switches_ && group_count_.load() > 1) reply["switch_after"] = groups_[0].channels;
        reply["device_type"] = adapter.device_type();
        return reply;
    }

    json play(const json &c) {
        if (!open || armed_.load()) fail("local measurement is not ready");
        const int ms = c.value("ms", 0);
        const float gain = c.value("gain", 1.0f);  // of the scheduled runs
        if (!(gain > 0 && gain * signals::Amplitude <= 1)) fail("invalid gain");
        // Per channel of the scheduled runs: how much louder or quieter than
        // the rest, and how much earlier than its slot (to hear an offset).
        gains_ = c.value("gains", std::vector<float>{});
        advances_ = c.value("advances_ms", std::vector<float>{});
        for (float g : gains_)
            if (!(g > 0 && gain * g * signals::Amplitude <= 1)) fail("invalid gain");
        for (float a : advances_)
            if (!(std::abs(a) <= 900)) fail("invalid advance");
        scheduled_ = 0;
        playing_ = std::min<unsigned>(c.value("channels", outputs_), outputs_);
        switch_after_ = c.value("switch_after", 0u);
        if (switch_after_ && (!switches_ || switch_after_ != groups_[0].channels)) fail("invalid output switch");
        active_ = 0, quiet_from_ = quiet_to_ = 0;
        if (c.contains("starts_ms")) {
            starts_ms_ = c.at("starts_ms").get<std::vector<unsigned>>();
            own_ = c.at("own_slot");
            falls_from_ = c.value("falls_from", SIZE_MAX);
            const size_t count = starts_ms_.empty() ? 0 : starts_ms_.size() - 1;
            if (!count || count > 128 || !playing_ || own_ + playing_ + (switch_after_ ? 1 : 0) > count || starts_ms_[0])
                fail("invalid round schedule");
            for (size_t i = 0; i < count; ++i)
                if (starts_ms_[i + 1] < starts_ms_[i] + 200 || starts_ms_[i + 1] > starts_ms_[i] + 5000) fail("invalid round schedule");
            first_ = c.at("first_host_ns").get<uint64_t>();
            scheduled_ = first_ + starts_ms_[own_] * 1000000ull;
            if (switch_after_) {
                // From just before the switch (1.5 s into the silent slot) to the
                // next slot's analysis window, 0.3 s before its run.
                quiet_from_ = first_ + starts_ms_[own_ + switch_after_] * 1000000ull + 1000000000ull;
                quiet_to_ = first_ + starts_ms_[own_ + switch_after_ + 1] * 1000000ull - 300000000ull;
            }
            for (unsigned i = 0; i < group_count_.load(); ++i) {
                Group &g = groups_[i];
                g.clip = signals::round_sound(over_music_.load(), g.rate).samples;
                for (float &sample : g.clip) sample *= gain;
            }
            const uint64_t length = groups_[0].clip.size() * 1000000000ull / groups_[0].rate;
            sounding_until_ = first_ + starts_ms_.back() * 1000000ull + length;
            if (over_music_.load()) {
                // Down over 1 s and then 0.5 s before the first own run; up 0.5 s after the last.
                duck_from_ = scheduled_ - 1500000000ull;
                duck_until_ = first_ + starts_ms_[own_ + playing_ - 1] * 1000000ull + length + 500000000ull;
            }
        } else {
            if (ms < 1 || ms > 60000) fail("invalid clip duration");
            Group &g = groups_[0];
            g.clip.resize(uint64_t(ms) * g.rate / 1000);
            std::ifstream file(c.at("clip").get<std::string>(), std::ios::binary);
            if (!file.read(reinterpret_cast<char *>(g.clip.data()), g.clip.size() * sizeof(float)) || file.peek() != EOF)
                fail("incomplete local clip");
        }
        starts_.fill(0);
        for (Group &g : groups_) g.position = g.expected = 0, g.running = false, g.next = 0, g.gap = false, g.jump_ns = 0, g.jump_frames = 0, g.jump_position = 0;
        hearing_ = inputs_list_.empty();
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

    json stop(Adapter &adapter) {
        if (!open) return json::object();
        armed_ = false;
        adapter.stop_extra_outputs();
        if (owns_output_) adapter.stop_output();
        for (size_t i = 0; i < inputs_list_.size(); ++i) adapter.stop_capture(Slot - int(i));
        open = false;
        while (rendering_.load()) std::this_thread::yield();
        for (const Group &g : groups_)
            while (g.rendering.load()) std::this_thread::yield();
        std::vector<measurement::RecordedInput> recordings;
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
        bool complete = inputs_list_.empty() || !recordings.empty(), gap = false;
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
                if (last > g.base && int64_t(g.position) < start_of(last - 1, g.rate) + int64_t(g.clip.size())) complete = false;
            } else if (!i && g.position < outputs_ * (g.clip.size() + g.rate) - g.rate / 2) {
                complete = false;
            }
        }
        for (Group &g : groups_) g.clip.clear();
        // The knobs as the sweeps played: a round may set them after it opened.
        for (const auto &now : adapter.outputs())
            for (auto &output : outputs_info_)
                if (output["name"] == now.name) output["volume"] = now.volume;
        const unsigned played = scheduled_ ? playing_ : outputs_;
        if (!complete || std::find(starts_.begin(), starts_.begin() + played, 0) != starts_.begin() + played)
            fail("missing microphone or speaker callbacks");
        if (gap) fail("interrupted local measurement: the speaker's timing jumped" + jump);
        if (inputs_list_.empty()) return {{"outputs", outputs_info_}, {"clipped", 0}};
        const auto &r = recordings.front().recording;
        if (scheduled_) analysis_ = std::async(std::launch::async, measurement::analyse_inputs, recordings, first_.load(), starts_ms_, over_music_.load(), falls_from_);
        return {{"first_host_ns", r.first_host_ns}, {"frames", r.frames}, {"clipped", clipped}, {"input_errors", input_errors},
                {"outputs", outputs_info_}, {"output_host_ns", std::vector<uint64_t>(starts_.begin(), starts_.begin() + played)}};
    }

    // Plays with the Sessions' own sound instead of in its place.
    bool over_music() const { return open.load() && over_music_.load(); }
    uint32_t output_rate() const { return output_rate_; }
    // A microphone on air is silent while the runs sound: its listeners would
    // play them again, a response time later, and be measured by that.
    bool mutes(uint64_t host, bool microphone) const {
        if (!open.load()) return false;
        return !over_music_.load() || (microphone && host >= first_.load() && host < sounding_until_.load());
    }

    bool ducks(uint64_t host) const { return open.load() && host >= duck_from_.load() && host < duck_until_.load(); }

    // The engine has zeroed both channels, or mixed the music. Leave half a second on
    // either side of each local clip. Timestamp its first frame on the host clock.
    bool render(float *out, uint32_t frames, uint64_t host) {
        if (!open.load()) return false;
        rendering_ = true;
        if (armed_.load() && hearing_.load()) render_group(groups_[active_.load()], out, frames, host);
        rendering_ = false;
        return true;
    }
    // A switching adapter: the running output moves to the second group's
    // route during the silent slot.
    json switch_output(Adapter &adapter) {
        if (!open || !armed_.load() || !switch_after_ || active_.load()) fail("no output to switch to");
        adapter.switch_output(1);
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
            const int64_t first = g.running ? g.next :
                std::llround((int64_t(host) - int64_t(scheduled_)) * 1e-9 * g.rate);
            for (unsigned c = 0; c < g.channels; ++c) {
                const unsigned ch = g.base + c;
                if (ch >= playing_) continue;
                const int64_t offset = first - start_of(ch, g.rate), size = int64_t(g.clip.size());
                const bool falls = own_ + ch + (switch_after_ && ch >= switch_after_) >= falls_from_;
                for (int64_t i = std::max<int64_t>(0, -offset); i < frames && offset + i < size; ++i) {
                    if (offset + i == 0) starts_[ch] = host + i * 1000000000 / g.rate;
                    const float level = ch < gains_.size() ? gains_[ch] : 1.0f;
                    out[i * Channels + c] += level * g.clip[falls ? size - 1 - offset - i : offset + i];
                }
            }
            // An advanced run can begin before this Device's own slot does.
            g.next = first + frames, g.running = g.next > -int64_t(g.rate);
            g.position = std::max<int64_t>(0, g.next);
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
