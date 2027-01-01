// Session lifetime and real-time callbacks. See docs/AUDIO_ENGINE.md.
#include "device.h"
#include "session.h"
#include <cstring>
#if defined(__APPLE__)
#include <pthread/qos.h>
#endif

namespace ba {
// Engine threads outrank UI work: on iPhone the UI shares the CPU with the
// in-process engine. The render callback itself is Core Audio's real-time thread.
void audio_priority() {
#if defined(__APPLE__)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#elif defined(_WIN32)
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
#endif
}

Engine::Engine(DeviceIO &io, uint64_t context) : device(io), adapter(io.adapter) {
    for (auto &input : inputs) input.store(-1);
    ice.context = context;
    packet_thread = std::thread([this] {
        audio_priority();
        packet_loop();
    });
    duplicates.start(context);
}

Engine::~Engine() {
    stopping.store(true);
    ice.wake(Ice::control);
    packet_thread.join();
    duplicates.stop();
    for (auto &entry : retired) entry.second();
}

// The owner is gone: release devices and streams; the next owner starts clean.
void Engine::reset() {
    close_extras();
    if (measurement.open) {
        try { measurement.stop(adapter); } catch (const CommandError &) {}  // no owner for an incomplete result
    }
    if (recorder.recording()) record_stop();
    output_held = false;
    for (auto &slot : senders)
        if (Sender *s = slot.load()) stop_capture(s->ssrc());
    for (auto &slot : receivers)
        if (Receiver *p = slot.load()) stop_speaker(p->ssrc());
    close_unused_output();
    on_packet_thread([this] {
        ice.close_all();
    });
}

namespace {
// Only the control thread changes membership. Callbacks take a read guard
// before loading pointers, never a lock. Removal waits off the audio thread.
// One context per Device per Session, and a shared VM hosts many Devices: the
// table is sized so that the computer's memory or CPU runs out first.
constexpr size_t MaxSessions = 1024;
std::array<std::atomic<Engine *>, MaxSessions> sessions{};
std::atomic<unsigned> readers{0};
struct ReadSessions {
    ReadSessions() { ++readers; }
    ~ReadSessions() { --readers; }
};
}  // namespace

Device::~Device() {
    for (auto &slot : sessions)
        if (slot.load()) close(slot);
}

void Device::close(std::atomic<Engine *> &slot) {
    Engine *session = slot.load();
    session->reset();  // fade while callbacks can still reach it
    slot.store(nullptr);
    while (readers.load()) std::this_thread::yield();
    delete session;
}

std::atomic<Engine *> &Device::session_slot(uint64_t context, bool opening, bool exclusive) {
    std::atomic<Engine *> *free_slot = nullptr;
    std::atomic<Engine *> *found = nullptr;
    unsigned count = 0;
    for (auto &slot : sessions) {
        if (auto *session = slot.load()) {
            ++count;
            if (session->ice.context == context) found = &slot;
            else if (session->measurement.open && opening) fail("local measurement in progress");
        } else if (!free_slot) free_slot = &slot;
    }
    if (!found) {
        if (!opening) fail("unknown audio context");
        if (!free_slot) fail("too many active audio Sessions");
        free_slot->store(new Engine(io, context));
        found = free_slot;
    }
    if (exclusive && count > 1) fail("local measurement requires exclusive audio");
    return *found;
}

bool Device::follow_output() {
    for (auto &slot : sessions)
        if (auto *session = slot.load(); session && session->measurement.open) return false;
    const uint32_t rate = io.follow_output();
    for (auto &slot : sessions)
        if (auto *session = slot.load(); session && session->out_rate.load() && rate) session->out_rate.store(rate);
    return true;
}

void report_sessions() {
    for (auto &slot : sessions) {
        json rows, audio;
        uint64_t context;
        {
            ReadSessions guard;
            auto *session = slot.load();
            if (!session) continue;
            context = session->ice.context;
            const uint64_t asked = host_now_ns();
            session->on_packet_thread([&] {
                rows = session->ice.connection_stats();
                session->report_wait_ns.store(host_now_ns() - asked, std::memory_order_relaxed);
                audio = session->audio_counters();
            });
        }
        emit_context(context, {{"event", "connection_snapshot"}, {"connections", std::move(rows)}, {"audio", std::move(audio)}});
    }
}

void Engine::capture(int slot, const float *in, uint32_t frames, uint64_t host_time_ns) {
    auto &ring = capture_rings[size_t(slot)];
    if (!ring.active.load(std::memory_order_acquire)) return;
    // Preserve stream clocks without publishing the measurement.
    if (measurement.mutes(host_time_ns, ring.meter_input.load(std::memory_order_relaxed))) {
        static constexpr float silence[ba::MaxCallback * ba::Channels] = {};
        if (frames > ba::MaxCallback) return;
        in = silence;
    }
    if (ring.meter_input.load(std::memory_order_relaxed))
        ring.input_level.sample(in, frames * ba::Channels, ba::host_now_ns());
    ring.push(in, frames, host_time_ns);
    if (packet_wait_experiment.load(std::memory_order_relaxed))
        ice.wake(ba::Ice::capture);
}
}  // namespace ba

extern "C" void ba_engine_render_output(unsigned group, float *out, uint32_t frames, uint64_t host_time_ns) {
    memset(out, 0, size_t(frames) * ba::Channels * sizeof(float));
    ba::ReadSessions guard;
    for (auto &slot : ba::sessions) {
        auto *e = slot.load();
        if (!e) continue;
        if (e->measurement.open) e->measurement.render_extra(group, out, frames, host_time_ns);
        else if (group < ba::Turns::Groups && host_time_ns >= e->hush_until_ns.load(std::memory_order_relaxed))
            e->turns.add_chimes(out, frames, host_time_ns, e->extra_rates[group].load(std::memory_order_relaxed), group);
    }
}

static void render_session(ba::Engine *e, float *out, uint32_t frames, uint64_t host_time_ns) {
    e->callbacks.fetch_add(1, std::memory_order_relaxed);
    const uint64_t last = e->render_last_ns.exchange(host_time_ns, std::memory_order_relaxed);
    if (last && host_time_ns - last > e->render_gap_ns.load(std::memory_order_relaxed))
        e->render_gap_ns.store(host_time_ns - last, std::memory_order_relaxed);
    if (frames > ba::MaxCallback) {
        e->diagnostics.record(ba::Incident::output_callback_gap, 1, -1, int64_t(frames));
        return void(e->oversized.fetch_add(1, std::memory_order_relaxed));
    }
    const uint32_t rate = e->out_rate.load(std::memory_order_relaxed);
    if (!rate) return;
    const uint64_t expected = e->render_expected_ns.exchange(uint64_t(frames) * 1000000000 / rate);
    if (last && host_time_ns > last && expected && host_time_ns - last > expected + 2000000)
        e->diagnostics.record(ba::Incident::output_callback_gap, 1, -1, int64_t(host_time_ns - last - expected));
    e->output_lead_ns.store(int64_t(host_time_ns) - int64_t(ba::host_now_ns()), std::memory_order_relaxed);
    int64_t present = 0;
    unsigned inputs = 0;
    const bool mapped = e->clock.map(uint64_t(int64_t(host_time_ns) + e->playback_correction()), present);
    if (mapped) {
        for (auto &slot : e->receivers)
            if (ba::Receiver *s = slot.load(std::memory_order_acquire)) inputs += s->playback().render(out, frames, present, rate);
    }
    e->mix.apply(out, frames, ba::Channels, inputs, rate, ba::FadeSeconds);
    e->output_gain.store(e->mix.share(), std::memory_order_relaxed);
    const float deepest = e->mix.take_deepest();
    if (deepest < e->output_limit.load(std::memory_order_relaxed)) e->output_limit.store(deepest, std::memory_order_relaxed);
    // Before the meter and the recorder: both see what the speaker gets.
    e->turns.apply(out, frames, host_time_ns, rate, host_time_ns < e->hush_until_ns.load(std::memory_order_relaxed));
    e->output_level.sample(out, frames * ba::Channels, ba::host_now_ns());
    e->recorder.push(out, frames, host_time_ns, mapped ? present : -1, rate);
}

extern "C" void ba_engine_render(float *out, uint32_t frames, uint64_t host_time_ns) {
    ba::ReadSessions guard;
    const size_t samples = size_t(frames) * ba::Channels;
    std::fill_n(out, samples, 0.0f);
    unsigned playing = 0;
    uint32_t rate = 0;
    for (auto &slot : ba::sessions) {
        auto *e = slot.load();
        if (!e) continue;
        if (!e->measurement.over_music() && e->measurement.render(out, frames, host_time_ns)) return;
        const auto session_rate = e->out_rate.load();
        if (!session_rate) continue;
        rate = session_rate;
        float *buffer = e->rendered.data();
        if (frames <= ba::MaxCallback) std::fill_n(buffer, samples, 0.0f);
        render_session(e, buffer, frames, host_time_ns);
        if (frames > ba::MaxCallback) continue;
        bool audible = false;
        for (size_t i = 0; i < samples; ++i) {
            const float sample = buffer[i];
            out[i] += sample;
            audible |= sample != 0;
        }
        if (audible) ++playing;
    }
    bool ducked = false;
    for (auto &slot : ba::sessions)
        if (auto *e = slot.load()) ducked |= e->measurement.ducks(host_time_ns);
    static ba::Duck duck;
    if (rate && frames <= ba::MaxCallback) duck.apply(out, frames, ba::Channels, ducked, rate);
    for (auto &slot : ba::sessions)
        if (auto *e = slot.load(); e && e->measurement.over_music()) {
            rate = e->measurement.output_rate();
            e->measurement.render(out, frames, host_time_ns);
        }
    // Session meters and recorders see only their own mix. Only the physical
    // output sees the combined signal, with the same limiter as each Session.
    static ba::Mix output;
    if (rate && frames <= ba::MaxCallback)
        output.apply(out, frames, ba::Channels, playing, rate, ba::FadeSeconds);
}

extern "C" void ba_engine_capture(int slot, const float *in, uint32_t frames, uint64_t host_time_ns) {
    ba::ReadSessions guard;
    for (auto &entry : ba::sessions) {
        auto *e = entry.load();
        if (!e) continue;
        if (slot <= ba::LocalMeasurement::Slot) {
            if (e->measurement.open)
                e->measurement.capture(in, frames, host_time_ns, unsigned(ba::LocalMeasurement::Slot - slot));
        } else if (slot >= 0 && slot < ba::MaxCaptures) {
            for (int i = 0; i < ba::MaxCaptures; ++i)
                if (e->inputs[i].load() == slot) e->capture(i, in, frames, host_time_ns);
        }
    }
}
