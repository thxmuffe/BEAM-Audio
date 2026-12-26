// Local playback of one stream. Decode into a sample-position ring on the
// packet thread and render it on the Session timeline on the audio thread.
#pragma once
#include <FLAC/stream_decoder.h>
#include <samplerate.h>

#include <atomic>
#include <memory>

#include "../clock/session_clock.h"
#include "../diagnostics/timing_error.h"
#include "../timing/rate_correction.h"
#include "../timing/stream_timeline.h"
#include "../diagnostics/diagnostics.h"

namespace ba {
constexpr int64_t MaxResponseMs = 10000;
constexpr double RingSeconds = MaxResponseMs / 1000.0 + 0.25;  // headroom beyond the delay limit
constexpr uint32_t MaxCallback = 8192;           // largest device callback served
constexpr uint32_t Chunk = 32;                   // frames handed to the resampler at a time

class Playback {
   public:
    Playback(const json &command, const Clock &clock);
    ~Playback();
    Playback(const Playback &) = delete;
    Playback &operator=(const Playback &) = delete;

    // Packet thread: authenticated FLAC frame; true if buffered before its deadline.
    bool buffer(uint32_t timestamp, const uint8_t *frame, size_t size);
    // Packet thread: authenticated sender report mapped to this Device's clock.
    void set_timeline(uint32_t timestamp, int64_t session_ns);
    // Audio thread: add this stream's frames for Session time `present` to mix.
    bool render(float *mix, uint32_t frames, int64_t present, uint32_t out_rate);
    Diagnostics diagnostics;
    json status();
    // Cumulative atomics only, readable from any thread; published to the Device.
    json counters() const;
    // Packet thread: the Response time this stream needed since the last call
    // (count, sum_ns, mean_ms, p85_ms, p99_ms, max_ms), then a fresh window.
    json take_response();
    // Gain changes ramp over FadeSeconds.
    void set_gain(float gain) { gain_.store(gain, std::memory_order_relaxed); }
    // The stream's volume (sender reports): a knob position, 0 to 1. Squared, so
    // half the knob is 12 dB down, about half as loud. Ramps like the gain.
    void set_volume(float volume) { volume_.store(volume, std::memory_order_relaxed); }
    int64_t remaining_ns(uint32_t timestamp) const;  // packet deadline, including output lead
    int64_t delay_ms() const { return delay_.load(std::memory_order_relaxed) / 1000000; }
    // A new Response time: beyond JumpSeconds the next render re-positions
    // once, crossfading; devices stay open.
    void set_delay(int64_t delay_ms) {
        const auto old = delay_.exchange(delay_ms * 1000000);
        if (old != delay_ms * 1000000) diagnostics.record(Incident::response_time_changed, 1, -1, delay_ms);
    }
    // Control thread: fade this stream out before it is removed; silent()
    // tells when the fade has reached zero.
    void stop() { stopping_.store(true, std::memory_order_relaxed); }
    bool silent() const { return silent_.load(std::memory_order_acquire); }

   private:
    friend FLAC__StreamDecoderReadStatus playback_read(const FLAC__StreamDecoder *, FLAC__byte[], size_t *, void *);
    friend FLAC__StreamDecoderWriteStatus playback_write(const FLAC__StreamDecoder *, const FLAC__Frame *, const FLAC__int32 *const[],
                                                        void *);
    friend void playback_error(const FLAC__StreamDecoder *, FLAC__StreamDecoderErrorStatus, void *);
    void read_ring(int64_t pos, long frames, float *dest);
    // Resamples up to `frames` output frames from the current position into dest.
    long produce(float *dest, long frames, double ratio);
    bool mix_out(float *mix, float *out, long produced, uint32_t out_rate);

    const Clock &clock_;
    uint32_t rate_ = 0, blocks_ = 0;
    // The stream's line (sender reports): written here, read by render.
    StreamMap map_;
    int64_t position_ = 0;  // where the newest report placed its timestamp
    // The first block this receiver got: it enters the stream there. Earlier
    // blocks play as silence without counting as missing. Packet thread writes.
    std::atomic<int64_t> first_block_{INT64_MAX};
    // Consecutive frames played from received audio: the current run (audio
    // thread) and the longest so far.
    std::atomic<int64_t> run_{0};  // frames played since the last gap
    std::atomic<int64_t> longest_run_{0};
    Line reported_;         // the newest report (packet thread)
    bool mapped_ = false;   // packet thread
    std::atomic<int64_t> delay_{0};
    std::atomic<float> gain_{1}, volume_{1};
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
    static constexpr double MaxWaitSeconds = RingSeconds;
    bool waiting_ = false;  // after a step back, until the timeline reaches resume_
    double resume_ = 0;
    std::unique_ptr<float[]> fade_{new float[MaxFade * Channels]()};
    long fade_len_ = 0, fade_pos_ = 0;
    float gain_now_ = 0;  // the ramped gain actually applied
    // Frames read since the last one that had arrived. A stream whose sender is
    // gone plays silence until it is closed; it must not turn the others down.
    static constexpr double AbsentSeconds = 0.5;
    int64_t absent_ = INT64_MAX / 2;
    std::atomic<bool> stopping_{false}, silent_{true};
    // unmapped: arrived before the sender's first report placed the stream.
    std::atomic<uint64_t> packets_{0}, late_{0}, early_{0}, rejected_{0}, missing_{0}, jumps_{0}, unmapped_{0},
        reports_{0};
    ErrorWindow error_;
    std::atomic<int64_t> error_now_ns_{INT64_MIN};  // positive: plays ahead of its place; INT64_MIN: not playing
    // Needed Response time per packet: arrival after capture, plus how far
    // ahead of the speaker the output reads, to the end of what it reads at
    // once (render_lead_ns_). 1 ms bins.
    static constexpr int ResponseBins = MaxResponseMs + 1;
    std::atomic<int64_t> render_lead_ns_{0};
    std::unique_ptr<std::atomic<uint32_t>[]> response_{new std::atomic<uint32_t>[ResponseBins]()};
    std::atomic<int64_t> response_sum_ns_{0};
};
}  // namespace ba
