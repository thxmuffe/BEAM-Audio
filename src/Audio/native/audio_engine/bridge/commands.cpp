#include "../engine/device.h"
#include "../engine/session.h"
#include <cstdlib>
#include <fstream>

namespace ba {
json Device::command(uint64_t context, const json &c) {
    const std::string op = c.at("op");
    if (op == "choose_output") {  // the Device's, not one Session's
        io.adapter.choose_output(c.at("output").get<std::string>());
        json reply = {{"default", io.adapter.default_output()}};
        // Where it plays now, for that output's correction. A round moves
        // between outputs by itself: tell afterwards.
        if (!follow_output()) return reply;
        if (const auto list = io.adapter.outputs(); !list.empty())
            reply["output"] = list[0].id, reply["output_name"] = list[0].name;
        return reply;
    }
    auto &slot = session_slot(context, op == "hello", (op == "local_open" || op == "speaker_open") && !c.value("over_music", false));
    if (op == "close_context") {
        close(slot);
        return json::object();
    }
    json reply = slot.load()->command(c);
    // The output may have changed during the round, which kept it: choose again.
    if (op == "local_stop") outputs_changed();
    return reply;
}

// Each area answers its own ops; an op no area knows is an error. A
// measurement owns the output, so no stream may start while one runs, unless
// it plays over the music.
json Engine::command(const json &c) {
    const std::string op = c.at("op");
    for (auto area : {&Engine::clock_command, &Engine::measurement_command}) {
        json reply = (this->*area)(op, c);
        if (!reply.is_discarded()) return reply;
    }
    if (measurement.open && (op == "record_start" || (!measurement.over_music() && (op == "start_speaker" || op == "start_capture"))))
        fail("local measurement in progress");
    for (auto area : {&Engine::stream_command, &Engine::diagnostics_command}) {
        json reply = (this->*area)(op, c);
        if (!reply.is_discarded()) return reply;
    }
    fail("unknown op " + op);
}

// The engine itself and its clock: setup, the Session clock map, the output correction.
json Engine::clock_command(const std::string &op, const json &c) {
    if (op == "recovery_config") {
        const double fraction = c.at("fraction");
        if (!std::isfinite(fraction) || fraction < 0 || fraction > 1) fail("secondary-switch-fraction must be >= 0 and <= 1");
        recovery_fraction = fraction;
        const int batch = c.value("packet_batch_ms", 20);
        if (batch < 0 || batch > 1000) fail("audio_packet_batch_ms must be 0–1000");
        on_packet_thread([&] {
            packet_wait_experiment.store(c.value("packet_wait_experiment", false));
            packet_batch_ms = batch;
        });
        return {{"fraction", fraction}, {"packet_wait_experiment", packet_wait_experiment.load()}, {"packet_batch_ms", batch}};
    }
    if (op == "hello") return {{"version", 1}, {"codec", "flac"}, {"block_frames", Block}, {"bits", Bits}, {"output_backend", adapter.output_backend()}, {"engine_host", adapter.host()}};
    if (op == "clock") {
        const uint64_t now = host_now_ns();
        int64_t session = 0;
        const bool mapped = clock.map(now, session);
        return {{"internal_ns", now}, {"session_ns", mapped ? json(session) : json(nullptr)}};
    }
    if (op == "test_clock_shift") {
        // Fault injection for tests; refused unless the engine was started with it.
        if (!std::getenv("BA_ENGINE_TEST_HOOKS")) fail("test hooks are not enabled");
        clock.shift(c.at("ns").get<int64_t>());
        return json::object();
    }
    if (op == "output_correction") {
        const int64_t ns = c.at("ns").get<int64_t>();
        if (ns < -1000000000 || ns > 1000000000) fail("output correction must be within 1 s");
        output_correction_ns.store(ns, std::memory_order_relaxed);
        return {{"ns", ns}};
    }
    if (op == "session_alignment") {
        const int64_t ns = c.at("ns").get<int64_t>();
        if (ns < -1500000000 || ns > 1500000000) fail("invalid Session alignment");
        alignment_ns.store(ns, std::memory_order_relaxed);
        return {{"ns", ns}};
    }
    if (op == "session_volume") {
        const float volume = c.at("volume").get<float>();
        if (!(volume >= -1 && volume <= 1)) fail("invalid Session volume");
        session_volume.store(volume);  // heard from the next reports
        return {{"volume", volume}};
    }
    if (op == "clock_map") {
        clock.update(c.at("internal_ns").get<int64_t>(), c.at("session_ns").get<int64_t>(), c.at("correction_ppm").get<double>(),
                     c.value("step", false));
        return {{"revision", c.at("revision")}};
    }
    return json(json::value_t::discarded);  // not this area's
}

// One local measurement (ba_local_calibration): one sound per output, one recording.
json Engine::measurement_command(const std::string &op, const json &c) {
    if (op == "local_open" || op == "speaker_open") {
        const bool over_music = c.value("over_music", false);
        if (measurement.open || (recorder.recording() && !over_music)) fail("another measurement or recording is active");
        // The Session's own output, so that streams may come and go meanwhile.
        if (over_music && !out_rate.load()) open_output();
        try {
            close_extras();
            return measurement.start(adapter, out_rate.load(), c.value("all_outputs", false), op != "speaker_open", over_music);
        } catch (...) {
            close_unused_output();
            throw;
        }
    }
    if (op == "audio_devices") {
        json outputs = json::array();
        const auto inputs = adapter.inputs();
        for (const auto &output : adapter.outputs())
            outputs.push_back({{"name", output.name}, {"channels", output.channels}, {"onboard", output.onboard},
                               {"bluetooth", output.bluetooth}, {"hdmi", output.hdmi}, {"id", output.id},
                               {"volume", output.volume}, {"latency_ms", output.latency_ms}});
        json microphones = json::array();
        for (const auto &input : adapter.microphones())
            microphones.push_back({{"name", input.name}, {"channels", input.channels}, {"id", input.id},
                                   {"volume", input.volume}, {"latency_ms", input.latency_ms}});
        return {{"inputs", inputs}, {"microphones", microphones}, {"outputs", outputs}, {"backend", adapter.output_backend()}};
    }
    if (op == "output_volume") return {{"volume", adapter.set_output_volume(std::clamp(c.at("volume").get<float>(), 0.f, 1.f))}};
    // For ms from now. extend: only if it is silent already, as a round's plan
    // tells how long its sweeps last, and other rounds' plans look the same.
    if (op == "hush") {
        const uint64_t now = host_now_ns(), held = hush_until_ns.load();
        if (!c.value("extend", false) || held > now) hush_until_ns = std::max(held, now + c.at("ms").get<uint64_t>() * 1000000);
        return json::object();
    }
    // Timed turns from Session times; they replace any earlier ones.
    if (op == "turns") {
        const uint64_t now = host_now_ns();
        int64_t session = 0;
        // As the programme is timed: what this output adds is taken off.
        if (!clock.map(uint64_t(int64_t(now) + playback_correction()), session)) fail("the audio clock has no Session time yet");
        const auto gain = [](float db) { return std::pow(10.f, std::clamp(db, -80.f, 0.f) / 20.f); };
        std::vector<Turn> set;
        for (const auto &t : c.at("turns")) {
            const int64_t wait = t.at("start_ns").get<int64_t>() - session;
            const uint64_t ms = std::min<uint64_t>(t.at("ms").get<uint64_t>(), 30000);
            if (wait + static_cast<int64_t>(ms) * 1000000 <= 0) continue;
            Turn turn;
            turn.from_ns = now + static_cast<uint64_t>(std::max<int64_t>(wait, 0));
            turn.until_ns = turn.from_ns + ms * 1000000;
            turn.gain = gain(t.at("db").get<float>());
            turn.delay_us = std::min(t.at("delay_us").get<uint32_t>(), Turns::MaxDelayUs);
            turn.f1 = t.at("f1").get<float>(), turn.f2 = t.at("f2").get<float>();
            // Never louder than a quarter of full scale.
            const float level = t.at("level_db").get<float>();
            turn.level = level <= -80 ? 0 : gain(std::min(level, -12.f));
            set.push_back(turn);
        }
        turns.set(set);
        return json::object();
    }
    if (op == "chime") {
        const uint64_t now = host_now_ns();
        int64_t session = 0;
        if (!clock.map(uint64_t(int64_t(now) + playback_correction()), session)) fail("the audio clock has no Session time yet");
        const int64_t wait = c.at("start_ns").get<int64_t>() - session;
        const uint64_t from = now + static_cast<uint64_t>(std::max<int64_t>(wait, 0));
        // Channels are numbered over the outputs, the running one first, as in
        // a calibration round.
        struct Place { size_t group, channel; };
        std::vector<Place> places;
        bool beside = false;
        for (const auto &s : c.at("speakers")) beside |= s.at("channel").get<int>() > int(Channels);
        std::vector<Adapter::Output> outputs;
        if (beside && !measurement.open) outputs = adapter.outputs();
        for (size_t i = 0; i < outputs.size() && i < Turns::Groups; ++i)
            for (size_t k = 0; k < std::min<uint32_t>(outputs[i].channels, Channels); ++k) places.push_back({i, k});
        std::vector<Turns::Speaker> speakers;
        for (const auto &s : c.at("speakers")) {
            const size_t n = s.at("channel").get<size_t>();
            if (!n) continue;
            Place place{0, n - 1};
            if (n <= places.size()) place = places[n - 1];
            else if (n > Channels) continue;
            if (place.group && !extra_rates[place.group]) {
                const uint32_t rate = adapter.start_extra_output(place.group, unsigned(place.group));
                if (!rate) continue;
                extra_rates[place.group] = rate, extras_open = true;
            }
            Turns::Speaker speaker{place.group, place.channel, int64_t(s.at("late_ms").get<double>() * -1e6), {}};
            for (const auto &g : s.at("gains")) speaker.gains.push_back(std::clamp(g.get<float>(), 0.f, 1.f));
            speakers.push_back(std::move(speaker));
        }
        std::vector<Turns::Note> notes;
        for (const auto &n : c.at("notes")) notes.push_back({n.at(0).get<float>() / 1000, n.at(1).get<float>()});
        turns.chime(from, from + std::min<uint64_t>(c.at("ms").get<uint64_t>(), 30000) * 1000000, speakers, notes);
        // The running output carries it: open it when nothing else is playing.
        if (!measurement.open && !out_rate.load()) open_output();
        return json::object();
    }
    if (op == "chime_done") {
        close_extras();
        if (!measurement.open) close_unused_output();
        return json::object();
    }
    if (op == "local_result") return measurement.result();
    if (op == "local_play") return measurement.play(c);
    if (op == "local_switch") return measurement.switch_output(adapter);
    if (op == "local_stop") {
        // A listener may have left while the sweep owned the output.
        // Re-opening a kept output must not lose the recording.
        const auto rehold = [this] { try { hold_output(output_held, output_kept); } catch (...) {} };
        try {
            auto result = measurement.stop(adapter);
            rehold();
            return result;
        } catch (...) {
            rehold();
            throw;
        }
    }
    return json(json::value_t::discarded);  // not this area's
}

// Connections, speakers, captures and their routes.
json Engine::stream_command(const std::string &op, const json &c) {
    if (op == "connect") return connect(c);
    if (op == "remote") return ice.set_remote(c.at("conn"), c.at("description")), json::object();
    if (op == "disconnect") return {{"connection", ice.close(c.at("conn"))}};
    // A speaker for this Device's own broadcast: the Sender loops its packets
    // here, so it plays at Session time from the same buffer as any listener.
    if (op == "start_speaker") {
        json reply = start_speaker(c);
        if (Sender *s = find_sender(c.at("ssrc"))) s->loop(true);
        return reply;
    }
    if (op == "stop_speaker") {
        if (Sender *s = find_sender(c.at("ssrc"))) s->loop(false);
        return stop_speaker(c.at("ssrc"), c.value("owner", std::string()));
    }
    if (op == "hold_output") return hold_output(c.at("hold"), c.value("keep", false));
    if (op == "record_start") return record_start(c.at("path"));
    if (op == "record_stop") return record_stop();
    if (op == "start_capture") return start_capture(c);
    if (op == "stop_capture") return stop_capture(c.at("ssrc"));
    if (op == "playback_step") {
        const std::string direction = c.at("direction");
        if (direction != "next" && direction != "previous" && direction != "playpause") fail("invalid playback direction");
        return adapter.playback_step(direction);
    }
    if (op == "capture_index") {
        Sender *s = find_sender(c.at("ssrc"));
        if (!s) fail("no such capture stream");
        return {{"packet_index", s->packet_index()}, {"position", s->position()}};
    }
    if (op == "receiver_index") return receiver_index(c.at("ssrc"));
    if (op == "primary_progress") {
        json rows = json::array();
        on_packet_thread([&] {
            for (auto &slot : receivers)
                if (Receiver *s = slot.load()) s->append_primary_progress(rows);
        });
        return {{"host_ns", host_now_ns()}, {"primaries", std::move(rows)}};
    }
    if (op == "receiver_fresh") {
        const uint32_t ssrc = c.at("ssrc");
        bool fresh = false;
        on_packet_thread([&] {
            Receiver *s = find_receiver(ssrc);
            fresh = s && s->fresh(host_now_ns());
        });
        return {{"fresh", fresh}};
    }
    if (op == "route") return route(c.at("ssrc"), c.at("conns").get<std::vector<ConnId>>(), standby(c));
    if (op == "forward_route")
        return forward_route(c.at("ssrc"), c.value("owner", std::string()), c.at("conns").get<std::vector<ConnId>>(), standby(c));
    if (op == "upstreams") return upstreams(c.at("ssrc"), c.at("conns").get<std::vector<ConnId>>(), c.value("primary", ConnId{}));
    if (op == "volume") return volume(c.at("ssrc"), c.at("gain"));
    if (op == "delay") return delay(c.at("ssrc"), c.at("delay_ms"));
    return json(json::value_t::discarded);  // not this area's
}

// Statistics, levels and fault injection.
json Engine::diagnostics_command(const std::string &op, const json &c) {
    if (op == "test_loss") {
        on_packet_thread([&] {
            for (auto &slot : senders)
                if (Sender *s = slot.load()) s->set_test_loss(c.at("percent"));
        });
        return json::object();
    }
    if (op == "interrupt_audio") {
        json result;
        on_packet_thread([&] {
            Receiver *s = find_receiver(c.at("ssrc"));
            if (!s) fail("no such received stream");
            result = s->interrupt_audio(c.at("duration_ms").get<int>(), c.value("conn", ConnId(0)));
        });
        return result;
    }
    if (op == "stream_stats") {
        json out = {{"engine_host", adapter.host()}, {"speakers", json::array()}, {"captures", json::array()},
                    {"output_rate", out_rate.load()}, {"output_kept", output_kept}};
        on_packet_thread([&] {
            out["packet_worker"] = packet_worker_stats();
            for (auto &slot : receivers)
                if (Receiver *s = slot.load()) out["speakers"].push_back(s->stream_status());
            for (int i = 0; i < MaxCaptures; ++i)
                if (Sender *s = senders[i].load()) out["captures"].push_back(s->counters(capture_rings[i]));
            // Output-callback gaps and other incidents that belong to no one stream.
            out["engine_incidents"] = diagnostics.snapshot();
        });
        // How far the mix is turned down for the streams that play now.
        if (out_rate.load()) out["mix_gain_cdb"] = std::lround(2000.0 * std::log10(output_gain.load()));
        return out;
    }
    if (op == "status") return status();
    if (op == "connection_stats") return {{"connections", ice.connection_stats()}};
    if (op == "levels") return levels();
    if (op == "response") {
        json out = {{"speakers", json::array()}};
        on_packet_thread([&] {
            for (auto &slot : receivers)
                if (Receiver *s = slot.load()) out["speakers"].push_back(s->take_response());
        });
        return out;
    }
    if (op == "crash") crash(c.at("kind"));
    return json(json::value_t::discarded);  // not this area's
}

// Held connections: they get no stream, only resends a listener asks for.
std::vector<ConnId> Engine::standby(const json &c) { return c.value("standby", std::vector<ConnId>{}); }

// Test recorder (recorder.h): start/stop WAV capture of the speaker mix. Stopping
// returns the figures and writes them next to the file as <path>.json.
json Engine::record_start(const std::string &path) {
    if (!recorder.start(path)) fail(recorder.recording() ? "already recording" : "cannot create " + path);
    return json::object();
}
json Engine::record_stop() {
    if (!recorder.recording()) fail("not recording");
    const Recorder::Result r = recorder.stop();
    json out = {{"path", r.path},
                {"frames", r.frames},
                {"rate", r.rate},
                {"first_host_ns", r.first_host_ns},
                {"first_session_ns", r.first_session_ns >= 0 ? json(r.first_session_ns) : json(nullptr)},
                {"dropped_frames", r.dropped_frames},
                {"discontinuities", r.discontinuities},
                {"rate_changed", r.rate_changed},
                {"peak", r.peak},
                {"clipped", r.clipped}};
    std::ofstream(r.path + ".json") << out.dump() << "\n";
    return out;
}

// Development check of crash reporting; Erlang's tests send this.
[[noreturn]] void Engine::crash(const std::string &kind) {
    if (kind == "exception") throw std::logic_error("requested test exception");
    if (kind == "thread") std::thread([] { throw std::logic_error("requested test exception on a thread"); }).join();
    if (kind == "abort") std::abort();
    volatile int *null = nullptr;
    *null = 1;
    std::abort();
}
}  // namespace ba
