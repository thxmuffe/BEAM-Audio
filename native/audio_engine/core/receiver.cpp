#include "receiver.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>

namespace ba {
Receiver::Receiver(const json &c, const Clock &clock) : clock_(clock), ssrc_(c.at("ssrc")), key_(c.at("key").get<std::string>()), rate_(c.at("rate")), playback_(c, clock), arrival_(rate_, c.value("recovery_fraction", 0.2)) {
    initial_index_ = c.at("packet_index").get<uint64_t>();
    if (initial_index_ >= (uint64_t(1) << 48)) fail("invalid SRTP packet index");
    packet_index_ = initial_index_;
    position_ = c.at("position").get<uint64_t>();
    srtp_ = make_srtp(ssrc_, key_);
}

Receiver::~Receiver() {
    srtp_dealloc(srtp_);
}

void Receiver::set_routes(const std::string &owner, std::vector<ConnId> routes, std::vector<ConnId> standby) {
    auto merge = [&](std::map<std::string, std::vector<ConnId>> &by_owner, std::vector<ConnId> &all, std::vector<ConnId> conns) {
        if (conns.empty()) by_owner.erase(owner);
        else by_owner[owner] = std::move(conns);
        all.clear();
        for (const auto &entry : by_owner) all.insert(all.end(), entry.second.begin(), entry.second.end());
        std::sort(all.begin(), all.end());
        all.erase(std::unique(all.begin(), all.end()), all.end());
    };
    merge(routes_by_owner_, routes_, std::move(routes));
    merge(standby_by_owner_, standby_, std::move(standby));
}

void Receiver::forward(Ice &ice, const uint8_t *wire, int size, ConnId from, bool audio) {
    for (ConnId route : routes_)
        if (route != from) ice.send(route, wire, size_t(size), audio);
}

void Receiver::retransmit(Ice &ice, const uint8_t *seqs, int count, ConnId from) {
    if (!std::binary_search(routes_.begin(), routes_.end(), from) && !std::binary_search(standby_.begin(), standby_.end(), from)) return;
    for (int i = 0; i < count; ++i) {
        const uint8_t *packet = nullptr;
        int size = 0;
        if (history_.find(read16(seqs + 2 * i), packet, size)) ice.send(from, packet, size_t(size));
        else diagnostics_.record(Incident::history_unavailable, 1, read16(seqs + 2 * i));
    }
}

bool Receiver::forward_probe_query(Ice &ice, const uint8_t *packet, int size, ConnId from, Stamp t1) {
    if (!has_source_ || source_ == from || !std::binary_search(routes_.begin(), routes_.end(), from)) return false;
    if (!ice.send(source_, packet, size_t(size))) return false;
    probe_routes_[next_probe_route_] = {t1, source_, from, host_now_ns() + 2000000000ull};
    next_probe_route_ = (next_probe_route_ + 1) % probe_routes_.size();
    return true;
}

bool Receiver::forward_probe_reply(Ice &ice, const uint8_t *packet, int size, ConnId from, Stamp t1) {
    const uint64_t now = host_now_ns();
    for (auto &route : probe_routes_) {
        if (route.expires > now && route.upstream == from && route.t1.host == t1.host && route.t1.session == t1.session) {
            if (std::binary_search(routes_.begin(), routes_.end(), route.downstream))
                ice.send(route.downstream, packet, size_t(size));
            route.expires = 0;
            return true;
        }
    }
    return false;
}

bool Receiver::receive(const uint8_t *wire, int size, ConnId from, uint64_t arrived, DuplicateObservation &observation) {
    if (from == interruption_.conn && arrived >= interruption_.start && arrived < interruption_.until) {
        if (!interruption_.first_drop) {
            interruption_.first_drop = arrived;
            interruption_.first_sequence = read16(wire + 2);
        }
        ++interruption_.dropped;
        return false;
    }
    const uint16_t seq = read16(wire + 2);
    if (!authenticated_ && !prime_srtp(srtp_, ssrc_, initial_index_, seq)) { ++rejected_; return false; }
    uint8_t packet[sizeof(Ice::Inbound::data)];
    memcpy(packet, wire, size_t(size));
    int clear_size = size;
    const srtp_err_status_t status = srtp_unprotect(srtp_, packet, &clear_size);
    auto &first = recent_[seq % recent_.size()];
    if (status == srtp_err_status_replay_fail || status == srtp_err_status_replay_old) {
        ++duplicates_;
        if (status == srtp_err_status_replay_old) diagnostics_.record(Incident::replay_too_old, 1, seq);
        const auto reason = status == srtp_err_status_replay_fail
            ? DuplicateObservation::Reason::replay : DuplicateObservation::Reason::too_old;
        const bool matched = reason == DuplicateObservation::Reason::replay &&
            first.size == size && memcmp(first.wire, wire, size_t(size)) == 0;
        observation = {reason, ssrc_, read32(wire + 4), seq, uint16_t(size), from,
                       matched ? first.conn : 0, arrived, matched ? first.arrived : 0, matched, matched && first.timely};
        return false;
    }
    if (status != srtp_err_status_ok) { ++rejected_; diagnostics_.record(Incident::authentication_rejected, 1, seq, int(status)); return false; }
    authenticated_ = true;
    Rtp rtp;
    if (!parse_rtp(packet, clear_size, rtp)) { ++rejected_; diagnostics_.record(Incident::format_rejected, 1, seq); return false; }
    last_received_ = arrived;
    const int64_t index = int64_t(packet_index_) + int16_t(uint16_t(rtp.seq - uint16_t(packet_index_)));
    if (index >= 0 && uint64_t(index) > packet_index_) packet_index_ = uint64_t(index);
    const int64_t position = int64_t(position_) + int32_t(rtp.timestamp - uint32_t(position_));
    if (position >= 0 && uint64_t(position) > position_) position_ = uint64_t(position);
    history_.keep(rtp.seq, wire, size);
    memcpy(first.wire, wire, size_t(size));
    first.arrived = arrived, first.conn = from, first.size = size;
    // Authenticated by SRTP: the newest packet shows where the stream comes
    // from now (it may change with the sender's network; a resend, which may
    // come from a held input, does not), and its sequence shows what is lost.
    const uint64_t recovered = loss_.recovered();
    const bool newest = loss_.received(rtp.seq);
    // A predicted gap can be filled by the next ordinary primary packet.
    // Count its progress even if it matched a request. Held copies must
    // neither mask a stalled primary nor take over before promotion.
    const bool repaired = loss_.recovered() != recovered;
    const bool primary = selected_ ? from == selected_ : from == source_ || !repaired;
    if (newest && primary) {
        if (has_source_ && source_ != from) {
            ++primary_changes_;
            diagnostics_.record(Incident::primary_changed, 1, rtp.timestamp, from);
        }
        if (!has_source_ || source_ != from) source_since_ = arrived;
        source_ = from, has_source_ = true;
        awaiting_primary_ = false;
        primary_progress_ = arrived;
        arrival_.received(rtp.seq, arrived, from);
    }
    if (from != source_ && repaired) {
        ++standby_recovered_;
        if (interruption_.first_drop && !interruption_.first_backup && from != interruption_.conn &&
            int16_t(uint16_t(rtp.seq - interruption_.first_sequence)) >= 0)
            interruption_.first_backup = arrived;
    }
    first.timely = playback_.buffer(rtp.timestamp, rtp.payload, rtp.payload_size);
    return true;
}

bool Receiver::receive_report(const uint8_t *wire, int size, ConnId from) {
    uint8_t packet[sizeof(Ice::Inbound::data)];
    memcpy(packet, wire, size_t(size));
    if (srtp_unprotect_rtcp(srtp_, packet, &size) != srtp_err_status_ok) { ++rejected_; return false; }
    Report report;
    if (!parse_report(packet, size, report)) return false;
    playback_.set_timeline(report.timestamp, report.session_ns - offset_ns_);
    // This Device's own broadcast already plays through the knob it reports.
    const float volume = from == LocalConn ? 1.0f : report.volume;
    // A sender may start before it has read its knob: that is no move.
    const int64_t now = host_now_ns();
    if (first_report_ns_ < 0) first_report_ns_ = now;
    volume_moved_ = volume != stream_volume_ && now - first_report_ns_ > 5'000'000'000;
    stream_volume_ = volume;
    playback_.set_volume(volume);
    return true;
}

void Receiver::follow_volume(std::atomic<float> &session) {
    if (volume_moved_) session.store(stream_volume_, std::memory_order_relaxed);
    if (const float v = session.load(std::memory_order_relaxed); v >= 0) playback_.set_volume(v);
}

// Original packet progress drives promotion, independently of repaired packets.
double Receiver::recovery_cap() const {
    const int64_t delta = int16_t(uint16_t(arrival_.sequence() + 1 - uint16_t(packet_index_)));
    const uint32_t timestamp = uint32_t(int64_t(position_) + delta * Block);
    const double gap = arrival_.gap_ns(host_now_ns());
    return gap + double(playback_.remaining_ns(timestamp)) - (retry_ms_ + 4) * 1e6;
}

static constexpr uint64_t PrimarySilenceNs = 2000000000ull;

// Only managed network primaries participate in route decisions. The
// packet thread samples them together, independently of playback and repairs.
void Receiver::append_primary_progress(json &rows) const {
    if (!selected_ || selected_ == LocalConn) return;
    const auto delay = playback_.delay_ms();
    rows.push_back({{"ssrc", ssrc_}, {"conn", selected_}, {"primary_progress_ns", primary_progress_},
                    {"delay_ms", delay}, {"silence_limit_ns", PrimarySilenceNs}, {"stall_after_ns", awaiting_primary_ ? 0 : arrival_.stall_after_ns(delay)}});
}

ConnId Receiver::stalled_input(uint64_t now) {
    const ConnId primary = selected_ ? selected_ : source_;
    if (!primary || primary == LocalConn || now < next_stall_report_) return 0;
    // Until the selected input has enough consecutive arrivals for jitter
    // training, use the same two-second freshness limit as the media worker.
    // A held path's repairs do not advance the primary progress clock.
    const bool silent = selected_ && now >= primary_progress_ && now - primary_progress_ >= PrimarySilenceNs;
    if (!silent && (awaiting_primary_ || !arrival_.stalled(now, playback_.delay_ms()))) return 0;
    diagnostics_.record(Incident::primary_stalled, 1, position_, primary);
    next_stall_report_ = now + 250000000;
    return primary;
}

uint64_t Receiver::packet_wait_ns(uint64_t now) const {
    uint64_t wait = arrival_.wait_ns(now, playback_.delay_ms(), has_source_ ? recovery_cap() : 1e30);
    if (loss_.pending()) wait = std::min(wait, uint64_t(2000000));
    if (has_source_ && next_probe_ns_ > now) wait = std::min(wait, next_probe_ns_ - now);
    return wait;
}

// Ask the source, then other inputs, with bounded RTT-timed retry rounds.
void Receiver::send_nacks(Ice &ice) {
    if (!has_source_) return;
    const uint16_t predicted = uint16_t(arrival_.sequence() + arrival_.overdue(host_now_ns(), playback_.delay_ms(), recovery_cap()));
    const int ahead = int16_t(uint16_t(predicted - uint16_t(packet_index_)));
    if (ahead > 0) overdue_packets_ += loss_.expect(uint16_t(packet_index_), unsigned(ahead));
    std::vector<ConnId> asked{source_};
    for (ConnId conn : upstreams_)
        if (conn != source_) asked.push_back(conn);
    uint8_t packet[NackHeader + 2 * MaxNack];
    for (size_t attempt = 0; attempt < asked.size(); ++attempt)
        if (const size_t size = loss_.due(ssrc_, packet, int(attempt), int(asked.size()), retry_ms_, int(playback_.delay_ms()),
                [&](uint16_t seq) {
                    const int64_t pos = int64_t(position_) + int16_t(uint16_t(seq - uint16_t(packet_index_))) * int64_t(Block);
                    return playback_.remaining_ns(uint32_t(pos));
                })) ice.send(asked[attempt], packet, size);
}

void Receiver::receive_probe(Stamp t1, Stamp t2, Stamp t3, Stamp t4) {
    probe_.add(t1, t2, t3, t4);
    const int64_t rtt = (t4.host - t1.host) - (t3.host - t2.host);
    if (rtt >= 0 && rtt <= 2000000000)
        retry_ms_ = int(std::clamp<int64_t>((rtt * 2 + 999999) / 1000000, 5, 100));
    int64_t estimate = 0;
    if (!probe_.offset(estimate) || std::llabs(estimate) > 3000000000ll) return;
    const int64_t away = estimate - offset_ns_;
    far_probes_ = std::llabs(away) > StepNs ? far_probes_ + 1 : 0;
    if (!offset_known_ || far_probes_ >= StepProbes) {
        if (offset_known_) {
            offset_steps_.fetch_add(1, std::memory_order_relaxed);
            diagnostics_.record(Incident::source_clock_step, 1, position_, away);
        }
        offset_ns_ = estimate, far_probes_ = 0;
    } else {
        offset_ns_ += std::clamp(away, -MaxSlewNs, MaxSlewNs);
    }
    offset_known_ = true;
    offset_shown_ns_.store(offset_ns_, std::memory_order_relaxed);
}

void Receiver::send_probe(Ice &ice) {
    Stamp t1{int64_t(host_now_ns()), 0};
    if (!has_source_ || uint64_t(t1.host) < next_probe_ns_ || !clock_.map(uint64_t(t1.host), t1.session)) return;
    next_probe_ns_ = uint64_t(t1.host) + 250000000ull;
    uint8_t packet[ProbeQuery];
    write_probe_query(packet, ssrc_, t1);
    ice.send(source_, packet, sizeof(packet));
}

json Receiver::interrupt_audio(int duration_ms, ConnId conn) {
    if (duration_ms < 1 || duration_ms > 5000) fail("use an interruption of 1–5000 ms");
    if (!conn) {
        if (!has_source_ || upstreams_.size() < 2) fail("primary and backup inputs required");
        conn = source_;
    } else if (std::find(upstreams_.begin(), upstreams_.end(), conn) == upstreams_.end()) {
        fail("no such stream input");
    }
    if (host_now_ns() < interruption_.until) fail("audio interruption already active");
    const uint64_t now = host_now_ns();
    interruption_ = {conn, now, now + uint64_t(duration_ms) * 1000000, 0, 0, 0, 0};
    return interruption_status();
}

json Receiver::interruption_status() const {
    return {{"conn", interruption_.conn}, {"start_ns", interruption_.start}, {"until_ns", interruption_.until},
            {"first_drop_ns", interruption_.first_drop}, {"first_backup_ns", interruption_.first_backup},
            {"dropped_packets", interruption_.dropped}, {"active", host_now_ns() < interruption_.until}};
}

json Receiver::stream_status() {
    auto out = counters();
    out["arrival"] = arrival_.status(host_now_ns(), playback_.delay_ms(), recovery_cap());
    out["source_conn"] = has_source_ ? json(source_) : json(nullptr);
    out["selected_conn"] = selected_ ? json(selected_) : json(nullptr);
    out["fresh"] = fresh(host_now_ns());
    out["last_response"] = last_response_;
    out["source_since_ns"] = has_source_ ? json(source_since_) : json(nullptr);
    out["upstreams"] = upstreams_;
    out["rate"] = rate_;
    out["overdue_packets"] = overdue_packets_;
    out["delay_ms"] = playback_.delay_ms();
    out["interruption"] = interruption_status();
    return out;
}

json Receiver::status() {
    json timing = probe_.summary();
    timing["applied_offset_us"] = offset_shown_ns_.load(std::memory_order_relaxed) / 1000;
    timing["applied_steps"] = offset_steps_.load(std::memory_order_relaxed);
    auto out = playback_.status();
    out["ssrc"] = ssrc_;
    out["duplicates"] = duplicates_.load();
    out["rejected"] = out.at("rejected").get<uint64_t>() + rejected_.load();
    out["nacks"] = loss_.nacks();
    out["recovered"] = loss_.recovered();
    out["timing"] = std::move(timing);
    return out;
}

json Receiver::counters() const {
    auto out = playback_.counters();
    out["receiver_started_ns"] = receiver_started_ns_;
    out["ssrc"] = ssrc_;
    out["retry_requests"] = loss_.requested();
    out["recovered"] = loss_.recovered();
    out["standby_recovered"] = standby_recovered_.load();
    out["primary_changes"] = primary_changes_.load();
    out["rate"] = rate_;
    out["delay_ms"] = playback_.delay_ms();
    // The sender's clock as applied; wrong by at most half the fastest round trip.
    if (offset_known_) {
        out["sender_clock_us"] = offset_shown_ns_.load(std::memory_order_relaxed) / 1000;
        const json timing = probe_.summary();
        if (timing.contains("rtt_min_us")) out["sender_rtt_us"] = timing.at("rtt_min_us");
    }
    auto incidents = diagnostics_.snapshot();
    incidents.update(playback_.diagnostics.snapshot());
    incidents.update(loss_.diagnostics.snapshot());
    out["incidents"] = std::move(incidents);
    return out;
}

json Receiver::take_response() {
    auto out = playback_.take_response();
    if (out.at("count") != 0) {
        last_response_ = out;
        last_response_["host_ns"] = host_now_ns();
    }
    out["ssrc"] = ssrc_;
    return out;
}
}  // namespace ba
