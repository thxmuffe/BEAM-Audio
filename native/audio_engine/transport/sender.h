// Capture: one local source (system audio, microphone, the synth) sent as one
// stream at the capture device's own rate. The adapter's callback fills a
// lock-free ring; the packet thread encodes FLAC blocks and sends SRTP packets
// on the ICE connections Erlang routes it to. Samples are never converted
// here: the sender follows its device clock on the Session timeline and
// reports that line (RTCP sender reports); each player resamples once.
#pragma once
#include <FLAC/stream_encoder.h>
#include <srtp2/srtp.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <random>
#include <deque>
#include <memory>
#include <vector>

#include "../adapters/adapter.h"
#include "ice.h"
#include "../measurement/level_meter.h"
#include "recovery.h"
#include "../clock/session_clock.h"
#include "../diagnostics/timing_error.h"
#include "../timing/rate_correction.h"
#include "../timing/stream_timeline.h"

namespace ba {
// Single producer (capture callback) / single consumer (packet thread).
struct CaptureRing {
    static constexpr uint32_t Frames = 1u << 16, Records = 512;
    struct Record {
        uint32_t frames;
        uint64_t host;
    };
    std::unique_ptr<float[]> data{new float[Frames * Channels]()};
    std::array<Record, Records> records{};
    std::atomic<uint64_t> frames_written{0}, frames_read{0}, records_written{0}, records_read{0}, overruns{0};
    std::atomic<bool> active{false};
    std::atomic<bool> meter_input{false};
    LevelMeter input_level;
    Diagnostics diagnostics;

    void push(const float *in, uint32_t frames, uint64_t host);  // real-time safe
    void discard();                                              // consumer: skip what is queued
};

class Sender {
   public:
    // Command map: ssrc, key, source.
    Sender(const json &command, Ice &ice, CaptureSource source);
    ~Sender();
    Sender(const Sender &) = delete;
    Sender &operator=(const Sender &) = delete;

    Diagnostics diagnostics;
    uint32_t ssrc() const { return ssrc_; }
    bool microphone() const { return microphone_; }
    json capture_level(uint64_t now_ns) const { return capture_level_.read(now_ns); }
    uint64_t packet_index() const { return next_index_.load(std::memory_order_relaxed); }
    const std::string &key() const { return key_; }
    // Also send every packet and report to LocalConn: this Device plays its own broadcast.
    void loop(bool on) { loop_.store(on, std::memory_order_release), report_due_ = true; }
    // Stream position of the next captured frame: receivers place the
    // 32-bit timestamps of a stream already running near it.
    int64_t position() const { return position_.load(std::memory_order_relaxed); }
    // Control thread, once, before the packet thread drains: the device rate is the stream rate.
    void set_input_rate(uint32_t rate);
    uint32_t input_rate() const { return rate_.load(); }
    void set_routes(std::vector<ConnId> routes, std::vector<ConnId> standby) {  // packet thread
        routes_ = std::move(routes), standby_ = std::move(standby), report_due_ = true;
    }
    // Packet thread: resend the requested packets, exactly as first sent, to
    // the requester, if it is one of this stream's receivers or held inputs.
    void retransmit(const uint8_t *seqs, int count, ConnId from);
    // Packet thread: whether this stream is sent on connection `conn`.
    bool serves(ConnId conn) const { return std::find(routes_.begin(), routes_.end(), conn) != routes_.end(); }
    // Measurements only: drop this share of first transmissions and resends to exercise recovery.
    void set_test_loss(int percent) { test_loss_.store(percent); }
    // Packet thread: encode and send everything the ring holds.
    void drain(CaptureRing &ring, const Clock &clock);
    json status(const CaptureRing &ring);
    json counters(const CaptureRing &ring) const;

   private:
    friend FLAC__StreamEncoderWriteStatus sender_write(const FLAC__StreamEncoder *, const FLAC__byte[], size_t, uint32_t, uint32_t,
                                                       void *);
    void append(const float *data, uint32_t frames);
    void send_report(uint64_t host);

    uint32_t ssrc_ = 0;
    std::atomic<uint32_t> rate_{0};
    const bool microphone_;
    LevelMeter capture_level_;
    Ice &ice_;
    srtp_t srtp_ = nullptr;
    FLAC__StreamEncoder *encoder_ = nullptr;
    Servo servo_;
    std::vector<ConnId> routes_;  // one ICE connection per receiver
    std::vector<ConnId> standby_;  // held receivers: resends only
    bool anchored_ = false;
    std::atomic<bool> report_due_{false};  // also set by loop() and routes from the control thread
    // Where the stream's frames sit on the Session timeline (packet thread).
    Line line_;
    int64_t pos_ = 0;  // stream position of the next captured frame
    std::string key_;
    std::atomic<bool> loop_{false};
    std::atomic<int64_t> position_{0};
    uint64_t next_host_ = 0;    // where the previous record's input ended, host ns
    uint64_t report_host_ = 0;  // when the next sender report is due, host ns
    std::deque<int64_t> pending_;  // stream position of each block inside the encoder
    float block_[Block * Channels] = {};
    uint32_t filled_ = 0;
    int64_t block_pos_ = 0;
    std::atomic<uint64_t> next_index_{0};
    uint32_t octets_ = 0;
    History history_;
    std::atomic<int> test_loss_{0};
    std::minstd_rand loss_rng_{1};  // test loss only, packet thread
    std::atomic<uint64_t> sent_{0}, send_errors_{0}, frames_{0}, jumps_{0}, retransmits_{0}, test_dropped_{0}, reports_{0};
    ErrorWindow error_;
};
}  // namespace ba
