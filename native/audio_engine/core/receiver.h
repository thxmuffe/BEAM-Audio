// Receive an SRTP stream, track its packet origins and recover losses.
// The current engine attaches local playback to each received stream.
#pragma once
#include <array>
#include <atomic>
#include <map>
#include <vector>

#include "ice.h"
#include "net.h"
#include "playback.h"
#include "recovery.h"

namespace ba {
struct DuplicateObservation {
    enum class Reason { none, replay, too_old, stalled, source };
    Reason reason = Reason::none;
    uint32_t ssrc = 0, timestamp = 0;
    uint16_t sequence = 0, size = 0;
    ConnId conn = 0, first_conn = 0;
    uint64_t arrival_ns = 0, first_arrival_ns = 0;
    bool matched = false;
    bool first_timely = false;
};

// One volume for every stream. set: what the Session agreed (ba_session_volume),
// negative when nobody has set one; own: this Device already plays through the
// knob that set it. moved: a sender's knob just moved, heard at once in its
// report. That counts only until the Session has had time to say the same, so
// one wrong report cannot stay in force.
class SessionVolume {
public:
    void set(float volume, bool own) { own_ = own, set_ = volume, until_ns_ = 0; }
    void moved(float volume, int64_t now) { live_ = volume, until_ns_ = now + 3'000'000'000; }
    float at(int64_t now) const { return !own_ && now < until_ns_ ? live_ : set_; }

private:
    std::atomic<float> set_{-1}, live_{-1};
    std::atomic<bool> own_{false};
    std::atomic<int64_t> until_ns_{0};
};

class Receiver {
   public:
    Receiver(const json &command, const Clock &clock);
    ~Receiver();
    Receiver(const Receiver &) = delete;
    Receiver &operator=(const Receiver &) = delete;

    uint32_t ssrc() const { return ssrc_; }
    bool matches(const json &command) const { return key_ == command.at("key").get<std::string>() && rate_ == command.at("rate").get<uint32_t>(); }
    bool fresh(uint64_t now) const { return authenticated_ && now >= last_received_ && now - last_received_ < 2000000000ull; }
    uint64_t packet_index() const { return packet_index_; }
    uint64_t position() const { return position_; }
    Playback &playback() { return playback_; }
    // Packet thread: preserve the wire bytes so a replay can be matched to
    // a packet which passed SRTP authentication, even on another connection.
    // Returns true only for a newly authenticated and parsed packet.
    bool receive(const uint8_t *wire, int size, ConnId from, uint64_t arrived, DuplicateObservation &observation);
    // Packet thread: outputs explicitly configured for this received stream.
    void set_routes(const std::string &owner, std::vector<ConnId> routes, std::vector<ConnId> standby);
    // Packet thread: every connection this stream arrives on, held ones too.
    void set_upstreams(std::vector<ConnId> conns, ConnId primary = 0) {
        upstreams_ = std::move(conns);
        if (primary != selected_) {
            awaiting_primary_ = primary != 0;
            primary_progress_ = host_now_ns();
        }
        selected_ = primary;
    }
    void forward(Ice &ice, const uint8_t *wire, int size, ConnId from, bool audio);
    bool forward_probe_query(Ice &ice, const uint8_t *packet, int size, ConnId from, Stamp t1);
    bool forward_probe_reply(Ice &ice, const uint8_t *packet, int size, ConnId from, Stamp t1);
    void retransmit(Ice &ice, const uint8_t *seqs, int count, ConnId from);
    // Packet thread: an SRTCP packet for this SSRC: the sender's report.
    bool receive_report(const uint8_t *wire, int size, ConnId from);
    // Packet thread, after each report. One volume for every stream: a sender
    // that moves its knob sets it for all of them. Negative: nobody has.
    void follow_volume(SessionVolume &session);
    // Packet thread: ask the sender again for packets still missing.
    void send_nacks(Ice &ice);
    // Packet thread: every 250 ms, ask the sender for its clocks (net.h).
    void send_probe(Ice &ice);
    // Packet thread: the sender's answer, received at t4. It moves the offset
    // applied to the sender's reports (see offset_ns_).
    void receive_probe(Stamp t1, Stamp t2, Stamp t3, Stamp t4);
    ConnId source_conn() const { return source_; }
    // The selected connection can stall before ever becoming source_.
    uint64_t primary_progress_ns() const { return primary_progress_; }
    void append_primary_progress(json &rows) const;
    ConnId stalled_input(uint64_t now);
    uint64_t packet_wait_ns(uint64_t now) const;
    json interrupt_audio(int duration_ms, ConnId conn = 0);  // selected input, or current primary
    json stream_status();  // packet thread: arrival measurements and playback counters
    json status();
    json counters() const;
    json take_response();

   private:
    Diagnostics diagnostics_;
    const Clock &clock_;
    uint32_t ssrc_;
    const uint64_t receiver_started_ns_ = host_now_ns();
    const std::string key_;
    const uint32_t rate_;
    // Packet thread: the volume in the last sender report; negative before one.
    float stream_volume_ = -1;
    int64_t first_report_ns_ = -1;
    bool volume_moved_ = false;
    Playback playback_;
    srtp_t srtp_ = nullptr;
    uint64_t initial_index_ = 0;
    uint64_t packet_index_ = 0, position_ = 0;
    uint64_t last_received_ = 0;
    bool authenticated_ = false;  // packet thread; never reset an established replay window
    // Receivers for the same SSRC share this engine stream; their route sets
    // are independent. Send each packet once per downstream connection.
    std::map<std::string, std::vector<ConnId>> routes_by_owner_, standby_by_owner_;  // packet thread
    std::vector<ConnId> routes_, standby_;  // standby: held downstreams, resends only
    History history_;  // authenticated packets available for downstream recovery
    struct ProbeRoute { Stamp t1; ConnId upstream = 0, downstream = 0; uint64_t expires = 0; };
    std::array<ProbeRoute, 64> probe_routes_{};
    size_t next_probe_route_ = 0;
    struct RecentPacket {
        uint8_t wire[sizeof(Ice::Inbound::data)];
        uint64_t arrived = 0;
        ConnId conn = 0;
        int size = 0;
        bool timely = false;
    };
    std::array<RecentPacket, 128> recent_{};  // packet thread, indexed by RTP sequence
    // Recovery (packet thread only): where the stream arrives from, and what is lost.
    ConnId source_ = 0, selected_ = 0;
    bool awaiting_primary_ = false;
    uint64_t primary_progress_ = 0;
    uint64_t source_since_ = 0;  // when source_ became the source (host clock)
    bool has_source_ = false;
    std::vector<ConnId> upstreams_;
    LossTracker loss_;
    uint64_t next_stall_report_ = 0;
    int retry_ms_ = 30;  // updated from native clock-probe round trips
    Arrival arrival_;
    double recovery_cap() const;
    uint64_t overdue_packets_ = 0;
    // Last nonempty response window, retained for owner diagnostics only.
    json last_response_ = nullptr;
    struct Interruption {
        ConnId conn = 0;
        uint64_t start = 0, until = 0, first_drop = 0, first_backup = 0, dropped = 0;
        uint16_t first_sequence = 0;
    } interruption_;
    json interruption_status() const;
    // Two-way clock measurement with the sender (PLAN "Playback clock").
    // offset_ns_: the sender's Session clock minus this one's, subtracted from
    // its reports so the stream is placed on this Device's clock rather than
    // on both Devices' UTC readings. The first estimate applies at once. Later
    // ones move by at most MaxSlewNs per probe, which the rate servo follows
    // without re-positioning; an estimate further away than the engine's
    // re-position threshold (JumpSeconds) for StepProbes probes in a row
    // applies at once, as one re-position, like any other large timing error.
    static constexpr int64_t MaxSlewNs = 250000;
    static constexpr int64_t StepNs = int64_t(JumpSeconds * 1e9);
    static constexpr int StepProbes = 4;
    ProbeStats probe_;
    uint64_t next_probe_ns_ = 0;  // packet thread
    bool offset_known_ = false;   // packet thread
    int64_t offset_ns_ = 0;       // packet thread
    int far_probes_ = 0;          // packet thread: estimates beyond StepNs in a row
    std::atomic<int64_t> offset_shown_ns_{0};
    std::atomic<uint64_t> offset_steps_{0};
    std::atomic<uint64_t> duplicates_{0}, rejected_{0};
    std::atomic<uint64_t> primary_changes_{0};  // times the continuous source switched to another input
    std::atomic<uint64_t> standby_recovered_{0};  // lost packets recovered over another input than the source
};
}  // namespace ba
