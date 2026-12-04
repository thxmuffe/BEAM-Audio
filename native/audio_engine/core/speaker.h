// Speaker: one received stream. The packet thread decodes FLAC frames into a
// ring indexed by stream sample position and follows the sender's reports of
// where those positions sit on the Session timeline; the render callback reads
// the ring by Session time and resamples it onto the output device. This is
// the stream's only sample-rate conversion.
#pragma once
#include <FLAC/stream_decoder.h>
#include <samplerate.h>
#include <srtp2/srtp.h>

#include <array>
#include <atomic>
#include <memory>

#include "ice.h"
#include "recovery.h"

#include "timing.h"

namespace ba {
constexpr int64_t MaxResponseMs = 5000;
constexpr double RingSeconds = MaxResponseMs / 1000.0 + 0.25;  // headroom beyond the delay limit
constexpr uint32_t MaxCallback = 8192;           // largest device callback served
constexpr uint32_t Chunk = 32;                   // frames handed to the resampler at a time

struct DuplicateObservation {
    enum class Reason { none, replay, too_old };
    Reason reason = Reason::none;
    uint32_t ssrc = 0, timestamp = 0;
    uint16_t sequence = 0, size = 0;
    ConnId conn = 0, first_conn = 0;
    uint64_t arrival_ns = 0, first_arrival_ns = 0;
    bool matched = false;
    bool first_timely = false;
};

class Speaker {
   public:
    // Command map: ssrc, rate, position, delay_ms, key, packet_index, gain (optional).
    // position: a recent stream position of the sender, to place timestamps.
    Speaker(const json &command, const Clock &clock);
    ~Speaker();
    Speaker(const Speaker &) = delete;
    Speaker &operator=(const Speaker &) = delete;

    uint32_t ssrc() const { return ssrc_; }
    // Packet thread: preserve the wire bytes so a replay can be matched to
    // a packet which passed SRTP authentication, even on another connection.
    void receive(const uint8_t *wire, int size, ConnId from, uint64_t arrived, DuplicateObservation &observation);
    // Packet thread: an SRTCP packet for this SSRC: the sender's report.
    void receive_report(uint8_t *packet, int size);
    // Packet thread: ask the sender again for packets still missing.
    void send_nacks(Ice &ice);
    // Packet thread: every 250 ms, ask the sender for its clocks (net.h).
    void send_probe(Ice &ice);
    // Packet thread: the sender's answer, received at t4. It moves the offset
    // applied to the sender's reports (see offset_ns_).
    void receive_probe(Stamp t1, Stamp t2, Stamp t3, Stamp t4);
    // Audio thread: add this stream's frames for Session time `present` to mix.
    bool render(float *mix, uint32_t frames, int64_t present, uint32_t out_rate);
    json status();
    // Packet thread: the Response time this stream needed since the last call
    // (count, sum_ns, mean_ms, p85_ms, p99_ms, max_ms), then a fresh window.
    json take_response();
    // Gain changes ramp over FadeSeconds.
    void set_gain(float gain) { gain_.store(gain, std::memory_order_relaxed); }
    // A new Response time: beyond JumpSeconds the next render re-positions
    // once, crossfading; devices stay open.
    void set_delay(int64_t delay_ms) { delay_.store(delay_ms * 1000000, std::memory_order_relaxed); }
    // Control thread: fade this stream out before it is removed; silent()
    // tells when the fade has reached zero.
    void stop() { stopping_.store(true, std::memory_order_relaxed); }
    bool silent() const { return silent_.load(std::memory_order_acquire); }

   private:
    friend FLAC__StreamDecoderReadStatus speaker_read(const FLAC__StreamDecoder *, FLAC__byte[], size_t *, void *);
    friend FLAC__StreamDecoderWriteStatus speaker_write(const FLAC__StreamDecoder *, const FLAC__Frame *, const FLAC__int32 *const[],
                                                        void *);
    friend void speaker_error(const FLAC__StreamDecoder *, FLAC__StreamDecoderErrorStatus, void *);
    void read_ring(int64_t pos, long frames, float *dest);
    // Resamples up to `frames` output frames from the current position into dest.
    long produce(float *dest, long frames, double ratio);
    bool mix_out(float *mix, float *out, long produced, uint32_t out_rate);

    const Clock &clock_;
    uint32_t ssrc_ = 0, rate_ = 0, blocks_ = 0;
    // The stream's line (sender reports): written here, read by render.
    StreamMap map_;
    int64_t position_ = 0;  // where the newest report placed its timestamp
    Line reported_;         // the newest report (packet thread)
    bool mapped_ = false;   // packet thread
    std::atomic<int64_t> delay_{0};
    std::atomic<float> gain_{1};
    srtp_t srtp_ = nullptr;
    uint64_t initial_index_ = 0;
    bool authenticated_ = false;  // packet thread; never reset an established replay window
    struct RecentPacket {
        uint8_t wire[sizeof(Ice::Inbound::data)];
        uint64_t arrived = 0;
        ConnId conn = 0;
        int size = 0;
        bool timely = false;
    };
    std::array<RecentPacket, 128> recent_{};  // packet thread, indexed by RTP sequence
    FLAC__StreamDecoder *decoder_ = nullptr;
    // Packet being decoded (packet thread only).
    const uint8_t *packet_ = nullptr;
    size_t packet_size_ = 0, packet_offset_ = 0;
    int64_t block_ = 0;
    bool decoded_ = false;
    float decoded_frame_[Block * Channels] = {};  // the packet's frame, committed after decoding
    std::unique_ptr<float[]> ring_;
    std::unique_ptr<std::atomic<int64_t>[]> marks_;
    std::atomic<int64_t> read_pos_{0};  // published by render, bounds writes
    // Render state (audio thread only).
    SRC_STATE *src_ = nullptr;
    bool started_ = false;
    int64_t next_present_ = 0;  // Session time the previous callback's output ended
    Servo servo_;
    float chunk_[Chunk * Channels] = {};
    int64_t chunk_start_ = 0;
    // Stream position of the next output frame. libsamplerate takes input ahead
    // of its output by a varying amount, so position follows output / ratio.
    double play_pos_ = 0, last_ratio_ = 0;
    long chunk_size_ = 0, chunk_used_ = 0;
    std::unique_ptr<float[]> out_{new float[MaxCallback * Channels]()};
    // The crossfade after a re-position: the old position's next frames
    // (zeros when starting: a fade-in), mixed out as the new ones mix in.
    static constexpr double MaxFadeSeconds = 0.1;
    static constexpr long MaxFade = long(192000 * MaxFadeSeconds) + 1;
    bool waiting_ = false;  // after a step back, until the timeline reaches resume_
    double resume_ = 0;
    std::unique_ptr<float[]> fade_{new float[MaxFade * Channels]()};
    long fade_len_ = 0, fade_pos_ = 0;
    float gain_now_ = 0;  // the ramped gain actually applied
    std::atomic<bool> stopping_{false}, silent_{true};
    // Recovery (packet thread only): where the stream arrives from, and what is lost.
    ConnId source_ = 0;
    bool has_source_ = false;
    LossTracker loss_;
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
    // Counters.
    // duplicates: the same packet again (resent while the first copy was still on its way).
    // unmapped: arrived before the sender's first report placed the stream.
    std::atomic<uint64_t> packets_{0}, duplicates_{0}, late_{0}, early_{0}, rejected_{0}, missing_{0}, jumps_{0}, unmapped_{0},
        reports_{0};
    ErrorWindow error_;
    // Needed Response time per packet: arrival after capture, plus how far
    // ahead of the speaker the output reads (render_lead_ns_). 1 ms bins.
    static constexpr int ResponseBins = MaxResponseMs + 1;
    std::atomic<int64_t> render_lead_ns_{0};
    std::unique_ptr<std::atomic<uint32_t>[]> response_{new std::atomic<uint32_t>[ResponseBins]()};
    std::atomic<int64_t> response_sum_ns_{0};
};
}  // namespace ba
