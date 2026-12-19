// Speaker recorder: writes what the engine hands the output (the mix, after
// gain and clamping) to a 32-bit float stereo WAV, for tests. The audio thread
// only copies into a lock-free ring; a writer thread does the file I/O, so
// recording never blocks the callback. A full ring drops whole callbacks and
// counts them: a test asserts none, so a gap in the file is never the recorder's.
//
// The file has no timestamps. The first frame's host and Session time are
// kept, and frames are taken as continuous; callbacks that arrive more than
// 2 ms off that are counted as discontinuities.
#pragma once
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <thread>

namespace ba {
class Recorder {
    uint32_t channels_ = 2;  // mono inputs use only the first sample of each stereo frame
    static constexpr uint64_t RingFrames = 1u << 18;  // 5.5 s at 48 kHz
    static constexpr int64_t DiscontinuityNs = 2000000;
    // RIFF header: 12 + fmt (8 + 18) + fact (8 + 4) + data (8).
    static constexpr long HeaderBytes = 58;

   public:
    struct Result {
        std::string path;
        uint64_t frames = 0;
        uint32_t rate = 0;
        uint64_t first_host_ns = 0;
        int64_t first_session_ns = -1;  // -1: the clock was not mapped yet
        uint64_t dropped_frames = 0;    // ring full
        uint64_t discontinuities = 0;
        bool rate_changed = false;
        float peak = 0;
        uint64_t clipped = 0;  // samples at full scale
    };

    ~Recorder() { stop(); }

    bool recording() const { return active_.load(); }

    // Control thread. False if already recording or the file cannot be created.
    bool start(const std::string &path, uint32_t channels = 2) {
        if (active_.load() || channels < 1 || channels > 2) return false;
        channels_ = channels;
        file_ = std::fopen(path.c_str(), "wb");
        if (!file_) return false;
        path_ = path;
        ring_.reset(new float[RingFrames * channels_]());
        written_.store(0), read_atomic_.store(0), read_ = 0;
        first_ = true, rate_ = 0, frames_ = 0, dropped_ = 0, discontinuities_ = 0;
        rate_changed_ = false, peak_ = 0, clipped_ = 0, first_host_ = 0, first_session_ = -1, expected_ = 0;
        write_header(0, 0);
        draining_ = true;
        writer_ = std::thread([this] {
            while (draining_.load()) {
                drain();
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
        });
        active_.store(true);
        return true;
    }

    // Control thread: stop, finish the file and report. Safe to call when idle.
    Result stop() {
        Result r;
        if (!active_.exchange(false)) return r;
        while (pushing_.load()) std::this_thread::yield();  // the callback in flight finishes
        draining_ = false;
        writer_.join();
        drain();
        r.path = path_, r.frames = frames_, r.rate = rate_, r.first_host_ns = first_host_, r.first_session_ns = first_session_;
        r.dropped_frames = dropped_, r.discontinuities = discontinuities_, r.rate_changed = rate_changed_;
        r.peak = peak_, r.clipped = clipped_;
        write_header(r.rate, uint32_t(std::min<uint64_t>(r.frames, UINT32_MAX)));
        std::fclose(file_);
        file_ = nullptr;
        ring_.reset();
        return r;
    }

    // Audio thread: interleaved stereo float, the first frame reaching the
    // speaker at host_ns (and session_ns, or -1 if unmapped).
    void push(const float *in, uint32_t frames, uint64_t host_ns, int64_t session_ns, uint32_t rate) {
        if (!active_.load()) return;
        pushing_.store(true);
        if (active_.load()) {
            if (first_) {
                first_ = false, rate_ = rate, first_host_ = host_ns, first_session_ = session_ns;
            } else {
                if (rate != rate_) rate_changed_ = true;
                const int64_t off = int64_t(host_ns) - int64_t(expected_);
                if (off > DiscontinuityNs || off < -DiscontinuityNs) ++discontinuities_;
            }
            expected_ = host_ns + uint64_t(frames) * 1000000000ull / std::max<uint32_t>(rate, 1);
            for (uint32_t i = 0; i < frames * channels_; ++i) {
                const float a = std::abs(in[channels_ == 1 ? i * 2 : i]);
                if (a > peak_) peak_ = a;
                if (a >= 1.0f) ++clipped_;
            }
            const uint64_t w = written_.load(std::memory_order_relaxed);
            if (RingFrames - (w - read_atomic_.load(std::memory_order_acquire)) < frames) {
                dropped_ += frames;
            } else {
                for (uint32_t i = 0; i < frames; ++i) {
                    const uint64_t at = ((w + i) & (RingFrames - 1)) * channels_;
                    ring_[at] = in[i * 2];
                    if (channels_ == 2) ring_[at + 1] = in[i * 2 + 1];
                }
                frames_ += frames;
                written_.store(w + frames, std::memory_order_release);
            }
        }
        pushing_.store(false);
    }

   private:
    // Writer thread (and stop, after it has joined): ring to file.
    void drain() {
        const uint64_t w = written_.load(std::memory_order_acquire);
        while (read_ < w) {
            const uint64_t n = std::min<uint64_t>(w - read_, RingFrames - (read_ & (RingFrames - 1)));
            std::fwrite(&ring_[(read_ & (RingFrames - 1)) * channels_], sizeof(float) * channels_, size_t(n), file_);
            read_ += n;
            read_atomic_.store(read_, std::memory_order_release);
        }
    }

    // IEEE float WAV: fmt 18 bytes, a fact chunk, then the samples. Written
    // with zero sizes at the start and patched at the end; a crashed engine
    // leaves zero sizes, which readers can recover from the file length.
    void write_header(uint32_t rate, uint32_t frames) {
        const uint32_t data = frames * channels_ * 4;
        uint8_t h[HeaderBytes];
        uint8_t *p = h;
        auto tag = [&](const char *s) { std::memcpy(p, s, 4), p += 4; };
        auto u32 = [&](uint32_t v) { for (int i = 0; i < 4; ++i) *p++ = uint8_t(v >> (8 * i)); };
        auto u16 = [&](uint16_t v) { *p++ = uint8_t(v), *p++ = uint8_t(v >> 8); };
        tag("RIFF"), u32(uint32_t(HeaderBytes - 8) + data), tag("WAVE");
        tag("fmt "), u32(18), u16(3), u16(channels_), u32(rate), u32(rate * channels_ * 4), u16(channels_ * 4), u16(32), u16(0);
        tag("fact"), u32(4), u32(frames);
        tag("data"), u32(data);
        std::fseek(file_, 0, SEEK_SET);
        std::fwrite(h, 1, sizeof(h), file_);
        std::fseek(file_, 0, SEEK_END);
    }

    std::atomic<bool> active_{false}, pushing_{false}, draining_{false};
    std::atomic<uint64_t> written_{0}, read_atomic_{0};
    uint64_t read_ = 0;  // writer thread
    std::unique_ptr<float[]> ring_;
    std::FILE *file_ = nullptr;
    std::string path_;
    std::thread writer_;
    // Audio thread while active; read by stop() after the callback has left.
    bool first_ = true, rate_changed_ = false;
    uint32_t rate_ = 0;
    uint64_t frames_ = 0, dropped_ = 0, discontinuities_ = 0, clipped_ = 0, first_host_ = 0, expected_ = 0;
    int64_t first_session_ = -1;
    float peak_ = 0;
};
}  // namespace ba
