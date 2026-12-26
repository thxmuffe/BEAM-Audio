#include "recovery.h"

#include <cstring>
#include <algorithm>
#include <cmath>

#include "net.h"

namespace ba {
bool LossTracker::received(uint16_t seq) {
    if (highest_ < 0) {
        highest_ = seq;
        return true;
    }
    const int64_t ext = highest_ + int16_t(uint16_t(seq - uint16_t(highest_)));
    if (ext > highest_) {
        if (ext - highest_ - 1 > MaxPending)
            diagnostics.record(Incident::recovery_queue_limit, uint64_t(ext - highest_ - 1 - MaxPending), highest_ + 1);
        expect(uint16_t(std::max(highest_, ext - MaxPending - 1)), unsigned(std::min<int64_t>(ext - highest_ - 1, MaxPending)));
        // A predicted packet can arrive as the newest real packet.
        for (auto it = lost_.begin(); it != lost_.end(); ++it)
            if (it->seq == ext) { lost_.erase(it); ++recovered_; diagnostics.record(Incident::recovery_received, 1, ext); break; }
        highest_ = ext;
        while (lost_.size() > MaxPending) { diagnostics.record(Incident::recovery_queue_limit, 1, lost_.front().seq); lost_.pop_front(); }
        return true;
    }
    for (auto it = lost_.begin(); it != lost_.end(); ++it)
        if (it->seq == ext) {
            lost_.erase(it);
            ++recovered_; diagnostics.record(Incident::recovery_received, 1, ext);
            break;
        }
    return false;
}

unsigned LossTracker::expect(uint16_t last, unsigned count) {
    if (highest_ < 0) return 0;
    const int64_t start = highest_ + int16_t(uint16_t(last - uint16_t(highest_)));
    unsigned added = 0;
    const int64_t first = std::max({start, highest_, scheduled_through_}) + 1;
    const int64_t end = start + std::min<unsigned>(count, MaxPending);
    for (int64_t seq = first; seq <= end; ++seq) {
        lost_.push_back({seq, {}, 0});
        scheduled_through_ = seq;
        ++added;
    }
    while (lost_.size() > MaxPending) { diagnostics.record(Incident::recovery_queue_limit, 1, lost_.front().seq); lost_.pop_front(); }
    if (added) diagnostics.record(Incident::packet_gap, added, first);
    return added;
}

void Arrival::received(uint16_t seq, uint64_t at, uint32_t conn) {
    if (started_ && conn == conn_ && uint16_t(seq - sequence_) == 1 && at >= at_) {
        // RFC 3550's 1/16 smoothing of variation in transit time.
        jitter_ns_ += (std::abs(double(at - at_) - expected_ns_) - jitter_ns_) / 16;
        ++samples_;
    } else if (!started_ || conn != conn_) {
        jitter_ns_ = 0;
        samples_ = 0;
        first_at_ = newest_at_ = at, newest_ = seq, span_ = 0;
    }
    // Average cadence since this source began: bursts and reordering cancel out.
    if (int16_t(seq - newest_) > 0 && at >= newest_at_) span_ += uint16_t(seq - newest_), newest_ = seq, newest_at_ = at;
    sequence_ = seq, at_ = at, conn_ = conn, started_ = true;
}

double Arrival::allowance(int64_t delay_ms, double cap_ns) const {
    // Preferred response-time fraction, allowing normal jitter. Keep enough
    // history for the gap when a continuous backup is subsequently promoted.
    const double target = std::max(double(delay_ms) * 1e6 * fraction_, expected_ns_ + 4 * jitter_ns_);
    return std::max(0.0, std::min({target, cap_ns, (MaxPending - 4) * expected_ns_}));
}

unsigned Arrival::overdue(uint64_t now, int64_t delay_ms, double cap_ns) const {
    if (!started_ || samples_ < 16 || now < at_) return 0;
    const double gap = double(now - at_), elapsed = gap - allowance(delay_ms, cap_ns);
    if (elapsed < 0 || gap < expected_ns_) return 0;
    const uint64_t produced = uint64_t(gap / expected_ns_);
    return unsigned(std::min(produced, uint64_t(elapsed / expected_ns_) + 1) & 0xffff);
}

uint64_t Arrival::stall_after_ns(int64_t delay_ms) const {
    if (!started_ || samples_ < 16) return 0;
    return uint64_t(std::ceil(2 * std::max(expected_ns_, allowance(delay_ms, 1e30))));
}

bool Arrival::stalled(uint64_t now, int64_t delay_ms) const {
    const auto limit = stall_after_ns(delay_ms);
    return limit && gap_ns(now) >= limit;
}

uint64_t Arrival::wait_ns(uint64_t now, int64_t delay_ms, double cap_ns) const {
    // Zero disables the extra wait; retain the established recovery polling.
    if (fraction_ == 0) return 2000000;
    double wait = double(delay_ms) * 1e6 * fraction_ / 2;
    if (started_ && samples_ >= 16) {
        const double until = std::max(expected_ns_, allowance(delay_ms, cap_ns)) - gap_ns(now);
        // Once overdue, keep the established 2 ms recovery checks.
        wait = std::min(wait, until > 0 ? until : 2000000.0);
    }
    return uint64_t(std::max(1.0, std::ceil(wait)));
}

json Arrival::status(uint64_t now, int64_t delay_ms, double cap_ns) const {
    return {{"samples", samples_}, {"expected_interval_ms", expected_ns_ / 1e6},
            {"mean_interval_ms", (span_ ? double(newest_at_ - first_at_) / span_ : expected_ns_) / 1e6}, {"jitter_ms", jitter_ns_ / 1e6},
            {"gap_ms", started_ && now >= at_ ? double(now - at_) / 1e6 : 0},
            {"recovery_fraction", fraction_}, {"overdue_after_ms", allowance(delay_ms, cap_ns) / 1e6}};
}

size_t LossTracker::due(uint32_t ssrc, uint8_t *packet, int attempt, int attempts,
                        int retry_ms, int budget_ms, const std::function<int64_t(uint16_t)> &remaining_ns, Time now) {
    if (lost_.empty()) return 0;
    if (attempts <= 0) return 0;
    memcpy(packet, "BANK", 4);
    for (int i = 0; i < 4; ++i) packet[4 + i] = uint8_t(ssrc >> (24 - 8 * i));
    uint16_t count = 0;
    for (auto it = lost_.begin(); it != lost_.end() && count < MaxNack;) {
        const bool waited = now - it->asked >= std::chrono::milliseconds(retry_ms);
        if (it->tries >= 16 || now - it->created >= std::chrono::milliseconds(budget_ms) ||
            (remaining_ns && remaining_ns(uint16_t(it->seq)) <= int64_t(retry_ms) * 1000000)) {
            diagnostics.record(it->tries >= 16 ? Incident::recovery_attempt_limit : Incident::recovery_deadline, 1, it->seq);
            it = lost_.erase(it);
            continue;
        }
        if (it->tries % attempts == attempt && (it->tries == 0 || waited)) {
            packet[NackHeader + 2 * count] = uint8_t(it->seq >> 8), packet[NackHeader + 1 + 2 * count] = uint8_t(it->seq);
            ++count, ++it->tries, it->asked = now;
        }
        ++it;
    }
    if (!count) return 0;
    packet[8] = uint8_t(count >> 8), packet[9] = uint8_t(count);
    ++nacks_;
    requested_ += count;
    diagnostics.record(Incident::recovery_requested, count);
    return NackHeader + 2 * size_t(count);
}

void History::keep(uint16_t seq, const uint8_t *data, int size) {
    auto &kept = (*sent_)[seq % sent_->size()];
    kept.seq = seq, kept.size = size;
    memcpy(kept.data, data, size_t(size));
}

bool History::find(uint16_t seq, const uint8_t *&data, int &size) const {
    const auto &kept = (*sent_)[seq % sent_->size()];
    if (!kept.size || kept.seq != seq) return false;
    data = kept.data, size = kept.size;
    return true;
}

bool parse_nack(const uint8_t *packet, int size, uint32_t &ssrc, const uint8_t *&seqs, int &count) {
    if (size < int(NackHeader) || memcmp(packet, "BANK", 4)) return false;
    ssrc = read32(packet + 4), count = read16(packet + 8), seqs = packet + NackHeader;
    return count <= MaxNack && size >= int(NackHeader) + 2 * count;
}
}  // namespace ba
