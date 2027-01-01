// Internal state of one Session. Adapters only need engine.h.
#pragma once
#include "../playback/turns.h"
#include "device_io.h"
#include "common.h"
#include "../clock/session_clock.h"
#include "../adapters/shared/machine_load.h"
#include "../diagnostics/duplicate_reports.h"
#include "../capture/local_input.h"
#include "../transport/sender.h"
#include "../measurement/local_measurement.h"
#include "../mixer/mix.h"
#include <array>
#include <chrono>
#include <deque>
#include <functional>
#include <map>
#include <set>
#include <thread>

namespace ba {
constexpr int MaxReceivers = 8;

// One Session. SSRCs, connection IDs, timestamps and speaker owners are
// meaningful only inside this context.
struct Engine {
    DeviceIO &device;
    std::array<CaptureRing, MaxCaptures> capture_rings;
    std::array<std::atomic<int>, MaxCaptures> inputs;
    std::array<float, MaxCallback * Channels> rendered;
    Adapter &adapter;
    Clock clock;
    // Each Device's own, as measured for its output: added to the alignment.
    std::atomic<int64_t> output_correction_ns{0};
    // Alignment relative to this Session's reference, after hardware correction.
    std::atomic<int64_t> alignment_ns{0};
    // One volume for every stream (Receiver::follow_volume); negative: nobody has set it.
    std::atomic<float> session_volume{-1};
    int64_t playback_correction() const {
        return output_correction_ns.load(std::memory_order_relaxed) + alignment_ns.load(std::memory_order_relaxed);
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
    // Until then this Session's sound is silent at the speaker: a neighbour's
    // sweeps play. Streams go on underneath, so they return in time.
    std::atomic<uint64_t> hush_until_ns{0};
    Turns turns;  // applies the hush too
    // Other outputs open for a sound that plays on every speaker: their rates
    // by group, 0 when closed.
    std::array<std::atomic<uint32_t>, Turns::Groups> extra_rates{};
    bool extras_open = false;  // control thread
    void close_extras() {
        if (!extras_open) return;
        adapter.stop_extra_outputs();
        for (auto &r : extra_rates) r = 0;
        extras_open = false;
    }
    Recorder recorder;  // tests: the mix as the speaker gets it
    static_assert(std::atomic<float>::is_always_lock_free);
    std::atomic<float> output_gain{1.0f}, output_limit{1.0f};  // the mix's share, its deepest limit
    Mix mix;  // audio thread only
    std::atomic<uint64_t> callbacks{0}, oversized{0};
    // Where time goes missing (swarm_stall.erl shows it in chat): the longest gap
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
    double recovery_fraction = 0.2;  // configured once by the Device, before streams start
    Adapter::OutputKnob knob;  // control thread, as last read
    json output_details;     // read with the knob
    uint64_t knob_read_ns = 0;
    MachineLoad machine_load;  // control thread
    uint64_t machine_read_ns = 0;

    Engine(DeviceIO &io, uint64_t context);
    ~Engine();
    void reset();

    void on_packet_thread(std::function<void()> fn);
    json packet_worker_stats() const;
    void packet_loop();
    void receive(uint8_t *packet, int size, ConnId from, uint64_t arrived);
    Sender *find_sender(uint32_t ssrc);
    Receiver *find_receiver(uint32_t ssrc);

    json command(const json &c);
    json clock_command(const std::string &op, const json &c);
    json measurement_command(const std::string &op, const json &c);
    json stream_command(const std::string &op, const json &c);
    json diagnostics_command(const std::string &op, const json &c);
    static std::vector<ConnId> standby(const json &c);
    json record_start(const std::string &path);
    json record_stop();
    [[noreturn]] static void crash(const std::string &kind);

    json connect(const json &c);
    json route(uint32_t ssrc, std::vector<ConnId> conns, std::vector<ConnId> standby);
    json upstreams(uint32_t ssrc, std::vector<ConnId> conns, ConnId primary);
    json forward_route(uint32_t ssrc, const std::string &owner, std::vector<ConnId> conns, std::vector<ConnId> standby = {});
    json receiver_index(uint32_t ssrc);

    void replace_receiver(Receiver *old, std::unique_ptr<Receiver> next = nullptr);
    bool has_receivers() const;
    void open_output();
    void close_unused_output();
    json start_speaker(const json &command);
    json stop_speaker(uint32_t ssrc, const std::string &owner = {});
    json hold_output(bool hold, bool keep = false);
    json volume(uint32_t ssrc, float gain);
    json delay(uint32_t ssrc, int64_t delay_ms);

    static CaptureSource capture_source(const std::string &name);
    json start_capture(const json &c);
    void release_capture(int slot);
    json stop_capture(uint32_t ssrc);

    json levels();
    json audio_counters();
    json status();

    void capture(int slot, const float *in, uint32_t frames, uint64_t host_time_ns);
};
}  // namespace ba
