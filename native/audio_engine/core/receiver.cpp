#include "receiver.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>

namespace ba {
Receiver::Receiver(const json &c, const Clock &clock) : clock_(clock), ssrc_(c.at("ssrc")), playback_(c, clock) {
    initial_index_ = c.at("packet_index").get<uint64_t>();
    if (initial_index_ >= (uint64_t(1) << 48)) fail("invalid SRTP packet index");
    srtp_ = make_srtp(ssrc_, c.at("key").get<std::string>());
}

Receiver::~Receiver() {
    srtp_dealloc(srtp_);
}

void Receiver::set_routes(std::vector<ConnId> routes) {
    std::sort(routes.begin(), routes.end());
    routes.erase(std::unique(routes.begin(), routes.end()), routes.end());
    routes_ = std::move(routes);
}

void Receiver::forward(Ice &ice, const uint8_t *wire, int size, ConnId from) {
    for (ConnId route : routes_)
        if (route != from) ice.send(route, wire, size_t(size));
}

bool Receiver::receive(const uint8_t *wire, int size, ConnId from, uint64_t arrived, DuplicateObservation &observation) {
    const uint16_t seq = read16(wire + 2);
    if (!authenticated_ && !prime_srtp(srtp_, ssrc_, initial_index_, seq)) { ++rejected_; return false; }
    uint8_t packet[sizeof(Ice::Inbound::data)];
    memcpy(packet, wire, size_t(size));
    int clear_size = size;
    const srtp_err_status_t status = srtp_unprotect(srtp_, packet, &clear_size);
    auto &first = recent_[seq % recent_.size()];
    if (status == srtp_err_status_replay_fail || status == srtp_err_status_replay_old) {
        ++duplicates_;
        const auto reason = status == srtp_err_status_replay_fail
            ? DuplicateObservation::Reason::replay : DuplicateObservation::Reason::too_old;
        const bool matched = reason == DuplicateObservation::Reason::replay &&
            first.size == size && memcmp(first.wire, wire, size_t(size)) == 0;
        observation = {reason, ssrc_, read32(wire + 4), seq, uint16_t(size), from,
                       matched ? first.conn : 0, arrived, matched ? first.arrived : 0, matched, matched && first.timely};
        return false;
    }
    if (status != srtp_err_status_ok) { ++rejected_; return false; }
    authenticated_ = true;
    Rtp rtp;
    if (!parse_rtp(packet, clear_size, rtp)) { ++rejected_; return false; }
    memcpy(first.wire, wire, size_t(size));
    first.arrived = arrived, first.conn = from, first.size = size;
    // Authenticated by SRTP: this is where the stream comes from now (it may
    // change with the sender's network), and its sequence shows what is lost.
    source_ = from, has_source_ = true;
    loss_.received(rtp.seq);
    first.timely = playback_.buffer(rtp.timestamp, rtp.payload, rtp.payload_size);
    return true;
}

void Receiver::receive_report(uint8_t *packet, int size) {
    if (srtp_unprotect_rtcp(srtp_, packet, &size) != srtp_err_status_ok) return void(++rejected_);
    Report report;
    if (!parse_report(packet, size, report)) return;
    playback_.set_timeline(report.timestamp, report.session_ns - offset_ns_);
}

void Receiver::send_nacks(Ice &ice) {
    uint8_t packet[NackHeader + 2 * MaxNack];
    if (const size_t size = has_source_ ? loss_.due(ssrc_, packet) : 0) ice.send(source_, packet, size);
}

void Receiver::receive_probe(Stamp t1, Stamp t2, Stamp t3, Stamp t4) {
    probe_.add(t1, t2, t3, t4);
    int64_t estimate = 0;
    if (!probe_.offset(estimate) || std::llabs(estimate) > 3000000000ll) return;
    const int64_t away = estimate - offset_ns_;
    far_probes_ = std::llabs(away) > StepNs ? far_probes_ + 1 : 0;
    if (!offset_known_ || far_probes_ >= StepProbes) {
        if (offset_known_) offset_steps_.fetch_add(1, std::memory_order_relaxed);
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

json Receiver::take_response() {
    auto out = playback_.take_response();
    out["ssrc"] = ssrc_;
    return out;
}
}  // namespace ba
