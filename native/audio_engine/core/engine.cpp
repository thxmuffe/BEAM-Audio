// Engine: the control loop (Erlang's commands in, replies and events out), the
// packet thread, and the real-time entry points that platform shells call.
// Erlang decides; this code executes. See docs/AUDIO_ENGINE.md.
//
// Timing model: a stream frame plays one delay (the Response time) after the
// Session time its sender's line places it at. Erlang supplies the clock
// mapping (host ns -> Session ns) and each stream's delay; senders report
// their lines in RTCP sender reports (capture.cpp); playback.cpp keeps the
// output device on them.
#include "engine.h"
#include "null_output.h"
#include "device_io.h"
#include "../platforms/machine_load.h"

#if defined(_WIN32)
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <fcntl.h>
#include <io.h>
#include <windows.h>
#include "../platforms/Windows/process_lifetime.h"
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <unistd.h>
#endif
#if defined(__APPLE__)
#include <pthread/qos.h>
#endif

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <functional>
#include <fstream>
#include <future>
#include <mutex>
#include <map>
#include <set>
#include <thread>

#include "capture.h"
#include "common.h"
#include "ice.h"
#include "local_input.h"
#include "local_measurement.h"
#include "net.h"
#include "recovery.h"
#include "receiver.h"
#include "measure.h"
#include "mix.h"
#include "../platforms/iOS/ba_feed.h"
#include "recorder.h"
#include "term.h"
#include "timing.h"

namespace ba {
namespace {
constexpr int MaxReceivers = 8;

// Engine threads outrank UI work: on iPhone the UI shares the CPU with the
// in-process engine. The render callback itself is Core Audio's real-time thread.
void audio_priority() {
#if defined(__APPLE__)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#elif defined(_WIN32)
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
#endif
}

// Raw descriptor I/O: POSIX read(2)/write(2), the CRT's _read/_write on Windows.
#if defined(_WIN32)
long fd_read(int fd, void *p, size_t n) { return _read(fd, p, unsigned(std::min<size_t>(n, 1u << 30))); }
long fd_write(int fd, const void *p, size_t n) { return _write(fd, p, unsigned(std::min<size_t>(n, 1u << 30))); }
#else
long fd_read(int fd, void *p, size_t n) { return long(read(fd, p, n)); }
long fd_write(int fd, const void *p, size_t n) { return long(write(fd, p, n)); }
#endif

// OTP {packet,4} with raw read(2)/write(2) on the control connection: stdin/
// stdout of a port program, or an in-process loopback socket on iOS. C stdio
// must never touch it; diagnostics go to stderr only.
std::mutex out_mutex;
int out_fd = -1;  // guarded by out_mutex
void write_exact(int fd, const char *p, size_t n) {
    while (n) {
        const long w = fd_write(fd, p, n);
        if (w <= 0) return;  // Erlang is gone; the read side ends this connection.
        p += w, n -= size_t(w);
    }
}
bool read_exact(int fd, uint8_t *p, size_t n) {
    while (n) {
        const long r = fd_read(fd, p, n);
        if (r <= 0) return false;
        p += r, n -= size_t(r);
    }
    return true;
}

// A stalled control connection must not stall the packet thread. Copy only
// fixed-size metadata here; the reporter builds and writes Erlang terms.
class DuplicateReports {
    uint64_t context = 0;
    static constexpr size_t Capacity = 128;
    std::array<DuplicateObservation, Capacity> pending;
    std::mutex mutex;
    std::condition_variable ready;
    size_t count = 0;
    bool running = false;
    std::atomic<uint64_t> dropped{0};
    std::thread reporter;

    void report() {
        std::array<DuplicateObservation, Capacity> batch;
        std::unique_lock<std::mutex> lock(mutex);
        while (running) {
            ready.wait(lock, [this] { return count || !running; });
            if (!running) break;
            const size_t size = count;
            std::copy_n(pending.begin(), size, batch.begin());
            count = 0;
            lock.unlock();
            json rows = json::array();
            for (size_t i = 0; i < size; ++i) {
                const auto &r = batch[i];
                if (r.reason == DuplicateObservation::Reason::stalled) {
                    emit_context(context, {{"event", "input_stalled"}, {"ssrc", r.ssrc}, {"conn", r.conn}, {"primary_progress_ns", r.arrival_ns}});
                    continue;
                }
                if (r.reason == DuplicateObservation::Reason::source) {
                    emit_context(context, {{"event", "input_source"}, {"ssrc", r.ssrc}, {"conn", r.conn}});
                    continue;
                }
                json row = {{"ssrc", r.ssrc}, {"conn", r.conn}, {"sequence", r.sequence}, {"timestamp", r.timestamp},
                            {"arrival_ns", r.arrival_ns}, {"size", r.size},
                            {"reason", r.reason == DuplicateObservation::Reason::replay ? "replay" : "too_old"}};
                if (r.matched) {
                    row["first_conn"] = r.first_conn;
                    row["first_arrival_ns"] = r.first_arrival_ns;
                    row["first_timely"] = r.first_timely;
                }
                rows.push_back(std::move(row));
            }
            if (!rows.empty()) emit_context(context, {{"event", "duplicate_observations"}, {"observations", std::move(rows)}, {"dropped", dropped.load()}});
            lock.lock();
            // Report the first hit promptly and coalesce subsequent bursts.
            ready.wait_for(lock, std::chrono::milliseconds(10), [this] { return !running; });
        }
    }

public:
    void start(uint64_t id) {
        context = id;
        std::lock_guard<std::mutex> lock(mutex);
        count = 0;
        dropped.store(0, std::memory_order_relaxed);
        running = true;
        reporter = std::thread([this] { report(); });
    }

    void stop() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            running = false;
        }
        ready.notify_one();
        reporter.join();
    }

    void push(const DuplicateObservation &row) {
        std::unique_lock<std::mutex> lock(mutex, std::try_to_lock);
        if (!lock.owns_lock()) return void(dropped.fetch_add(1, std::memory_order_relaxed));
        if (!running) return;
        if (count == Capacity) return void(dropped.fetch_add(1, std::memory_order_relaxed));
        const bool wake = count == 0;
        pending[count++] = row;
        lock.unlock();
        if (wake) ready.notify_one();
    }
};

// One Session. SSRCs, connection IDs, timestamps and speaker owners are
// meaningful only inside this context.
struct Engine {
    DeviceIO &device;
    std::array<CaptureRing, MaxCaptures> capture_rings;
    std::array<std::atomic<int>, MaxCaptures> inputs;
    std::array<float, MaxCallback * Channels> rendered;
    Shell &shell;
    Clock clock;
    // Alignment relative to this Session's reference, after hardware correction.
    std::atomic<int64_t> alignment_ns{0};
    // One volume for every stream (Receiver::follow_volume); negative: nobody has set it.
    std::atomic<float> session_volume{-1};
    int64_t playback_correction() const {
        return device.output_correction_ns.load(std::memory_order_relaxed) + alignment_ns.load(std::memory_order_relaxed);
    }
    Ice ice;
    DuplicateReports duplicates;
    std::array<std::atomic<Receiver *>, MaxReceivers> receivers{};
    std::map<uint32_t, std::set<std::string>> speaker_owners;  // control thread
    std::array<std::atomic<Sender *>, MaxCaptures> senders{};  // slot i drains capture_rings[i]
    std::array<std::unique_ptr<LocalInput>, MaxCaptures> local_inputs;  // control thread: slots fed by a local program
    std::atomic<uint32_t> out_rate{0};
    // Control thread only: Erlang holds the output open between attempts.
    bool output_held = false, output_kept = false;
    LevelMeter output_level;
    std::atomic<int64_t> output_lead_ns{0};  // from the last callback to its first frame at the speaker
    LocalMeasurement measurement;
    Recorder recorder;  // tests: the mix as the speaker gets it
    static_assert(std::atomic<float>::is_always_lock_free);
    std::atomic<float> output_gain{1.0f}, output_limit{1.0f};  // the mix's share, its deepest limit
    Mix mix;  // audio thread only
    std::atomic<uint64_t> callbacks{0}, oversized{0};
    // Where time goes missing (ba_stall.erl shows it in chat): the longest gap
    // between speaker callbacks and between packet-loop turns since the last
    // report, and how long the report waited for the packet thread. Each has one
    // writer; the reporter reads and clears them.
    Diagnostics diagnostics;
    std::atomic<uint64_t> render_expected_ns{0};
    std::atomic<uint64_t> render_last_ns{0}, render_gap_ns{0}, packet_gap_ns{0}, report_wait_ns{0};
    std::mutex task_mutex;
    std::deque<std::function<void()>> tasks;
    std::deque<std::pair<std::chrono::steady_clock::time_point, std::function<void()>>> retired;
    std::atomic<bool> stopping{false};
    std::atomic<bool> packet_wait_experiment{false};
    // Packet-thread totals; snapshots do not reset them, so debug sampling can
    // compare intervals without competing with the one-second reporter.
    uint64_t packet_turns = 0, packet_timeouts = 0, packet_signals = 0;
    uint64_t packet_wait_ns = 0, packet_work_ns = 0, packet_max_wait_ns = 0;
    uint64_t packet_max_overshoot_ns = 0, packet_wait_limit_ns = 2000000;
    int packet_batch_ms = 20;  // packet thread only; zero restores arrival wake-ups
    uint64_t media_packets = 0, media_batches = 0, media_max_batch = 0;
    uint64_t media_queue_ns = 0, media_max_queue_ns = 0;
    std::thread packet_thread;
    Engine(DeviceIO &io, uint64_t context) : device(io), shell(io.shell) {
        for (auto &input : inputs) input.store(-1);
        ice.context = context;
        packet_thread = std::thread([this] {
            audio_priority();
            packet_loop();
        });
        duplicates.start(context);
    }

    ~Engine() {
        stopping.store(true);
        ice.wake(Ice::control);
        packet_thread.join();
        duplicates.stop();
        for (auto &entry : retired) entry.second();
    }

    // Runs fn on the packet thread and waits: packet-thread state is never shared.
    void on_packet_thread(std::function<void()> fn) {
        auto done = std::make_shared<std::promise<void>>();
        auto result = done->get_future();
        {
            std::lock_guard<std::mutex> lock(task_mutex);
            tasks.push_back([fn = std::move(fn), done] {
                try {
                    fn();
                    done->set_value();
                } catch (...) {
                    done->set_exception(std::current_exception());
                }
            });
        }
        ice.wake(Ice::control);
        result.get();
    }

    json packet_worker_stats() const {
        return {{"experiment", packet_wait_experiment.load()}, {"host_ns", host_now_ns()}, {"turns", packet_turns},
                {"timeouts", packet_timeouts}, {"signalled", packet_signals},
                {"wait_ms", double(packet_wait_ns) / 1e6}, {"work_ms", double(packet_work_ns) / 1e6},
                {"max_wait_ms", double(packet_max_wait_ns) / 1e6},
                {"max_overshoot_ms", double(packet_max_overshoot_ns) / 1e6},
                {"wait_limit_ms", double(packet_wait_limit_ns) / 1e6}, {"notifications", ice.wake_counts()},
                {"batch_ms", packet_batch_ms}, {"media_packets", media_packets}, {"media_batches", media_batches},
                {"max_batch_packets", media_max_batch},
                {"media_queue_ms", double(media_queue_ns) / 1e6},
                {"mean_media_queue_ms", media_packets ? double(media_queue_ns) / media_packets / 1e6 : 0},
                {"max_media_queue_ms", double(media_max_queue_ns) / 1e6}, {"network_queue", ice.queue_stats()}};
    }

    void packet_loop() {
        uint64_t turn_at = host_now_ns();
        uint64_t intentional_wait = 0;
        for (;;) {
            const uint64_t turn = host_now_ns();
            // Expected idle time is not a stall; processing and timeout
            // overshoot still count, including an OS/debugger suspension.
            packet_gap_ns.store(std::max(packet_gap_ns.load(std::memory_order_relaxed), turn - turn_at - intentional_wait), std::memory_order_relaxed);
            turn_at = turn;
            ++packet_turns;
            std::deque<std::function<void()>> run;
            {
                std::lock_guard<std::mutex> lock(task_mutex);
                run.swap(tasks);
            }
            for (auto &task : run) task();
            const auto now = std::chrono::steady_clock::now();
            while (!retired.empty() && retired.front().first <= now) retired.front().second(), retired.pop_front();
            if (stopping.load()) return;
            uint64_t batch = 0;
            for (Ice::Inbound in; ice.pop(in);) {
                if (is_rtp_media(in.data, in.size)) {
                    const uint64_t queued = host_now_ns() - in.host_ns;
                    ++batch, ++media_packets, media_queue_ns += queued;
                    media_max_queue_ns = std::max(media_max_queue_ns, queued);
                }
                receive(in.data, in.size, in.conn, in.host_ns);
            }
            if (batch) ++media_batches, media_max_batch = std::max(media_max_batch, batch);
            for (auto &slot : receivers)
                if (Receiver *s = slot.load()) {
                    s->send_nacks(ice), s->send_probe(ice);
                    if (const ConnId stalled = s->stalled_input(host_now_ns())) {
                        DuplicateObservation event;
                        event.reason = DuplicateObservation::Reason::stalled;
                        event.ssrc = s->ssrc(), event.conn = stalled;
                        event.arrival_ns = s->primary_progress_ns();
                        duplicates.push(event);
                    }
                }
            for (int i = 0; i < MaxCaptures; ++i)
                if (Sender *s = senders[i].load()) s->drain(capture_rings[i], clock);
            for (Ice::Inbound in; ice.pop_local(in);) receive(in.data, in.size, in.conn, in.host_ns);
            const uint64_t before_wait = host_now_ns();
            uint64_t limit = 2000000;
            bool batching = false;
            if (packet_wait_experiment.load(std::memory_order_relaxed)) {
                limit = 1000000000;  // no streams: the reporter/commands still wake us
                for (auto &slot : receivers)
                    if (Receiver *s = slot.load()) {
                        limit = std::min(limit, s->packet_wait_ns(before_wait));
                        batching = packet_batch_ms > 0;
                    }
                if (batching) limit = std::min(limit, uint64_t(packet_batch_ms) * 1000000);
            }
            // Pending repairs already cap the wait at 2 ms: RTP repairs then
            // wake immediately, just like NACKs, clock probes and commands.
            ice.batch_media(batching && limit > 2000000);
            if (!retired.empty()) {
                const auto remaining = std::chrono::duration_cast<std::chrono::nanoseconds>(retired.front().first - std::chrono::steady_clock::now()).count();
                limit = std::min(limit, uint64_t(std::max<int64_t>(0, remaining)));
            }
            packet_wait_limit_ns = limit;
            packet_work_ns += before_wait - turn;
            const bool signalled = ice.wait(std::chrono::nanoseconds(limit));
            const uint64_t waited = host_now_ns() - before_wait;
            intentional_wait = std::min(waited, limit);
            packet_wait_ns += waited;
            packet_max_wait_ns = std::max(packet_max_wait_ns, waited);
            packet_max_overshoot_ns = std::max(packet_max_overshoot_ns, waited - intentional_wait);
            if (signalled) ++packet_signals;
            else ++packet_timeouts;
        }
    }

    // A packet from an ICE connection: a NACK or clock query for one of our
    // captures, or media, a sender report or a clock answer for one of our
    // receivers (by SSRC: streams from many senders mix here). arrived: host ns.
    void receive(uint8_t *packet, int size, ConnId from, uint64_t arrived) {
        uint32_t ssrc = 0;
        const uint8_t *seqs = nullptr;
        int count = 0;
        if (parse_nack(packet, size, ssrc, seqs, count)) {
            if (Sender *s = find_sender(ssrc)) s->retransmit(seqs, count, from);
            else for (auto &slot : receivers)
                if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                    s->retransmit(ice, seqs, count, from);
                    break;
                }
            return;
        }
        if (Stamp t1, t2, t3; parse_probe_query(packet, size, ssrc, t1)) {
            // Answer at once, to this stream's receivers only.
            Sender *s = find_sender(ssrc);
            if (!s) {
                for (auto &slot : receivers)
                    if (Receiver *r = slot.load(); r && r->ssrc() == ssrc) {
                        r->forward_probe_query(ice, packet, size, from, t1);
                        return;
                    }
                return;
            }
            t2.host = int64_t(arrived), t3.host = int64_t(host_now_ns());
            if (!s || !s->serves(from) || !clock.map(uint64_t(t2.host), t2.session) || !clock.map(uint64_t(t3.host), t3.session)) return;
            uint8_t reply[ProbeReply];
            write_probe_reply(reply, ssrc, t1, t2, t3);
            ice.send(from, reply, sizeof(reply));
            return;
        }
        if (Stamp t1, t2, t3, t4{int64_t(arrived), 0}; parse_probe_reply(packet, size, ssrc, t1, t2, t3)) {
            if (!clock.map(arrived, t4.session)) return;
            for (auto &slot : receivers)
                if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                    if (!s->forward_probe_reply(ice, packet, size, from, t1)) s->receive_probe(t1, t2, t3, t4);
                    return;
                }
            return;
        }
        if (is_rtcp(packet, size)) {
            ssrc = read32(packet + 4);
            for (auto &slot : receivers)
                if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                    if (s->receive_report(packet, size, from)) {
                        s->follow_volume(session_volume);
                        s->forward(ice, packet, size, from, false);
                    }
                    return;
                }
            return;
        }
        if (!rtp_ssrc(packet, size, ssrc)) return;
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                DuplicateObservation observation;
                const ConnId previous = s->source_conn();
                if (s->receive(packet, size, from, arrived, observation)) {
                    s->forward(ice, packet, size, from, true);
                    if (previous != s->source_conn()) {
                        DuplicateObservation event;
                        event.reason = DuplicateObservation::Reason::source;
                        event.ssrc = s->ssrc(), event.conn = s->source_conn();
                        duplicates.push(event);
                    }
                }
                if (observation.reason != DuplicateObservation::Reason::none) duplicates.push(observation);
                return;
            }
    }

    // ---- Commands from Erlang --------------------------------------------------
    double recovery_fraction = 0.2;  // configured once by the Device, before streams start
    // Each area answers its own ops; an op no area knows is an error. A
    // measurement owns the output, so no stream may start while one runs.
    json command(const json &c) {
        const std::string op = c.at("op");
        for (auto area : {&Engine::clock_command, &Engine::measurement_command}) {
            json reply = (this->*area)(op, c);
            if (!reply.is_discarded()) return reply;
        }
        if (measurement.open && (op == "start_speaker" || op == "start_capture" || op == "record_start"))
            fail("local measurement in progress");
        for (auto area : {&Engine::stream_command, &Engine::diagnostics_command}) {
            json reply = (this->*area)(op, c);
            if (!reply.is_discarded()) return reply;
        }
        fail("unknown op " + op);
    }

    // The engine itself and its clock: setup, the Session clock map, the output correction.
    json clock_command(const std::string &op, const json &c) {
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
        if (op == "hello") return {{"version", 1}, {"codec", "flac"}, {"block_frames", Block}, {"bits", Bits}, {"output_backend", shell.output_backend()}, {"engine_host", shell.host()}};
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
            device.output_correction_ns.store(ns, std::memory_order_relaxed);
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

    // One local measurement (ba_local_calibration): sweeps per output, one recording.
    json measurement_command(const std::string &op, const json &c) {
        if (op == "local_open" || op == "speaker_open") {
            if (measurement.open || recorder.recording()) fail("another measurement or recording is active");
            return measurement.start(shell, out_rate.load(), c.value("all_outputs", false), op != "speaker_open");
        }
        if (op == "audio_devices") {
            json outputs = json::array();
            const auto inputs = shell.inputs();
            for (const auto &output : shell.outputs())
                outputs.push_back({{"name", output.name}, {"channels", output.channels}, {"onboard", output.onboard},
                                   {"bluetooth", output.bluetooth}, {"hdmi", output.hdmi}, {"id", output.id}});
            return {{"inputs", inputs}, {"outputs", outputs}, {"backend", shell.output_backend()}};
        }
        if (op == "output_volume") return {{"volume", shell.set_output_volume(std::clamp(c.at("volume").get<float>(), 0.f, 1.f))}};
        if (op == "local_result") return measurement.result();
        if (op == "local_play") return measurement.play(c);
        if (op == "local_switch") return measurement.switch_output(shell);
        if (op == "local_stop") {
            // A listener may have left while the sweep owned the output.
            // Re-opening a kept output must not lose the recording.
            const auto rehold = [this] { try { hold_output(output_held, output_kept); } catch (...) {} };
            try {
                auto result = measurement.stop(shell);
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
    json stream_command(const std::string &op, const json &c) {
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
            return shell.playback_step(direction);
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
                for (auto &slot : receivers)
                    if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                        fresh = s->fresh(host_now_ns());
                        break;
                    }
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
    json diagnostics_command(const std::string &op, const json &c) {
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
                for (auto &slot : receivers)
                    if (Receiver *s = slot.load(); s && s->ssrc() == c.at("ssrc").get<uint32_t>()) {
                        result = s->interrupt_audio(c.at("duration_ms").get<int>(), c.value("conn", ConnId(0)));
                        return;
                    }
                fail("no such received stream");
            });
            return result;
        }
        if (op == "stream_stats") {
            json out = {{"engine_host", shell.host()}, {"speakers", json::array()}, {"captures", json::array()},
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

    // ICE connections: Erlang names them, carries their descriptions, routes.
    json connect(const json &c) {
        ice.connect(c.at("conn"), c);
        return json::object();
    }

    // A start for a stream that already has a speaker replaces it: the newest
    // attempt owns the stream (an earlier start may have finished after its
    // caller gave up waiting).
    // A stream leaves the mix only after fading out: wait (control thread)
    // until its render has reached zero, at most a few callbacks long.
    void fade_out(Receiver *p) {
        p->playback().stop();
        for (int i = 0; i < 60 && out_rate.load() && !p->playback().silent(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }

    json start_speaker(const json &command) {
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

    json stop_speaker(uint32_t ssrc, const std::string &owner = {}) {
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
    json hold_output(bool hold, bool keep = false) {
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

    // Packet thread or control thread: senders only change on the packet thread.
    Sender *find_sender(uint32_t ssrc) {
        for (auto &slot : senders)
            if (Sender *s = slot.load(); s && s->ssrc() == ssrc) return s;
        return nullptr;
    }

    void capture(int slot, const float *in, uint32_t frames, uint64_t host_time_ns) {
        auto &ring = capture_rings[size_t(slot)];
        if (!ring.active.load(std::memory_order_acquire)) return;
        // Preserve stream clocks without publishing the local sweeps.
        if (measurement.open.load()) {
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

    // One more local source on air; several run at once, each in its own slot.
    static CaptureSource capture_source(const std::string &name) {
        if (name == "system") return CaptureSource::system;
        if (name == "mic") return CaptureSource::mic;
        if (name == "local") return CaptureSource::local;
        throw std::runtime_error("unsupported capture source " + name);
    }

    json start_capture(const json &c) {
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

    json stop_capture(uint32_t ssrc) {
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

    // Held connections: they get no stream, only resends a listener asks for.
    static std::vector<ConnId> standby(const json &c) { return c.value("standby", std::vector<ConnId>{}); }

    // The ICE connections (one per receiver) a capture is sent on.
    json route(uint32_t ssrc, std::vector<ConnId> conns, std::vector<ConnId> standby) {
        on_packet_thread([&] {
            Sender *s = find_sender(ssrc);
            if (!s) fail("no such capture stream");
            s->set_routes(std::move(conns), std::move(standby));
        });
        return json::object();
    }

    // All recovery inputs, including held connections, and the selected primary.
    json upstreams(uint32_t ssrc, std::vector<ConnId> conns, ConnId primary) {
        on_packet_thread([&] {
            for (auto &slot : receivers)
                if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) return s->set_upstreams(std::move(conns), primary);
            fail("no such receiver stream");
        });
        return json::object();
    }

    json forward_route(uint32_t ssrc, const std::string &owner, std::vector<ConnId> conns, std::vector<ConnId> standby = {}) {
        if (!owner.empty() && !conns.empty()) {
            auto owners = speaker_owners.find(ssrc);
            if (owners == speaker_owners.end() || !owners->second.count(owner)) fail("no such speaker owner");
        }
        on_packet_thread([&] {
            for (auto &slot : receivers)
                if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                    s->set_routes(owner, std::move(conns), std::move(standby));
                    return;
                }
            fail("no such receiver stream");
        });
        return json::object();
    }

    json receiver_index(uint32_t ssrc) {
        json result;
        on_packet_thread([&] {
            for (auto &slot : receivers)
                if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                    if (!s->fresh(host_now_ns())) fail("receiver has no fresh authenticated media");
                    result = {{"packet_index", s->packet_index()}, {"position", s->position()}};
                    return;
                }
            fail("no such receiver stream");
        });
        return result;
    }

    json volume(uint32_t ssrc, float gain) {
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) return s->playback().set_gain(gain), json::object();
        fail("no such speaker");
    }

    json delay(uint32_t ssrc, int64_t delay_ms) {
        if (delay_ms < 0 || delay_ms > MaxResponseMs) fail("delay must be 0-10000 ms");
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) return s->playback().set_delay(delay_ms), json::object();
        fail("no such speaker");
    }

    Shell::OutputKnob knob;  // control thread, as last read
    json output_details;     // read with the knob
    uint64_t knob_read_ns = 0;
    MachineLoad machine_load;  // control thread
    uint64_t machine_read_ns = 0;
    json levels() {
        json out = json::object();
        const uint64_t now = host_now_ns();
        // Read the OS knob independently of signal meters; it is a separate control.
        if (!knob_read_ns || now - knob_read_ns >= 1000000000)
            knob = shell.output_knob(), output_details = shell.output_details(), knob_read_ns = now;
        json level = nullptr;
        if (out_rate.load()) {
            if (auto measured = output_level.read(now); !measured.is_null()) {
                level = std::move(measured);
                const float gain = output_gain.load(std::memory_order_relaxed);
                level["mix_gain_cdb"] = std::lround(2000.0 * std::log10(gain));
                // The limiter's deepest cut since the last read; 0 when it never acted.
                level["limit_cdb"] = std::lround(2000.0 * std::log10(output_limit.exchange(1.0f, std::memory_order_relaxed)));
                if (const float peak = shell.endpoint_peak(); peak >= 0)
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
                    const float gain = shell.microphone_gain(inputs[i].load());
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
    json audio_counters() {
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

    json status() {
        json out = {{"engine_host", shell.host()}, {"clock_ready", clock.ready()}, {"playback_correction_ns", playback_correction()}, {"output_rate", out_rate.load()}, {"callbacks", callbacks.load()},
                    {"oversized_callbacks", oversized.load()}, {"speakers", json::array()}};
        on_packet_thread([&] { out["packet_worker"] = packet_worker_stats(); });
        for (auto &slot : receivers)
            if (Receiver *s = slot.load()) out["speakers"].push_back(s->status());
        out["captures"] = json::array();
        for (int i = 0; i < MaxCaptures; ++i)
            if (Sender *s = senders[i].load()) out["captures"].push_back(s->status(capture_rings[i]));
        return out;
    }

    // Test recorder (recorder.h): start/stop WAV capture of the speaker mix. Stopping
    // returns the figures and writes them next to the file as <path>.json.
    json record_start(const std::string &path) {
        if (!recorder.start(path)) fail(recorder.recording() ? "already recording" : "cannot create " + path);
        return json::object();
    }
    json record_stop() {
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

    // The owner is gone: release devices and streams; the next owner starts clean.
    void reset() {
        if (measurement.open) {
            try { measurement.stop(shell); } catch (const CommandError &) {}  // no owner for an incomplete result
        }
        if (recorder.recording()) record_stop();
        output_held = false;
        for (auto &slot : senders)
            if (Sender *s = slot.load()) stop_capture(s->ssrc());
        for (auto &slot : receivers)
            if (Receiver *p = slot.load()) stop_speaker(p->ssrc());
        if (out_rate.load()) device.stop_output(), out_rate.store(0);
        on_packet_thread([this] {
            ice.close_all();
        });
    }

    // Development check of crash reporting; Erlang's tests send this.
    [[noreturn]] static void crash(const std::string &kind) {
        if (kind == "exception") throw std::logic_error("requested test exception");
        if (kind == "thread") std::thread([] { throw std::logic_error("requested test exception on a thread"); }).join();
        if (kind == "abort") std::abort();
        volatile int *null = nullptr;
        *null = 1;
        std::abort();
    }
};

// Only the control thread changes membership. Callbacks take a read guard
// before loading pointers, never a lock. Removal waits off the audio thread.
constexpr size_t MaxSessions = 16;
std::array<std::atomic<Engine *>, MaxSessions> sessions{};
std::atomic<unsigned> readers{0};
struct ReadSessions {
    ReadSessions() { ++readers; }
    ~ReadSessions() { --readers; }
};

struct Device {
    DeviceIO io;
    explicit Device(Shell &shell) : io(shell) {}
    ~Device() {
        for (auto &slot : sessions)
            if (slot.load()) close(slot);
    }

    void close(std::atomic<Engine *> &slot) {
        Engine *session = slot.load();
        session->reset();  // fade while callbacks can still reach it
        slot.store(nullptr);
        while (readers.load()) std::this_thread::yield();
        delete session;
    }

    json command(uint64_t context, const json &c) {
        const std::string op = c.at("op");
        if (op == "choose_output") {  // the Device's, not one Session's
            io.shell.choose_output(c.at("output").get<std::string>());
            follow_output();
            return {{"default", io.shell.default_output()}};
        }
        std::atomic<Engine *> *free_slot = nullptr;
        std::atomic<Engine *> *found = nullptr;
        unsigned count = 0;
        for (auto &slot : sessions) {
            if (auto *session = slot.load()) {
                ++count;
                if (session->ice.context == context) found = &slot;
                else if (session->measurement.open && op == "hello") fail("local measurement in progress");
            } else if (!free_slot) free_slot = &slot;
        }
        if (!found) {
            if (op != "hello") fail("unknown audio context");
            if (!free_slot) fail("too many active audio Sessions");
            free_slot->store(new Engine(io, context));
            found = free_slot;
        }
        if (op == "close_context") {
            close(*found);
            return json::object();
        }
        if ((op == "local_open" || op == "speaker_open") && count > 1) fail("local measurement requires exclusive audio");
        json reply = found->load()->command(c);
        // The output may have changed during the round, which kept it.
        if (op == "local_stop") try { follow_output(); } catch (const std::runtime_error &) { emit({{"event", "outputs_changed"}}); }
        return reply;
    }

    void follow_output() {
        for (auto &slot : sessions)
            if (auto *session = slot.load(); session && session->measurement.open) return;
        const uint32_t rate = io.follow_output();
        for (auto &slot : sessions)
            if (auto *session = slot.load(); session && session->out_rate.load() && rate) session->out_rate.store(rate);
    }
};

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
}  // namespace

void emit(const json &event) {
    const std::string body = encode(event);
    const uint32_t n = uint32_t(body.size());
    const char header[4] = {char(n >> 24), char(n >> 16), char(n >> 8), char(n)};
    std::lock_guard<std::mutex> lock(out_mutex);
    if (out_fd < 0) return;
    write_exact(out_fd, header, 4);
    write_exact(out_fd, body.data(), n);
}

namespace {
Shell &start_engine(Shell &shell, const char *crash_file, bool null_output = false) {
    install_crash_handlers(crash_file);
    if (srtp_init() != srtp_err_status_ok) throw std::runtime_error("srtp_init failed");
    term_init();
    static NullOutputShell silent(shell);
    return null_output ? silent : shell;
}

// One owner's control connection, until it closes; then everything is released.
void serve(Shell &shell, int in, int out, const std::function<void()> &disconnected = {}, const std::string &token = {}) {
    audio_priority();
    std::vector<uint8_t> body;
    if (!token.empty()) {
        // Authenticate before attaching reporters or accepting engine commands.
        // The capability is exchanged only through the private App Group.
        uint8_t header[4];
        if (!read_exact(in, header, 4) || !read32(header) || read32(header) > 1024 * 1024) return;
        body.resize(read32(header));
        if (!read_exact(in, body.data(), body.size())) return;
        try {
            const json c = decode(body);
            if (c.value("op", "") != "hello" || c.value("token", "") != token || !c.contains("id")) return;
        } catch (...) { return; }
#if !defined(_WIN32)
        timeval timeout{};
        setsockopt(in, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
#endif
    }
    {
        std::lock_guard<std::mutex> lock(out_mutex);
        out_fd = out;
    }
    Device device(shell);
    // Publish bounded transport and playback counters to the Device without a
    // polling command. Snapshot on the packet thread; serialize outside it.
    std::atomic<bool> reporting{true};
    std::thread reporter([&] {
        while (reporting.load()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1000));
            if (!reporting.load()) break;
            report_sessions();
        }
    });
    bool first = !body.empty();
    for (;;) {
        if (!first) {
            uint8_t header[4];
            if (!read_exact(in, header, 4) || !read32(header) || read32(header) > 1024 * 1024) break;
            body.resize(read32(header));
            if (!read_exact(in, body.data(), body.size())) break;
        }
        first = false;
        const json c = decode(body);  // malformed control is a bug: crash
        json shown = c;
        if (shown.contains("key")) shown["key"] = "(redacted)";
        if (shown.contains("token")) shown["token"] = "(redacted)";
        remember_command(shown.dump(-1, ' ', false, json::error_handler_t::replace));
        const uint64_t context = c.value("context", uint64_t(0));
        json reply;
        try {
            reply = device.command(context, c);
            reply["event"] = "ok";
        } catch (const std::runtime_error &e) {  // command or OS refusal: reply; other faults crash
            reply = {{"event", "error"}, {"error", e.what()}};
        }
        reply["id"] = c.at("id");
        reply["op"] = c.at("op");
        emit_context(context, std::move(reply));
    }
    if (disconnected) disconnected();
    reporting.store(false);
    reporter.join();
    {
        std::lock_guard<std::mutex> lock(out_mutex);
        out_fd = -1;
    }
}
}  // namespace

int run(Shell &shell, int argc, const char **argv) {
    const char *crash_file = nullptr;
    bool null_output = false;
    for (int i = 1; i + 1 < argc; ++i) {
        if (!strcmp(argv[i], "--output")) {
            const std::string output = argv[i + 1];
            if (output != "null" && output != "device") throw std::runtime_error("unsupported output adapter " + output);
            null_output = output == "null";
        }
    }
    for (int i = 1; i + 1 < argc; ++i)
        if (!strcmp(argv[i], "--crash-file")) crash_file = argv[i + 1];
#if defined(_WIN32)
    DWORD parent_pid = 0;
    for (int i = 1; i + 1 < argc; ++i)
        if (!strcmp(argv[i], "--parent-pid")) parent_pid = std::stoul(argv[i + 1]);
    // Outlive the shell and Engine destructors, and exception unwinding.
    static ProcessLifetime lifetime(parent_pid);
    // The port's pipes carry binary frames; text mode would rewrite bytes 0x0A/0x1A.
    _setmode(0, _O_BINARY), _setmode(1, _O_BINARY);
#endif
    Shell &instance = start_engine(shell, crash_file, null_output);
#if defined(_WIN32)
    serve(instance, 0, 1, [&] { lifetime.disconnect(); });
#else
    serve(instance, 0, 1);  // until Erlang closes the port
#endif
    return 0;
}

#if !defined(_WIN32)
uint16_t serve_loopback(Shell &shell, const char *crash_file, const std::string &token) {
    const int listener = ::socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in a{};
    a.sin_family = AF_INET, a.sin_addr.s_addr = htonl(INADDR_LOOPBACK), a.sin_port = 0;
    socklen_t size = sizeof(a);
    if (listener < 0 || bind(listener, reinterpret_cast<sockaddr *>(&a), sizeof(a)) || listen(listener, 1) ||
        getsockname(listener, reinterpret_cast<sockaddr *>(&a), &size))
        throw std::runtime_error("engine control listener failed");
    Shell &instance = start_engine(shell, crash_file);
    std::thread([&instance, listener, token] {
        for (;;) {
            const int fd = accept(listener, nullptr, nullptr);
            if (fd < 0) continue;
            int on = 1;
#if defined(SO_NOSIGPIPE)  // Apple; Linux has no such option and uses no loopback engine
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
            // Bound an unauthenticated client's wait; ordinary controller reads
            // have no timeout, so a suspended app does not stop native media.
            timeval timeout{5, 0};
            if (!token.empty()) setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            serve(instance, fd, fd, {}, token);
            close(fd);
        }
    }).detach();
    return ntohs(a.sin_port);
}
#endif
}  // namespace ba

extern "C" void ba_engine_render_output(unsigned group, float *out, uint32_t frames, uint64_t host_time_ns) {
    memset(out, 0, size_t(frames) * ba::Channels * sizeof(float));
    ba::ReadSessions guard;
    for (auto &slot : ba::sessions)
        if (auto *e = slot.load(); e && e->measurement.open)
            e->measurement.render_extra(group, out, frames, host_time_ns);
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
        if (e->measurement.render(out, frames, host_time_ns)) return;
        const auto session_rate = e->out_rate.load();
        if (!session_rate) continue;
        rate = session_rate;
        float *buffer = e->rendered.data();
        if (frames <= ba::MaxCallback) std::fill_n(buffer, samples, 0.0f);
        render_session(e, buffer, frames, host_time_ns);
        if (frames > ba::MaxCallback) continue;
        bool audible = false;
        for (size_t i = 0; i < samples; ++i) {
            out[i] += buffer[i];
            audible |= buffer[i] != 0;
        }
        if (audible) ++playing;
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

// Measurement cpp helper entry points for platform sources (see measure.h).
extern "C" void ba_measure_buffer(int kind, uint32_t frames) {
    if (kind >= 0 && kind < ba::Measure::Kinds) ba::measure().buffer(ba::Measure::Kind(kind), frames, ba::host_now_ns());
}
extern "C" void ba_measure_pcm(const float *samples, uint32_t count) { ba::measure().pcm(samples, count); }
extern "C" void ba_measure_dropped(void) { ba::measure().dropped(); }
extern "C" void ba_measure_attach(void *shared, int reset) {
    static_assert(sizeof(ba::MeasureCounts) <= BA_FEED_BYTES, "feed block too small");
    ba::measure().attach(static_cast<ba::MeasureCounts *>(shared), reset != 0);
}
