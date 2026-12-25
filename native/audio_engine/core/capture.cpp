#include "capture.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>

#include "net.h"

namespace ba {
void CaptureRing::push(const float *in, uint32_t n, uint64_t host) {
    const uint64_t fw = frames_written.load(std::memory_order_relaxed), rw = records_written.load(std::memory_order_relaxed);
    if (fw + n - frames_read.load(std::memory_order_acquire) > Frames || rw - records_read.load(std::memory_order_acquire) >= Records) {
        overruns.fetch_add(1, std::memory_order_relaxed);
        diagnostics.record(Incident::capture_overrun, n, -1);
        return;
    }
    for (uint32_t i = 0; i < n; ++i) {
        const size_t at = size_t((fw + i) % Frames) * Channels;
        data[at] = in[i * 2], data[at + 1] = in[i * 2 + 1];
    }
    records[rw % Records] = {n, host};
    frames_written.store(fw + n, std::memory_order_release);
    records_written.store(rw + 1, std::memory_order_release);
}

void CaptureRing::discard() {
    frames_read.store(frames_written.load(std::memory_order_acquire), std::memory_order_release);
    records_read.store(records_written.load(std::memory_order_acquire), std::memory_order_release);
}

FLAC__StreamEncoderWriteStatus sender_write(const FLAC__StreamEncoder *, const FLAC__byte buffer[], size_t bytes, uint32_t samples,
                                            uint32_t, void *data) {
    auto &s = *static_cast<Sender *>(data);
    if (!samples) return FLAC__STREAM_ENCODER_WRITE_STATUS_OK;  // stream header: receivers build their own
    if (s.pending_.empty()) { s.diagnostics.record(Incident::send_failed); return ++s.send_errors_, FLAC__STREAM_ENCODER_WRITE_STATUS_OK; }
    const uint32_t timestamp = uint32_t(s.pending_.front());
    s.pending_.pop_front();
    uint8_t packet[1500];
    if (bytes + RtpHeader + SRTP_MAX_TRAILER_LEN > sizeof(packet)) {
        s.diagnostics.record(Incident::packet_too_large, 1, timestamp, int64_t(bytes));
        return ++s.send_errors_, FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
    }
    const uint16_t seq = uint16_t(s.next_index_.fetch_add(1, std::memory_order_relaxed));
    write_rtp(packet, seq, timestamp, s.ssrc_);
    memcpy(packet + RtpHeader, buffer, bytes);
    int size = int(RtpHeader + bytes);
    if (srtp_protect(s.srtp_, packet, &size) != srtp_err_status_ok) {
        s.diagnostics.record(Incident::send_failed, 1, timestamp, -1);
        return ++s.send_errors_, FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
    }
    s.history_.keep(seq, packet, size);
    s.octets_ += uint32_t(bytes);
    if (s.test_loss_.load() > 0 && s.loss_rng_() % 100 < unsigned(s.test_loss_.load())) return ++s.test_dropped_, FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
    if (s.loop_.load(std::memory_order_acquire)) s.ice_.send(LocalConn, packet, size_t(size));
    for (ConnId route : s.routes_)
        if (s.ice_.send(route, packet, size_t(size), true))
            ++s.sent_;
        else {
            ++s.send_errors_;
            s.diagnostics.record(Incident::send_failed, 1, timestamp);
        }
    return FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
}

void Sender::retransmit(const uint8_t *seqs, int count, ConnId from) {
    if (!serves(from) && std::find(standby_.begin(), standby_.end(), from) == standby_.end()) return;  // only to this stream's receivers
    for (int i = 0; i < count; ++i) {
        const uint8_t *data = nullptr;
        int size = 0;
        if (!history_.find(read16(seqs + 2 * i), data, size)) {
            diagnostics.record(Incident::history_unavailable, 1, read16(seqs + 2 * i)); continue;
        }
        if (test_loss_.load() > 0 && loss_rng_() % 100 < unsigned(test_loss_.load())) ++test_dropped_;  // a lost resend: the next input is asked
        else if (ice_.send(from, data, size_t(size))) ++retransmits_;
        else diagnostics.record(Incident::send_failed, 1, read16(seqs + 2 * i));
    }
}

Sender::Sender(const json &c, Ice &ice) : microphone_(c.value("source", "system") == "mic"), ice_(ice) {
    ssrc_ = c.at("ssrc");
    if (const char *loss = std::getenv("BA_TEST_LOSS")) test_loss_.store(std::atoi(loss));  // the regression's --loss
    key_ = c.at("key").get<std::string>();
    srtp_ = make_srtp(ssrc_, key_);
    encoder_ = FLAC__stream_encoder_new();
    if (!encoder_) fail("FLAC encoder allocation failed");
}

void Sender::set_input_rate(uint32_t rate) {
    if (!stream_rate(rate)) fail("unsupported capture rate " + std::to_string(rate));
    FLAC__stream_encoder_set_channels(encoder_, Channels);
    FLAC__stream_encoder_set_bits_per_sample(encoder_, Bits);
    FLAC__stream_encoder_set_sample_rate(encoder_, rate);
    FLAC__stream_encoder_set_blocksize(encoder_, Block);
    FLAC__stream_encoder_set_compression_level(encoder_, 2);
    FLAC__stream_encoder_set_streamable_subset(encoder_, true);
    if (FLAC__stream_encoder_init_stream(encoder_, sender_write, nullptr, nullptr, nullptr, this) != FLAC__STREAM_ENCODER_INIT_STATUS_OK)
        fail("FLAC encoder init failed");
    rate_.store(rate, std::memory_order_release);
}

Sender::~Sender() {
    if (encoder_) FLAC__stream_encoder_delete(encoder_);
    if (srtp_) srtp_dealloc(srtp_);
}

void Sender::drain(CaptureRing &ring, const Clock &clock, float volume) {
    // Listeners play a knob that was never read as full. One that cannot be read
    // any more has not moved: a closing capture loses it before its stream ends.
    knob_.store(volume, std::memory_order_relaxed);
    if (volume < 0) volume = volume_.load(std::memory_order_relaxed);
    if (volume_.exchange(volume, std::memory_order_relaxed) != volume) report_due_ = true;
    const uint32_t rate = rate_.load(std::memory_order_acquire);
    if (!rate) return ring.discard();
    const double frame_ns = 1e9 / rate;
    while (ring.records_read.load() < ring.records_written.load(std::memory_order_acquire)) {
        const auto record = ring.records[ring.records_read.load() % CaptureRing::Records];
        const uint64_t first = ring.frames_read.load();
        int64_t session = 0;
        if (!clock.map(record.host, session)) fail("capture before clock mapping");
        uint32_t skip = 0;  // leading frames of this record that repeat time already sent
        if (!anchored_) {
            // Stream frame 0 is the first captured frame, at this Session time.
            anchored_ = report_due_ = true;
            line_ = {pos_, session, frame_ns};
            emit_context(ice_.context, {{"event", "capture_started"}, {"ssrc", ssrc_}, {"rate", rate}});
        } else if (const int64_t gap = int64_t(record.host - next_host_); std::llabs(gap) > GapNs) {
            // The device timeline has a hole or an overlap. A hole stays in the
            // stream as missing blocks; repeated time is dropped. The line goes on.
            ++jumps_, report_due_ = true; diagnostics.record(Incident::capture_discontinuity, 1, pos_, gap);
            if (gap > 0) {
                pos_ += std::llround(double(gap) / frame_ns);
                pos_ = (pos_ + Block - 1) / Block * Block, filled_ = 0;
            } else {
                skip = uint32_t(std::min<int64_t>(record.frames, std::llround(double(-gap) / frame_ns)));
            }
        }
        next_host_ = record.host + uint64_t(record.frames) * 1000000000ull / rate;
        if (skip < record.frames) {
            // Follow the device clock: where the line puts this frame, against
            // when it was captured. Ahead (error > 0): frames are shorter.
            const double captured = double(session) + skip * frame_ns;
            double error = (line_.at(pos_) - captured) / frame_ns;
            if (std::fabs(error) > JumpSeconds * rate) {
                ++jumps_, report_due_ = true; diagnostics.record(Incident::source_clock_step, 1, pos_, int64_t(error * frame_ns));
                servo_.reset();
                line_ = {pos_, int64_t(std::llround(captured)), frame_ns};
                error = 0;
            }
            error_.add(int64_t(error * frame_ns));
            line_ = {pos_, int64_t(std::llround(line_.at(pos_))), frame_ns * (1.0 - servo_.correction(error))};
            for (uint32_t done = skip; done < record.frames;) {
                const size_t from = size_t((first + done) % CaptureRing::Frames);
                const uint32_t n = std::min<uint32_t>(record.frames - done, uint32_t(CaptureRing::Frames - from));
                append(ring.data.get() + from * Channels, n);
                done += n;
            }
        }
        frames_ += record.frames;
        ring.frames_read.store(first + record.frames, std::memory_order_release);
        ring.records_read.fetch_add(1, std::memory_order_release);
    }
    position_.store(pos_, std::memory_order_relaxed);
    if (anchored_ && (report_due_ || next_host_ >= report_host_)) send_report(next_host_);
}

// Every 250 ms, and at once after a change: the stream's line for receivers.
void Sender::send_report(uint64_t host) {
    report_due_ = false, report_host_ = host + 250000000ull;
    uint8_t packet[SenderReport + SRTP_MAX_TRAILER_LEN];
    write_report(packet, {ssrc_, uint32_t(pos_), int64_t(std::llround(line_.at(pos_))), volume_.load(std::memory_order_relaxed)},
                 uint32_t(next_index_.load()), octets_);
    int size = SenderReport;
    if (srtp_protect_rtcp(srtp_, packet, &size) != srtp_err_status_ok) return void(++send_errors_);
    if (loop_.load(std::memory_order_acquire)) ice_.send(LocalConn, packet, size_t(size));
    for (ConnId route : routes_) ice_.send(route, packet, size_t(size));
    ++reports_;
}

// Collects frames into fixed blocks; each block becomes one packet.
void Sender::append(const float *data, uint32_t frames) {
    for (uint32_t i = 0; i < frames; ++i) {
        if (!filled_) block_pos_ = pos_;
        block_[filled_ * 2] = data[i * 2], block_[filled_ * 2 + 1] = data[i * 2 + 1];
        ++pos_;
        if (++filled_ == Block) {
            FLAC__int32 pcm[Block * Channels];
            const float full = float((1 << (Bits - 1)) - 1);
            for (uint32_t k = 0; k < Block * Channels; ++k) {
                block_[k] = std::clamp(block_[k], -1.0f, 1.0f);
                pcm[k] = FLAC__int32(std::lrint(block_[k] * full));
            }
            pending_.push_back(block_pos_);
            if (!FLAC__stream_encoder_process_interleaved(encoder_, pcm, Block)) fail("FLAC encoder failed");
            if (!microphone_) capture_level_.sample(block_, Block * Channels, host_now_ns());
            filled_ = 0;
        }
    }
}

json Sender::counters(const CaptureRing &ring) const {
    auto incidents = diagnostics.snapshot(); incidents.update(ring.diagnostics.snapshot());
    json out = {{"incidents", incidents}, {"rate", rate_.load()}, {"frames", frames_.load()}, {"ssrc", ssrc_}, {"sent", sent_.load()}, {"send_errors", send_errors_.load()},
                {"overruns", ring.overruns.load()}, {"jumps", jumps_.load()}, {"retransmits", retransmits_.load()}};
    if (const float knob = knob_.load(std::memory_order_relaxed); !microphone_ && knob >= 0) out["volume"] = knob;
    return out;
}

json Sender::status(const CaptureRing &ring) {
    return {{"ssrc", ssrc_},           {"frames", frames_.load()},        {"sent", sent_.load()},     {"send_errors", send_errors_.load()},
            {"overruns", ring.overruns.load()}, {"jumps", jumps_.load()},
            {"retransmits", retransmits_.load()}, {"test_dropped", test_dropped_.load()}, {"reports", reports_.load()},
            {"volume", volume_.load(std::memory_order_relaxed)}, {"error", error_.take()}};
}
}  // namespace ba
