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
        expect(uint16_t(std::max(highest_, ext - MaxNack - 1)), unsigned(std::min<int64_t>(ext - highest_ - 1, MaxNack)));
        // A predicted packet can arrive as the newest real packet.
        for (auto it = lost_.begin(); it != lost_.end(); ++it)
            if (it->seq == ext) { lost_.erase(it); ++recovered_; break; }
        highest_ = ext;
        while (lost_.size() > 256) lost_.pop_front();
        return true;
    }
    for (auto it = lost_.begin(); it != lost_.end(); ++it)
        if (it->seq == ext) {
            lost_.erase(it);
            ++recovered_;
            break;
        }
    return false;
}

unsigned LossTracker::expect(uint16_t last, unsigned count) {
    if (highest_ < 0) return 0;
    const int64_t start = highest_ + int16_t(uint16_t(last - uint16_t(highest_)));
    unsigned added = 0;
    for (unsigned i = 1; i <= std::min<unsigned>(count, MaxNack); ++i) {
        const int64_t seq = start + i;
        if (seq <= highest_) continue;
        if (std::none_of(lost_.begin(), lost_.end(), [seq](const Missing &m) { return m.seq == seq; })) {
            lost_.push_back({seq, {}, 0});
            ++added;
        }
    }
    while (lost_.size() > 256) lost_.pop_front();
    return added;
}

void Arrival::received(uint16_t seq, uint64_t at, uint32_t conn) {
    if (started_ && conn == conn_ && uint16_t(seq - sequence_) == 1 && at >= at_) {
        const double interval = double(at - at_);
        mean_ns_ += (interval - mean_ns_) / 16;
        // RFC 3550's 1/16 smoothing of variation in transit time.
        jitter_ns_ += (std::abs(interval - expected_ns_) - jitter_ns_) / 16;
        ++samples_;
    } else if (!started_ || conn != conn_) {
        mean_ns_ = expected_ns_;
        jitter_ns_ = 0;
        samples_ = 0;
    }
    sequence_ = seq, at_ = at, conn_ = conn, started_ = true;
}

double Arrival::allowance(int64_t delay_ms) const {
    // Leave most of the Session response budget for the existing NACK rounds.
    const double budget = std::max(0.0, double(delay_ms) * 1e6 / 4);
    return std::min(budget, std::max(3 * expected_ns_, mean_ns_ + 4 * jitter_ns_));
}

unsigned Arrival::overdue(uint64_t now, int64_t delay_ms) const {
    if (!started_ || samples_ < 16 || now < at_) return 0;
    const double elapsed = double(now - at_) - allowance(delay_ms);
    return elapsed >= expected_ns_ ? unsigned(uint64_t(elapsed / expected_ns_) & 0xffff) : 0;
}

bool Arrival::stalled(uint64_t now, int64_t delay_ms) const {
    const double limit = std::max(4 * expected_ns_, std::min(double(delay_ms) * 5e5, 100000000.0));
    return started_ && samples_ >= 16 && now >= at_ && double(now - at_) >= limit;
}

json Arrival::status(uint64_t now, int64_t delay_ms) const {
    return {{"samples", samples_}, {"expected_interval_ms", expected_ns_ / 1e6},
            {"mean_interval_ms", mean_ns_ / 1e6}, {"jitter_ms", jitter_ns_ / 1e6},
            {"gap_ms", started_ && now >= at_ ? double(now - at_) / 1e6 : 0},
            {"overdue_after_ms", (expected_ns_ + allowance(delay_ms)) / 1e6}};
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
