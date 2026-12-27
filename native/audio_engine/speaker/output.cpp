#include "../engine/session.h"
#include <algorithm>

namespace ba {
// Takes a stream out of the mix, or puts its next attempt in its place
// (control thread). It leaves only after fading out: wait until its render has
// reached zero, at most a few callbacks long. It is freed once the packet
// thread and render callbacks can no longer hold it.
void Engine::replace_receiver(Receiver *old, std::unique_ptr<Receiver> next) {
    old->playback().stop();
    for (int i = 0; i < 60 && out_rate.load() && !old->playback().silent(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    for (auto &slot : receivers)
        if (slot.load() == old) slot.store(next.release());
    on_packet_thread([this, old] {
        retired.emplace_back(std::chrono::steady_clock::now() + std::chrono::seconds(1), [old] { delete old; });
    });
}

bool Engine::has_receivers() const {
    return std::any_of(receivers.begin(), receivers.end(), [](const auto &slot) { return slot.load() != nullptr; });
}

void Engine::open_output() {
    output_level.clear();
    render_last_ns.store(0), render_expected_ns.store(0);
    output_gain.store(1.0f, std::memory_order_relaxed), output_limit.store(1.0f, std::memory_order_relaxed);
    out_rate.store(device.start_output());
}

void Engine::close_unused_output() {
    if (!measurement.open && !output_held && !has_receivers() && out_rate.load()) device.stop_output(), out_rate.store(0);
}

// A start for a stream that already has a speaker replaces it: the newest
// attempt owns the stream (an earlier start may have finished after its
// caller gave up waiting).
json Engine::start_speaker(const json &command) {
    json c = command;
    c["recovery_fraction"] = recovery_fraction;
    const uint32_t ssrc = c.at("ssrc");
    // System audio is muted while captured, so its own copy replaces it. A
    // microphone hears this speaker: playing it back would be feedback.
    if (Sender *own = find_sender(ssrc); own && own->microphone()) fail("a Device never plays its own microphone");
    const std::string owner = c.value("owner", std::string());
    Receiver *playing = find_receiver(ssrc);
    if (playing && !owner.empty()) {
        auto it = speaker_owners.find(ssrc);
        if (it == speaker_owners.end() || !playing->matches(c)) fail("speaker stream does not match");
        it->second.insert(owner);
        return {{"output_rate", out_rate.load()}};
    }
    auto s = std::make_unique<Receiver>(c, clock);
    if (playing) {
        replace_receiver(playing, std::move(s));
        speaker_owners.erase(ssrc);
        return {{"output_rate", out_rate.load()}};
    }
    if (!has_receivers() && !out_rate.load()) open_output();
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
    Receiver *p = find_receiver(ssrc);
    if (!p) fail("no such speaker");
    replace_receiver(p);
    close_unused_output();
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
    if (keep && !measurement.open && !out_rate.load()) open_output();
    close_unused_output();
    return json::object();
}

json Engine::volume(uint32_t ssrc, float gain) {
    Receiver *s = find_receiver(ssrc);
    if (!s) fail("no such speaker");
    s->playback().set_gain(gain);
    return json::object();
}

json Engine::delay(uint32_t ssrc, int64_t delay_ms) {
    if (delay_ms < 0 || delay_ms > MaxResponseMs) fail("delay must be 0-10000 ms");
    Receiver *s = find_receiver(ssrc);
    if (!s) fail("no such speaker");
    s->playback().set_delay(delay_ms);
    return json::object();
}
}  // namespace ba
