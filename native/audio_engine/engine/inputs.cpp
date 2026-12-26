#include "../engine/session.h"

namespace ba {
// One more local source on air; several run at once, each in its own slot.
CaptureSource Engine::capture_source(const std::string &name) {
    if (name == "system") return CaptureSource::system;
    if (name == "mic") return CaptureSource::mic;
    if (name == "local") return CaptureSource::local;
    throw std::runtime_error("unsupported capture source " + name);
}

json Engine::start_capture(const json &c) {
    if (!clock.ready()) fail("clock mapping required before start_capture");
    if (find_sender(c.at("ssrc"))) fail("capture already running for this ssrc");
    int slot = -1;
    for (int i = 0; i < MaxCaptures && slot < 0; ++i)
        if (!senders[i].load()) slot = i;
    if (slot < 0) fail("too many captures");
    const auto source = capture_source(c.value("source", "system"));
    auto s = std::make_unique<Sender>(c, ice, source);
    Sender *raw = s.get();
    on_packet_thread([&] {
        capture_rings[slot].discard();
        senders[slot].store(s.release());
    });
    capture_rings[slot].input_level.clear();
    capture_rings[slot].meter_input.store(raw->microphone(), std::memory_order_relaxed);
    capture_rings[slot].active.store(true);
    try {
        if (source != CaptureSource::local) raw->set_input_rate(device.start_capture(inputs[slot], source));
        else {
            raw->set_input_rate(c.value("rate", 48000u));
            local_inputs[slot] = std::make_unique<LocalInput>([this, slot](const float *in, uint32_t frames, uint64_t time) {
                capture(slot, in, frames, time);
            });
        }
    } catch (...) {
        capture_rings[slot].active.store(false);
        if (inputs[slot].load() >= 0) device.stop_capture(inputs[slot]);
        on_packet_thread([this, slot, raw] {
            senders[slot].store(nullptr);
            delete raw;
        });
        throw;
    }
    json reply{{"input_rate", raw->input_rate()}};
    // This Device's own volume, where the Session's starts (ba_session_volume).
    float own = shell.output_knob().volume;
    if (own < 0)
        if (const auto outputs = shell.outputs(); !outputs.empty()) own = outputs[0].volume;
    if (own >= 0) reply["own_volume"] = own;
    if (local_inputs[slot]) reply["port"] = local_inputs[slot]->port();
    return reply;
}

json Engine::stop_capture(uint32_t ssrc) {
    for (int i = 0; i < MaxCaptures; ++i)
        if (Sender *s = senders[i].load(); s && s->ssrc() == ssrc) {
            capture_rings[i].active.store(false);
            if (local_inputs[i]) local_inputs[i].reset();
            else device.stop_capture(inputs[i]);
            on_packet_thread([this, i, s] {
                senders[i].store(nullptr);
                delete s;
            });
            return json::object();
        }
    fail("no such capture stream");
}
}  // namespace ba
