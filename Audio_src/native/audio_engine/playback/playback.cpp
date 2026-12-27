#include "playback.h"
#include "../mixer/mix.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

namespace ba {
FLAC__StreamDecoderReadStatus playback_read(const FLAC__StreamDecoder *, FLAC__byte buffer[], size_t *bytes, void *data) {
    auto &s = *static_cast<Playback *>(data);
    const size_t left = s.packet_size_ - s.packet_offset_;
    if (!left) {
        *bytes = 0;
        return FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM;
    }
    const size_t n = std::min(left, *bytes);
    memcpy(buffer, s.packet_ + s.packet_offset_, n);
    s.packet_offset_ += n;
    *bytes = n;
    return FLAC__STREAM_DECODER_READ_STATUS_CONTINUE;
}

FLAC__StreamDecoderWriteStatus playback_write(const FLAC__StreamDecoder *, const FLAC__Frame *frame,
                                             const FLAC__int32 *const channels[], void *data) {
    auto &s = *static_cast<Playback *>(data);
    if (frame->header.blocksize != Block || frame->header.channels != Channels) {
        ++s.rejected_;
        return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
    }
    // libFLAC first writes silent frames for any gap in frame numbers (its file
    // repair); the packet's own frame comes last. Keep only that one.
    const float scale = 1.0f / float(1u << (frame->header.bits_per_sample - 1));
    for (uint32_t i = 0; i < Block; ++i) {
        s.decoded_frame_[i * 2] = float(channels[0][i]) * scale;
        s.decoded_frame_[i * 2 + 1] = float(channels[1][i]) * scale;
    }
    s.decoded_ = true;
    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}

// A gap in frame numbers is a lost packet, which recovery handles; not an error.
void playback_error(const FLAC__StreamDecoder *, FLAC__StreamDecoderErrorStatus status, void *data) {
    if (status != FLAC__STREAM_DECODER_ERROR_STATUS_MISSING_FRAME) { auto *p = static_cast<Playback *>(data); ++p->rejected_; p->diagnostics.record(Incident::decode_rejected); }
}

namespace {
// Packets carry only FLAC frames; the receiver supplies the matching header.
std::vector<uint8_t> flac_header(uint32_t rate) {
    std::vector<uint8_t> h = {'f', 'L', 'a', 'C', 0x80, 0, 0, 34};
    auto put = [&h](uint64_t v, int bytes) {
        for (int i = bytes - 1; i >= 0; --i) h.push_back(uint8_t(v >> (8 * i)));
    };
    put(Block, 2), put(Block, 2), put(0, 3), put(0, 3);
    put((uint64_t(rate) << 44) | (uint64_t(Channels - 1) << 41) | (uint64_t(Bits - 1) << 36), 8);
    h.insert(h.end(), 16, 0);  // MD5 unknown
    return h;
}
}  // namespace

Playback::Playback(const json &c, const Clock &clock) : clock_(clock) {
    rate_ = c.at("rate");
    position_ = c.at("position").get<int64_t>();
    delay_.store(c.at("delay_ms").get<int64_t>() * 1000000);
    gain_.store(c.value("gain", 1.0f));
    if (!stream_rate(rate_)) fail("unsupported stream rate");
    blocks_ = uint32_t(std::ceil(RingSeconds * rate_ / Block));
    ring_.reset(new float[size_t(blocks_) * Block * Channels]());
    marks_.reset(new std::atomic<int64_t>[blocks_]);
    for (uint32_t i = 0; i < blocks_; ++i) marks_[i].store(-1);
    int error = 0;
    src_ = src_new(SRC_SINC_MEDIUM_QUALITY, Channels, &error);
    if (!src_) fail("resampler: " + std::string(src_strerror(error)));
    decoder_ = FLAC__stream_decoder_new();
    if (!decoder_ || FLAC__stream_decoder_init_stream(decoder_, playback_read, nullptr, nullptr, nullptr, nullptr, playback_write, nullptr,
                                                      playback_error, this) != FLAC__STREAM_DECODER_INIT_STATUS_OK)
        fail("FLAC decoder init failed");
    const auto header = flac_header(rate_);
    packet_ = header.data(), packet_size_ = header.size(), packet_offset_ = 0;
    if (!FLAC__stream_decoder_process_until_end_of_metadata(decoder_)) fail("FLAC header rejected");
    if (!clock.ready()) fail("clock mapping required before start_speaker");
}

Playback::~Playback() {
    if (decoder_) FLAC__stream_decoder_delete(decoder_);
    if (src_) src_delete(src_);
}

int64_t Playback::remaining_ns(uint32_t timestamp) const {
    Line line;
    int64_t now = 0;
    if (!map_.read(line) || !clock_.map(host_now_ns(), now)) return delay_.load();
    const int64_t read = read_pos_.load(std::memory_order_acquire);
    const int64_t pos = read + int32_t(timestamp - uint32_t(read));
    return int64_t(std::llround(line.at(pos))) + delay_.load() - render_lead_ns_.load() - now;
}

bool Playback::buffer(uint32_t timestamp, const uint8_t *frame, size_t size) {
    Line line;
    if (!map_.read(line)) { ++unmapped_; diagnostics.record(Incident::unmapped_packet, 1, timestamp); return false; }
    // Extend the 32-bit timestamp to the stream position nearest the reader.
    const int64_t read = read_pos_.load(std::memory_order_acquire);
    const int64_t pos = read + int32_t(timestamp - uint32_t(read));
    if (pos < 0 || pos % Block) { ++rejected_; diagnostics.record(Incident::format_rejected, 1, pos); return false; }
    // The Response time this packet needed, late or not: when its last sample
    // was captured, on the sender's line.
    if (int64_t now = 0; gain_.load(std::memory_order_relaxed) > 0 && clock_.map(host_now_ns(), now)) {
        const int64_t need = now - int64_t(std::llround(line.at(pos + Block))) + render_lead_ns_.load(std::memory_order_relaxed);
        response_[std::clamp<int64_t>(need / 1000000, 0, ResponseBins - 1)].fetch_add(1, std::memory_order_relaxed);
        response_sum_ns_.fetch_add(std::max<int64_t>(need, 0), std::memory_order_relaxed);
    }
    if (pos + Block <= read) { ++late_; diagnostics.record(Incident::late_packet, 1, pos, remaining_ns(timestamp)); return false; }
    if (pos >= read + int64_t(blocks_ - 2) * Block) { ++early_; diagnostics.record(Incident::early_packet, 1, pos); return false; }
    ++packets_;
    packet_ = frame, packet_size_ = size, packet_offset_ = 0;
    block_ = pos / Block, decoded_ = false;
    FLAC__stream_decoder_process_single(decoder_);
    bool timely = false;
    if (decoded_) {
        memcpy(ring_.get() + size_t(block_ % blocks_) * Block * Channels, decoded_frame_, sizeof(decoded_frame_));
        marks_[block_ % blocks_].store(block_ + 1, std::memory_order_release);
        if (block_ < first_block_.load(std::memory_order_relaxed)) first_block_.store(block_, std::memory_order_relaxed);
        timely = pos >= read_pos_.load(std::memory_order_acquire);
    } else {
        ++rejected_;
        diagnostics.record(Incident::decode_rejected, 1, pos);
    }
    if (FLAC__stream_decoder_get_state(decoder_) != FLAC__STREAM_DECODER_SEARCH_FOR_FRAME_SYNC) FLAC__stream_decoder_flush(decoder_);
    return timely;
}

// The sender's line: its newest point and, from the previous report, its
// slope. A point off the line by more than 2 ms is a new line (the sender
// re-positioned); render re-positions too.
void Playback::set_timeline(uint32_t timestamp, int64_t session_ns) {
    const int64_t pos = position_ + int32_t(timestamp - uint32_t(position_));
    if (mapped_ && pos <= reported_.pos) return;  // an older report, reordered on the way
    Line line{pos, session_ns, 1e9 / rate_};
    if (mapped_) {
        const auto shift = int64_t(double(session_ns) - reported_.at(pos));
        if (std::llabs(shift) > 2000000) diagnostics.record(Incident::source_timeline_step, 1, pos, shift);
        const double span = double(pos - reported_.pos);
        if (std::fabs(reported_.at(pos) - double(session_ns)) <= 2e6 && span > 0)
            line.ns = std::clamp(double(session_ns - reported_.session) / span, line.ns * 0.999, line.ns * 1.001);
    } else if (int64_t now = 0; clock_.map(host_now_ns(), now)) {
        read_pos_.store(int64_t(std::floor(line.position(now - delay_.load()))), std::memory_order_release);
        mapped_ = true;
    } else {
        return;
    }
    position_ = pos, reported_ = line;
    map_.write(line);
    ++reports_;
}

// Copies frames [pos, pos + n) from the ring; absent blocks play as silence
// and count as missing from the first block this receiver got.
void Playback::read_ring(int64_t pos, long n, float *dest) {
    long done = 0;
    while (done < n) {
        const int64_t p = pos + done;
        const int64_t block = p >= 0 ? p / Block : (p - Block + 1) / Block;
        const long offset = long(p - block * Block), take = std::min<long>(n - done, Block - offset);
        if (block >= 0 && marks_[block % blocks_].load(std::memory_order_acquire) == block + 1) {
            memcpy(dest + done * Channels, ring_.get() + (size_t(block % blocks_) * Block + offset) * Channels,
                   size_t(take) * Channels * sizeof(float));
            absent_ = 0;
            const int64_t run = run_.fetch_add(take, std::memory_order_relaxed) + take;
            if (run > longest_run_.load(std::memory_order_relaxed)) longest_run_.store(run, std::memory_order_relaxed);
        } else {
            memset(dest + done * Channels, 0, size_t(take) * Channels * sizeof(float));
            absent_ += take;
            if (block >= first_block_.load(std::memory_order_relaxed)) {
                missing_.fetch_add(uint64_t(take), std::memory_order_relaxed), run_.store(0, std::memory_order_relaxed);
                diagnostics.record(Incident::missing_frames, uint64_t(take), p);
            }
        }
        done += take;
    }
}

bool Playback::render(float *mix, uint32_t frames, int64_t present, uint32_t out_rate) {
    // To the end of this callback's frames: all of them must have arrived when
    // it reads. A locked iPhone reads 85 ms at a time.
    if (int64_t now = 0; clock_.map(host_now_ns(), now))
        render_lead_ns_.store(present - now + int64_t(frames) * 1000000000 / int64_t(out_rate), std::memory_order_relaxed);
    Line line;
    if (!map_.read(line)) return false;  // silent until the sender's first report
    // A frame plays one Response time after the sender's line places it.
    const double desired = line.position(present - delay_.load(std::memory_order_relaxed));
    // Output frames per stream frame, at the stream's rate on the Session clock.
    const double base = double(out_rate) * line.ns / 1e9;
    double error = play_pos_ - desired;
    const int64_t gap = present - next_present_;
    next_present_ = present + int64_t(frames) * 1000000000 / int64_t(out_rate);
    float *out = out_.get();
    // After a step back the stream waits, silent, until the timeline reaches
    // where it left off; then it fades in there (below, as a start). No
    // Response time change steps back further than MaxWaitSeconds: that is a
    // corrected clock (the sender slept), and waiting could take hours.
    const double max_wait = MaxWaitSeconds * rate_;
    if (waiting_ && desired < resume_ && resume_ - desired <= max_wait) {
        error_now_ns_.store(INT64_MIN, std::memory_order_relaxed);
        std::fill(out, out + size_t(frames) * Channels, 0.0f);
        return mix_out(mix, out, long(frames), out_rate);
    }
    if (waiting_) waiting_ = false, started_ = false;
    if (!started_ || std::fabs(error) > JumpSeconds * rate_ || std::llabs(gap) > GapNs) {
        // How far the new position is behind the old one, in stream frames.
        const double back = play_pos_ - desired;
        const long fade = std::max(1L, long(std::lround(FadeSeconds * out_rate)));
        const bool hold = started_ && back > FadeSeconds * rate_ && back <= max_wait;
        // A skip forward crossfades, longer for a longer skip: a tenth of it,
        // from FadeSeconds up to MaxFadeSeconds. A short skip keeps it short,
        // where two nearly equal signals would comb.
        fade_len_ = hold || !started_ ? fade
            : std::clamp(long(std::lround(std::fabs(back) / rate_ / 10 * out_rate)), fade, std::min(MaxFade, long(MaxFadeSeconds * out_rate)));
        fade_pos_ = 0;
        long kept = 0;
        double resume = play_pos_;
        if (started_) {
            jumps_.fetch_add(1, std::memory_order_relaxed);
            diagnostics.record(std::llabs(gap) > GapNs ? Incident::output_callback_gap : Incident::playback_reposition,
                               1, int64_t(play_pos_), std::llabs(gap) > GapNs ? gap : int64_t(error * line.ns));
            // The old position plays on into the fade.
            const double old_ratio = last_ratio_ > 0 ? last_ratio_ : base;
            kept = produce(fade_.get(), fade_len_, old_ratio);
            resume += double(kept) / old_ratio;
        }
        std::fill(fade_.get() + kept * Channels, fade_.get() + fade_len_ * Channels, 0.0f);
        src_reset(src_);
        servo_.reset();
        last_ratio_ = 0;
        if (hold) {
            // A step back (a longer Response time) never plays audio twice:
            // fade out, wait, and continue where it stopped.
            waiting_ = true, started_ = false, resume_ = resume;
            error_now_ns_.store(INT64_MIN, std::memory_order_relaxed);
            std::fill(out, out + size_t(frames) * Channels, 0.0f);
            return mix_out(mix, out, long(frames), out_rate);
        }
        chunk_start_ = int64_t(std::floor(desired)), chunk_size_ = chunk_used_ = 0;
        play_pos_ = double(chunk_start_);
        started_ = true;
        error = play_pos_ - desired;
    }
    error_.add(int64_t(error * line.ns));
    error_now_ns_.store(int64_t(error * line.ns), std::memory_order_relaxed);
    // Ahead (error > 0): consume the stream more slowly, so raise the ratio.
    const double ratio = base * (1.0 + servo_.correction(error));
    // libsamplerate moves linearly from the previous ratio to the new one.
    const double applied = last_ratio_ > 0 ? (last_ratio_ + ratio) / 2 : ratio;
    last_ratio_ = ratio;
    const long produced = produce(out, long(frames), ratio);
    play_pos_ += double(produced) / applied;
    read_pos_.store(chunk_start_ + chunk_used_, std::memory_order_release);
    return mix_out(mix, out, produced, out_rate);
}

// Mixes `produced` frames of out into mix: through the fade, at the ramped gain.
// Whether the stream counts in the mix: audible, and its audio still arrives.
bool Playback::mix_out(float *mix, float *out, long produced, uint32_t out_rate) {
    // Equal-power crossfade from the old position (or from silence).
    for (long i = 0; i < produced && fade_pos_ < fade_len_; ++i, ++fade_pos_) {
        const double t = (double(fade_pos_) + 0.5) / double(fade_len_) * 1.5707963267948966;
        const float in = float(std::sin(t)), old = float(std::cos(t));
        for (uint32_t k = 0; k < Channels; ++k)
            out[i * Channels + k] = out[i * Channels + k] * in + fade_[fade_pos_ * Channels + k] * old;
    }
    // Gain ramps to its target; a stopping stream ramps to zero.
    const float volume = volume_.load(std::memory_order_relaxed);
    const float target = stopping_.load(std::memory_order_relaxed)
        ? 0.0f : std::clamp(gain_.load(std::memory_order_relaxed) * volume * volume, 0.0f, 1.0f);
    const float step = 1.0f / float(std::max(1L, long(std::lround(FadeSeconds * out_rate))));
    for (long i = 0; i < produced; ++i) {
        gain_now_ = gain_now_ < target ? std::min(target, gain_now_ + step) : std::max(target, gain_now_ - step);
        for (uint32_t k = 0; k < Channels; ++k) mix[i * Channels + k] += std::clamp(out[i * Channels + k], -1.0f, 1.0f) * gain_now_;
    }
    silent_.store(gain_now_ == 0.0f && target == 0.0f, std::memory_order_release);
    return (gain_now_ > 0 || target > 0) && produced > 0 && absent_ < int64_t(AbsentSeconds * rate_);
}

long Playback::produce(float *dest, long frames, double ratio) {
    long produced = 0;
    while (produced < frames) {
        if (chunk_used_ == chunk_size_) {
            chunk_start_ += chunk_size_;
            read_ring(chunk_start_, Chunk, chunk_);
            chunk_size_ = Chunk, chunk_used_ = 0;
        }
        SRC_DATA d{};
        d.data_in = chunk_ + chunk_used_ * Channels;
        d.input_frames = chunk_size_ - chunk_used_;
        d.data_out = dest + produced * Channels;
        d.output_frames = frames - produced;
        d.src_ratio = ratio;
        const int error = src_process(src_, &d);
        if (error || (!d.input_frames_used && !d.output_frames_gen)) {
            diagnostics.record(Incident::resample_failed, 1, chunk_start_, error);
            break;
        }
        chunk_used_ += d.input_frames_used;
        produced += d.output_frames_gen;
    }
    return produced;
}

json Playback::take_response() {
    uint64_t count = 0;
    int max = -1;
    std::vector<uint32_t> bins(ResponseBins);
    for (int i = 0; i < ResponseBins; ++i)
        if ((bins[size_t(i)] = response_[i].exchange(0, std::memory_order_relaxed))) count += bins[size_t(i)], max = i;
    const int64_t sum = response_sum_ns_.exchange(0, std::memory_order_relaxed);
    json out = {{"count", count}, {"sum_ns", sum},
                {"render_lead_ns", render_lead_ns_.load(std::memory_order_relaxed)}};
    if (!count) return out;
    // The smallest Response time that would have played this share of packets in time.
    const auto percentile = [&](uint64_t share) {
        uint64_t seen = 0;
        for (int i = 0; i < ResponseBins; ++i)
            if ((seen += bins[size_t(i)]) * 100 >= count * share) return i + 1;
        return ResponseBins;
    };
    out["mean_ms"] = int64_t(sum / int64_t(count) / 1000000 + 1), out["p85_ms"] = percentile(85), out["p99_ms"] = percentile(99),
    out["max_ms"] = max + 1;
    return out;
}

json Playback::counters() const {
    json out = {{"packets", packets_.load()}, {"late", late_.load()}, {"missing_frames", missing_.load()}, {"jumps", jumps_.load()},
            {"volume", volume_.load(std::memory_order_relaxed)},
            {"longest_run_ms", longest_run_.load() * 1000 / rate_}, {"current_run_ms", run_.load() * 1000 / rate_}};
    if (const int64_t error = error_now_ns_.load(std::memory_order_relaxed); error != INT64_MIN) out["sync_error_us"] = error / 1000;
    return out;
}

json Playback::status() {
    return {{"packets", packets_.load()}, {"late", late_.load()}, {"early", early_.load()},
            {"rejected", rejected_.load()}, {"missing_frames", missing_.load()}, {"jumps", jumps_.load()},
            {"unmapped", unmapped_.load()}, {"reports", reports_.load()},
            {"volume", volume_.load(std::memory_order_relaxed)}, {"error", error_.take()}};
}
}  // namespace ba
