#include "speaker.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

#include "net.h"

namespace ba {
FLAC__StreamDecoderReadStatus speaker_read(const FLAC__StreamDecoder *, FLAC__byte buffer[], size_t *bytes, void *data) {
    auto &s = *static_cast<Speaker *>(data);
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

FLAC__StreamDecoderWriteStatus speaker_write(const FLAC__StreamDecoder *, const FLAC__Frame *frame,
                                             const FLAC__int32 *const channels[], void *data) {
    auto &s = *static_cast<Speaker *>(data);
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
void speaker_error(const FLAC__StreamDecoder *, FLAC__StreamDecoderErrorStatus status, void *data) {
    if (status != FLAC__STREAM_DECODER_ERROR_STATUS_MISSING_FRAME) ++static_cast<Speaker *>(data)->rejected_;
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

Speaker::Speaker(const json &c, const Clock &clock) : clock_(clock) {
    ssrc_ = c.at("ssrc"), rate_ = c.at("rate");
    position_ = c.at("position").get<int64_t>();
    delay_.store(c.at("delay_ms").get<int64_t>() * 1000000);
    gain_.store(c.value("gain", 1.0f));
    if (!stream_rate(rate_)) fail("unsupported stream rate");
    blocks_ = uint32_t(std::ceil(RingSeconds * rate_ / Block));
    ring_.reset(new float[size_t(blocks_) * Block * Channels]());
    marks_.reset(new std::atomic<int64_t>[blocks_]);
    for (uint32_t i = 0; i < blocks_; ++i) marks_[i].store(-1);
    srtp_ = make_srtp(ssrc_, c.at("key").get<std::string>());
    initial_index_ = c.at("packet_index").get<uint64_t>();
    if (initial_index_ >= (uint64_t(1) << 48)) fail("invalid SRTP packet index");
    int error = 0;
    src_ = src_new(SRC_SINC_MEDIUM_QUALITY, Channels, &error);
    if (!src_) fail("resampler: " + std::string(src_strerror(error)));
    decoder_ = FLAC__stream_decoder_new();
    if (!decoder_ || FLAC__stream_decoder_init_stream(decoder_, speaker_read, nullptr, nullptr, nullptr, nullptr, speaker_write, nullptr,
                                                      speaker_error, this) != FLAC__STREAM_DECODER_INIT_STATUS_OK)
        fail("FLAC decoder init failed");
    const auto header = flac_header(rate_);
    packet_ = header.data(), packet_size_ = header.size(), packet_offset_ = 0;
    if (!FLAC__stream_decoder_process_until_end_of_metadata(decoder_)) fail("FLAC header rejected");
    if (!clock.ready()) fail("clock mapping required before start_speaker");
}

Speaker::~Speaker() {
    if (decoder_) FLAC__stream_decoder_delete(decoder_);
    if (src_) src_delete(src_);
    if (srtp_) srtp_dealloc(srtp_);
}

void Speaker::receive(const uint8_t *wire, int size, ConnId from, uint64_t arrived, DuplicateObservation &observation) {
    const uint16_t seq = read16(wire + 2);
    if (!authenticated_ && !prime_srtp(srtp_, ssrc_, initial_index_, seq)) return void(++rejected_);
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
        return;
    }
    if (status != srtp_err_status_ok) return void(++rejected_);
    authenticated_ = true;
    Rtp rtp;
    if (!parse_rtp(packet, clear_size, rtp)) return void(++rejected_);
    memcpy(first.wire, wire, size_t(size));
    first.arrived = arrived, first.conn = from, first.size = size;
    first.timely = false;
    // Authenticated by SRTP: this is where the stream comes from now (it may
    // change with the sender's network), and its sequence shows what is lost.
    source_ = from, has_source_ = true;
    loss_.received(rtp.seq);
    Line line;
    if (!map_.read(line)) return void(++unmapped_);
    // Extend the 32-bit timestamp to the stream position nearest the reader.
    const int64_t read = read_pos_.load(std::memory_order_acquire);
    const int64_t pos = read + int32_t(rtp.timestamp - uint32_t(read));
    if (pos < 0 || pos % Block) return void(++rejected_);
    // The Response time this packet needed, late or not: when its last sample
    // was captured, on the sender's line.
    if (int64_t now = 0; gain_.load(std::memory_order_relaxed) > 0 && clock_.map(host_now_ns(), now)) {
        const int64_t need = now - int64_t(std::llround(line.at(pos + Block))) + render_lead_ns_.load(std::memory_order_relaxed);
        response_[std::clamp<int64_t>(need / 1000000, 0, ResponseBins - 1)].fetch_add(1, std::memory_order_relaxed);
        response_sum_ns_.fetch_add(std::max<int64_t>(need, 0), std::memory_order_relaxed);
    }
    if (pos + Block <= read) return void(++late_);
    if (pos >= read + int64_t(blocks_ - 2) * Block) return void(++early_);
    ++packets_;
    packet_ = rtp.payload, packet_size_ = rtp.payload_size, packet_offset_ = 0;
    block_ = pos / Block, decoded_ = false;
    FLAC__stream_decoder_process_single(decoder_);
    if (decoded_) {
        memcpy(ring_.get() + size_t(block_ % blocks_) * Block * Channels, decoded_frame_, sizeof(decoded_frame_));
        marks_[block_ % blocks_].store(block_ + 1, std::memory_order_release);
        first.timely = pos >= read_pos_.load(std::memory_order_acquire);
    } else {
        ++rejected_;
    }
    if (FLAC__stream_decoder_get_state(decoder_) != FLAC__STREAM_DECODER_SEARCH_FOR_FRAME_SYNC) FLAC__stream_decoder_flush(decoder_);
}

// The sender's line: its newest point and, from the previous report, its
// slope. A point off the line by more than 2 ms is a new line (the sender
// re-positioned); render re-positions too.
void Speaker::receive_report(uint8_t *packet, int size) {
    if (srtp_unprotect_rtcp(srtp_, packet, &size) != srtp_err_status_ok) return void(++rejected_);
    Report report;
    if (!parse_report(packet, size, report)) return;
    report.session_ns -= offset_ns_;  // the sender's time on this Device's clock
    const int64_t pos = position_ + int32_t(report.timestamp - uint32_t(position_));
    if (mapped_ && pos <= reported_.pos) return;  // an older report, reordered on the way
    Line line{pos, report.session_ns, 1e9 / rate_};
    if (mapped_) {
        const double span = double(pos - reported_.pos);
        if (std::fabs(reported_.at(pos) - double(report.session_ns)) <= 2e6 && span > 0)
            line.ns = std::clamp(double(report.session_ns - reported_.session) / span, line.ns * 0.999, line.ns * 1.001);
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

void Speaker::send_nacks(Ice &ice) {
    uint8_t packet[NackHeader + 2 * MaxNack];
    if (const size_t size = has_source_ ? loss_.due(ssrc_, packet) : 0) ice.send(source_, packet, size);
}

void Speaker::receive_probe(Stamp t1, Stamp t2, Stamp t3, Stamp t4) {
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

void Speaker::send_probe(Ice &ice) {
    Stamp t1{int64_t(host_now_ns()), 0};
    if (!has_source_ || uint64_t(t1.host) < next_probe_ns_ || !clock_.map(uint64_t(t1.host), t1.session)) return;
    next_probe_ns_ = uint64_t(t1.host) + 250000000ull;
    uint8_t packet[ProbeQuery];
    write_probe_query(packet, ssrc_, t1);
    ice.send(source_, packet, sizeof(packet));
}

// Copies frames [pos, pos + n) from the ring; absent blocks play as silence.
void Speaker::read_ring(int64_t pos, long n, float *dest) {
    long done = 0;
    while (done < n) {
        const int64_t p = pos + done;
        const int64_t block = p >= 0 ? p / Block : (p - Block + 1) / Block;
        const long offset = long(p - block * Block), take = std::min<long>(n - done, Block - offset);
        if (block >= 0 && marks_[block % blocks_].load(std::memory_order_acquire) == block + 1) {
            memcpy(dest + done * Channels, ring_.get() + (size_t(block % blocks_) * Block + offset) * Channels,
                   size_t(take) * Channels * sizeof(float));
        } else {
            memset(dest + done * Channels, 0, size_t(take) * Channels * sizeof(float));
            if (block >= 0) missing_.fetch_add(uint64_t(take), std::memory_order_relaxed);
        }
        done += take;
    }
}

bool Speaker::render(float *mix, uint32_t frames, int64_t present, uint32_t out_rate) {
    if (int64_t now = 0; clock_.map(host_now_ns(), now)) render_lead_ns_.store(present - now, std::memory_order_relaxed);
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
    // where it left off; then it fades in there (below, as a start).
    if (waiting_ && desired < resume_) {
        std::fill(out, out + size_t(frames) * Channels, 0.0f);
        return mix_out(mix, out, long(frames), out_rate);
    }
    if (waiting_) waiting_ = false, started_ = false;
    if (!started_ || std::fabs(error) > JumpSeconds * rate_ || std::llabs(gap) > GapNs) {
        // How far the new position is behind the old one, in stream frames.
        const double back = play_pos_ - desired;
        const long fade = std::max(1L, long(std::lround(FadeSeconds * out_rate)));
        const bool hold = started_ && back > FadeSeconds * rate_;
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
            std::fill(out, out + size_t(frames) * Channels, 0.0f);
            return mix_out(mix, out, long(frames), out_rate);
        }
        chunk_start_ = int64_t(std::floor(desired)), chunk_size_ = chunk_used_ = 0;
        play_pos_ = double(chunk_start_);
        started_ = true;
        error = play_pos_ - desired;
    }
    error_.add(int64_t(error * line.ns));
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
bool Speaker::mix_out(float *mix, float *out, long produced, uint32_t out_rate) {
    // Equal-power crossfade from the old position (or from silence).
    for (long i = 0; i < produced && fade_pos_ < fade_len_; ++i, ++fade_pos_) {
        const double t = (double(fade_pos_) + 0.5) / double(fade_len_) * 1.5707963267948966;
        const float in = float(std::sin(t)), old = float(std::cos(t));
        for (uint32_t k = 0; k < Channels; ++k)
            out[i * Channels + k] = out[i * Channels + k] * in + fade_[fade_pos_ * Channels + k] * old;
    }
    // Gain ramps to its target; a stopping stream ramps to zero.
    const float target = stopping_.load(std::memory_order_relaxed) ? 0.0f : std::clamp(gain_.load(std::memory_order_relaxed), 0.0f, 1.0f);
    const float step = 1.0f / float(std::max(1L, long(std::lround(FadeSeconds * out_rate))));
    for (long i = 0; i < produced; ++i) {
        gain_now_ = gain_now_ < target ? std::min(target, gain_now_ + step) : std::max(target, gain_now_ - step);
        for (uint32_t k = 0; k < Channels; ++k) mix[i * Channels + k] += std::clamp(out[i * Channels + k], -1.0f, 1.0f) * gain_now_;
    }
    silent_.store(gain_now_ == 0.0f && target == 0.0f, std::memory_order_release);
    return (gain_now_ > 0 || target > 0) && produced > 0;
}

long Speaker::produce(float *dest, long frames, double ratio) {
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
        if (src_process(src_, &d) || (!d.input_frames_used && !d.output_frames_gen)) break;
        chunk_used_ += d.input_frames_used;
        produced += d.output_frames_gen;
    }
    return produced;
}

json Speaker::take_response() {
    uint64_t count = 0;
    int max = -1;
    std::vector<uint32_t> bins(ResponseBins);
    for (int i = 0; i < ResponseBins; ++i)
        if ((bins[size_t(i)] = response_[i].exchange(0, std::memory_order_relaxed))) count += bins[size_t(i)], max = i;
    const int64_t sum = response_sum_ns_.exchange(0, std::memory_order_relaxed);
    json out = {{"ssrc", ssrc_}, {"count", count}, {"sum_ns", sum}};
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

json Speaker::status() {
    json timing = probe_.summary();
    timing["applied_offset_us"] = offset_shown_ns_.load(std::memory_order_relaxed) / 1000;
    timing["applied_steps"] = offset_steps_.load(std::memory_order_relaxed);
    return {{"ssrc", ssrc_},       {"packets", packets_.load()}, {"duplicates", duplicates_.load()},        {"late", late_.load()},
            {"early", early_.load()}, {"rejected", rejected_.load()},      {"missing_frames", missing_.load()},
            {"jumps", jumps_.load()}, {"nacks", loss_.nacks()}, {"recovered", loss_.recovered()},
            {"unmapped", unmapped_.load()}, {"reports", reports_.load()},
            {"error", error_.take()}, {"timing", timing}};
}
}  // namespace ba
