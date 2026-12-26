#include "../engine/session.h"

namespace ba {
// A start for a stream that already has a speaker replaces it: the newest
// attempt owns the stream (an earlier start may have finished after its
// caller gave up waiting).
// A stream leaves the mix only after fading out: wait (control thread)
// until its render has reached zero, at most a few callbacks long.
void Engine::fade_out(Receiver *p) {
    p->playback().stop();
    for (int i = 0; i < 60 && out_rate.load() && !p->playback().silent(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(5));
}

json Engine::start_speaker(const json &command) {
    json c = command;
    c["recovery_fraction"] = recovery_fraction;
    const uint32_t ssrc = c.at("ssrc");
    // System audio is muted while captured, so its own copy replaces it. A
    // microphone hears this speaker: playing it back would be feedback.
    if (Sender *own = find_sender(ssrc); own && own->microphone()) fail("a Device never plays its own microphone");
    const std::string owner = c.value("owner", std::string());
    for (auto &slot : receivers)
        if (Receiver *p = slot.load(); p && p->ssrc() == ssrc) {
            if (!owner.empty()) {
                auto it = speaker_owners.find(ssrc);
                if (it == speaker_owners.end() || !p->matches(c)) fail("speaker stream does not match");
                it->second.insert(owner);
                return {{"output_rate", out_rate.load()}};
            }
            auto s = std::make_unique<Receiver>(c, clock);
            fade_out(p);
            slot.store(s.release());
            speaker_owners.erase(ssrc);
            on_packet_thread([this, p] {
                retired.emplace_back(std::chrono::steady_clock::now() + std::chrono::seconds(1), [p] { delete p; });
            });
            return {{"output_rate", out_rate.load()}};
        }
    auto s = std::make_unique<Receiver>(c, clock);
    bool first = true;
    for (auto &slot : receivers)
        if (slot.load()) first = false;
    if (first && !out_rate.load()) {
        output_level.clear();
        render_last_ns.store(0), render_expected_ns.store(0);
        output_gain.store(1.0f, std::memory_order_relaxed), output_limit.store(1.0f, std::memory_order_relaxed);
        out_rate.store(device.start_output());
    }
    for (auto &slot : receivers)
        if (!slot.load()) {
            slot.store(s.release());
            if (!owner.empty()) speaker_owners[ssrc].insert(owner);
            return {{"output_rate", out_rate.load()}};
        }
    fail("too many speakers");
}

json Engine::stop_speaker(uint32_t ssrc, const std::string &owner) {
    auto owners = speaker_owners.find(ssrc);
    if (!owner.empty()) {
        if (owners == speaker_owners.end() || !owners->second.erase(owner)) fail("no such speaker owner");
        if (!owners->second.empty()) return forward_route(ssrc, owner, {});
    }
    speaker_owners.erase(ssrc);
    bool found = false, any = false;
    for (auto &slot : receivers) {
        Receiver *p = slot.load();
        if (p && p->ssrc() == ssrc) {
            fade_out(p);
            slot.store(nullptr);
            found = true;
            // Free once the packet thread and render callbacks can no longer hold it.
            on_packet_thread([this, p] {
                retired.emplace_back(std::chrono::steady_clock::now() + std::chrono::seconds(1), [p] { delete p; });
            });
        } else if (p) {
            any = true;
        }
    }
    if (!found) fail("no such speaker");
    if (!measurement.open && !any && !output_held && out_rate.load()) device.stop_output(), out_rate.store(0);
    return json::object();
}

// While a stream is meant to play, its next attempt reuses the running
// output (silent meanwhile). On iPhone closing it would end the audio
// session, which the OS does not let a background app open again, and
// the app would be suspended. A hold never opens an output by itself.
// keep: the speaker is on in a live Session. Open the output and keep it
// running, silent between streams, so neither the app (an iPhone in the
// background) nor an attached Bluetooth speaker goes to sleep.
json Engine::hold_output(bool hold, bool keep) {
    output_held = hold || keep, output_kept = keep;
    hold = output_held;
    if (keep && !measurement.open && !out_rate.load()) {
        output_level.clear();
        render_last_ns.store(0), render_expected_ns.store(0);
        output_gain.store(1.0f, std::memory_order_relaxed), output_limit.store(1.0f, std::memory_order_relaxed);
        out_rate.store(device.start_output());
    }
    bool any = false;
    for (auto &slot : receivers)
        if (slot.load()) any = true;
    if (!measurement.open && !hold && !any && out_rate.load()) device.stop_output(), out_rate.store(0);
    return json::object();
}

json Engine::volume(uint32_t ssrc, float gain) {
    for (auto &slot : receivers)
        if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) return s->playback().set_gain(gain), json::object();
    fail("no such speaker");
}

json Engine::delay(uint32_t ssrc, int64_t delay_ms) {
    if (delay_ms < 0 || delay_ms > MaxResponseMs) fail("delay must be 0-10000 ms");
    for (auto &slot : receivers)
        if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) return s->playback().set_delay(delay_ms), json::object();
    fail("no such speaker");
}
}  // namespace ba
