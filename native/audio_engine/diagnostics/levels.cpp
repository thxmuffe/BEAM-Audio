#include "../engine/session.h"
#include "../measurement/measure.h"

namespace ba {
json Engine::levels() {
    json out = json::object();
    const uint64_t now = host_now_ns();
    // Read the OS knob independently of signal meters; it is a separate control.
    if (!knob_read_ns || now - knob_read_ns >= 1000000000)
        knob = adapter.output_knob(), output_details = adapter.output_details(), knob_read_ns = now;
    json level = nullptr;
    if (out_rate.load()) {
        if (auto measured = output_level.read(now); !measured.is_null()) {
            level = std::move(measured);
            const float gain = output_gain.load(std::memory_order_relaxed);
            level["mix_gain_cdb"] = std::lround(2000.0 * std::log10(gain));
            // The limiter's deepest cut since the last read; 0 when it never acted.
            level["limit_cdb"] = std::lround(2000.0 * std::log10(output_limit.exchange(1.0f, std::memory_order_relaxed)));
            if (const float peak = adapter.endpoint_peak(); peak >= 0)
                level["endpoint_peak_db"] = std::max(-96.0, std::round(2000 * std::log10(std::max(double(peak), 1e-6))) / 100);
            level["output_ms"] = output_lead_ns.load(std::memory_order_relaxed) / 1000000;
        }
    }
    if (knob.volume >= 0) {
        if (level.is_null()) level = json::object();
        level["volume_pct"] = std::lround(100 * knob.volume);
        // A virtual driver may ignore the knob: what it does to the sound is unknown.
        const bool obeyed = !output_details.is_object() || output_details.value("kind", "") != "virtual";
        if (obeyed) level["muted"] = int(knob.muted);
        if (obeyed && std::isfinite(knob.gain_db)) level["volume_cdb"] = std::lround(100 * knob.gain_db);
    }
    if (!level.is_null()) {
        if (!output_details.is_null()) level["output"] = output_details;
        out["speaker"] = std::move(level);
    }
    for (int i = 0; i < MaxCaptures; ++i) {
        if (Sender *s = senders[i].load()) {
            auto level = s->microphone() ? capture_rings[i].input_level.read(now) : s->capture_level(now);
            if (s->microphone()) {
                const float gain = adapter.microphone_gain(inputs[i].load());
                if (gain >= 0 && gain <= 1) level["volume_pct"] = std::lround(100 * gain);
            }
            if (!level.is_null()) out[s->microphone() ? "microphone" : "broadcast"] = level;
        }
    }
    // Not a level: how busy the Device is, beside them about once a second.
    if (now - machine_read_ns >= 1000000000) {
        machine_read_ns = now;
        json machine = machine_load.read(now);
        machine["audio_sent_bytes"] = ice.sent_bytes(), machine["audio_received_bytes"] = ice.received_bytes();
        out["machine"] = std::move(machine);
    }
    return out;
}

// Packet thread (streams are freed there): bounded counters for the Device.
json Engine::audio_counters() {
    json out = {{"callbacks", callbacks.load()}, {"incidents", diagnostics.snapshot()}, {"speakers", json::array()}, {"captures", json::array()},
                {"render_gap_ms", render_gap_ns.exchange(0) / 1000000}, {"packet_gap_ms", packet_gap_ns.exchange(0) / 1000000},
                {"report_wait_ms", report_wait_ns.exchange(0) / 1000000}};
    const uint64_t now = host_now_ns();
    int64_t session = 0;
    out["host_ns"] = now;
    out["measure"] = measure().snapshot(now);
    out["packet_worker"] = packet_worker_stats();
    out["session_us"] = clock.map(now, session) ? json(session / 1000) : json(nullptr);
    for (auto &slot : receivers)
        if (Receiver *s = slot.load()) out["speakers"].push_back(s->counters());
    for (int i = 0; i < MaxCaptures; ++i)
        if (Sender *s = senders[i].load()) out["captures"].push_back(s->counters(capture_rings[i]));
    auto map_incidents = [&](json &incidents) {
        for (auto &entry : incidents.items()) {
            auto &event = entry.value();
            const uint64_t at = event.at("host_ns");
            event["session_us"] = clock.map(at, session) ? json(session / 1000) : json(nullptr);
        }
    };
    for (const char *kind : {"speakers", "captures"})
        for (auto &stream : out[kind]) map_incidents(stream["incidents"]);
    out["engine_incidents"] = diagnostics.snapshot();
    map_incidents(out["engine_incidents"]);
    return out;
}

json Engine::status() {
    json out = {{"engine_host", adapter.host()}, {"clock_ready", clock.ready()}, {"playback_correction_ns", playback_correction()}, {"output_rate", out_rate.load()}, {"callbacks", callbacks.load()},
                {"oversized_callbacks", oversized.load()}, {"speakers", json::array()}};
    on_packet_thread([&] { out["packet_worker"] = packet_worker_stats(); });
    for (auto &slot : receivers)
        if (Receiver *s = slot.load()) out["speakers"].push_back(s->status());
    out["captures"] = json::array();
    for (int i = 0; i < MaxCaptures; ++i)
        if (Sender *s = senders[i].load()) out["captures"].push_back(s->status(capture_rings[i]));
    return out;
}
}  // namespace ba
