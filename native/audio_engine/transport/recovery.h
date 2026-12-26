// Lost-packet recovery. A receiver notices gaps in a stream's RTP sequence
// numbers and asks again (NACK) across its inputs, with bounded timed retries;
// the sender resends from a short history, exactly as first sent. Recovery
// works within the Response time; what does not arrive in time plays as silence.
//   NACK packet: "BANK" + SSRC(32) + count(16) + count x seq(16)
#pragma once
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <deque>
#include <memory>
#include <functional>

#include "../engine/common.h"
#include "../diagnostics/diagnostics.h"

namespace ba {
constexpr int MaxNack = 64;
constexpr int MaxPending = 256;
constexpr size_t NackHeader = 10;

// Receiver side (packet thread only).
class LossTracker {
   public:
    // Whether seq is the newest yet (not a late or resent packet).
    bool received(uint16_t seq);
    // Ask inputs round-robin, retrying at the measured timeout while a packet
    // can still meet playback. Both age and total attempts are bounded.
    Diagnostics diagnostics;
    using Time = std::chrono::steady_clock::time_point;
    size_t due(uint32_t ssrc, uint8_t *packet, int attempt, int attempts,
               int retry_ms = 30, int budget_ms = 200,
               const std::function<int64_t(uint16_t)> &remaining_ns = {},
               Time now = std::chrono::steady_clock::now());
    // Infer a missing tail without a subsequent RTP packet. Does not move the
    // observed high-water mark: a future real packet still identifies its source.
    unsigned expect(uint16_t last, unsigned count);
    uint64_t nacks() const { return nacks_.load(); }
    // Packet re-requests, each try of each sequence number counted.
    uint64_t requested() const { return requested_.load(); }
    uint64_t recovered() const { return recovered_.load(); }
    bool pending() const { return !lost_.empty(); }

   private:
    struct Missing {
        int64_t seq;
        std::chrono::steady_clock::time_point asked;
        int tries;
        Time created = std::chrono::steady_clock::now();
    };
    int64_t highest_ = -1;
    // Predictions may run ahead of received packets. Expiry ends a
    // sequence's retry budget even when the next poll predicts it again.
    int64_t scheduled_through_ = -1;
    std::deque<Missing> lost_;
    std::atomic<uint64_t> nacks_{0}, requested_{0}, recovered_{0};
};

// Packet-thread arrival measurements, trained only by new original packets.
// RTP duration supplies the prediction clock during silence; network jitter
// changes the allowance, never the number of source packets produced.
class Arrival {
   public:
    explicit Arrival(uint32_t rate, double fraction = 0.2) : fraction_(fraction), expected_ns_(double(Block) * 1e9 / rate) {}
    void received(uint16_t seq, uint64_t at, uint32_t conn);
    unsigned overdue(uint64_t now, int64_t delay_ms, double cap_ns = 1e30) const;
    uint64_t stall_after_ns(int64_t delay_ms) const;
    bool stalled(uint64_t now, int64_t delay_ms) const;
    json status(uint64_t now, int64_t delay_ms, double cap_ns = 1e30) const;
    uint64_t wait_ns(uint64_t now, int64_t delay_ms, double cap_ns) const;
    double gap_ns(uint64_t now) const { return started_ && now >= at_ ? double(now - at_) : 0; }
    uint16_t sequence() const { return sequence_; }
   private:
    double allowance(int64_t delay_ms, double cap_ns = 1e30) const;
    double fraction_, expected_ns_, jitter_ns_ = 0;
    uint64_t at_ = 0, samples_ = 0, first_at_ = 0, newest_at_ = 0, span_ = 0;
    uint16_t sequence_ = 0, newest_ = 0;
    uint32_t conn_ = 0;
    bool started_ = false;
};

// Sender side (packet thread only): the last 512 packets, ~2 s at 250/s.
class History {
   public:
    void keep(uint16_t seq, const uint8_t *data, int size);
    // The packet with this sequence number, if still kept.
    bool find(uint16_t seq, const uint8_t *&data, int &size) const;

   private:
    struct Sent {
        uint16_t seq = 0;
        int size = 0;
        uint8_t data[1500];
    };
    std::unique_ptr<std::array<Sent, 512>> sent_{new std::array<Sent, 512>()};
};

// Parses a NACK; seqs points at count big-endian sequence numbers.
bool parse_nack(const uint8_t *packet, int size, uint32_t &ssrc, const uint8_t *&seqs, int &count);
}  // namespace ba
