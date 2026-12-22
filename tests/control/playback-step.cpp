// Native unit test: a player after its sender's clock is corrected by hours.
// Simulated time; no OS audio devices, engine process, network or Device runtime.
#include "../../native/audio_engine/core/playback.h"

#include <FLAC/stream_encoder.h>

#include <cmath>
#include <iostream>

static uint64_t host = 1000000000000;
uint64_t ba::host_now_ns() { return host; }

static void require(bool value, const std::string &reason) {
    if (!value) throw std::runtime_error(reason);
}
static FLAC__StreamEncoderWriteStatus keep(const FLAC__StreamEncoder *, const FLAC__byte data[], size_t size, uint32_t samples,
                                           uint32_t, void *out) {
    if (samples) static_cast<std::vector<uint8_t> *>(out)->assign(data, data + size);
    return FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
}
// One packet's FLAC frame of a steady level.
static std::vector<uint8_t> flac_frame() {
    std::vector<uint8_t> frame;
    FLAC__StreamEncoder *e = FLAC__stream_encoder_new();
    FLAC__stream_encoder_set_channels(e, ba::Channels), FLAC__stream_encoder_set_bits_per_sample(e, ba::Bits);
    FLAC__stream_encoder_set_sample_rate(e, 48000), FLAC__stream_encoder_set_blocksize(e, ba::Block);
    FLAC__stream_encoder_init_stream(e, keep, nullptr, nullptr, nullptr, &frame);
    const std::vector<FLAC__int32> pcm(ba::Block * ba::Channels, 1 << 21);
    FLAC__stream_encoder_process_interleaved(e, pcm.data(), ba::Block);
    FLAC__stream_encoder_finish(e), FLAC__stream_encoder_delete(e);
    return frame;
}

// One sender and one player at 48 kHz, 10 ms at a time.
struct Simulation {
    static constexpr int64_t Tick = 10000000, Session0 = 5000000000000;
    ba::Clock clock;
    std::vector<uint8_t> frame = flac_frame();
    std::unique_ptr<ba::Playback> player;
    int64_t elapsed = 0, sender_off = 0, next_block = 0, next_report = 0;
    explicit Simulation(int64_t off) : sender_off(off) {
        clock.update(int64_t(host), Session0, 0);
        player = std::make_unique<ba::Playback>(ba::json{{"rate", 48000}, {"position", 0}, {"delay_ms", 200}}, clock);
    }
    void correct_sender() { sender_off = 0, next_report = elapsed; }
    // Runs for `ms`; returns how many of them were audible.
    int run(int ms) {
        int audible = 0;
        for (int t = 0; t < ms; t += 10) {
            host += uint64_t(Tick), elapsed += Tick;
            const int64_t captured = elapsed * 48 / 1000000;
            if (elapsed >= next_report)
                player->set_timeline(uint32_t(captured), Session0 + elapsed + sender_off), next_report = elapsed + 250000000;
            for (; (next_block + 1) * ba::Block <= captured; ++next_block)
                player->buffer(uint32_t(next_block * ba::Block), frame.data(), frame.size());
            float mix[480 * ba::Channels] = {};
            player->render(mix, 480, Session0 + elapsed + Tick, 48000);
            if (std::fabs(mix[479 * ba::Channels]) > 0.1f) audible += 10;
        }
        return audible;
    }
};

int main() try {
    {
        // The sender slept 676 s and its clock is still that far behind when
        // this player starts; then the sender corrects it (2026-12-22).
        Simulation s(-676000000000);
        require(s.run(2000) == 0, "packets stamped 676 s ago were played");
        s.correct_sender();
        const int heard = s.run(2000);
        require(heard >= 1500, "after the correction only " + std::to_string(heard) + " of 2000 ms were audible");
        const auto late = s.player->counters().at("late").get<int64_t>();
        s.run(1000);
        require(s.player->counters().at("late") == late, "packets are still late after the correction");
    }
    {
        // It played well, then the sender slept: far ahead, then back.
        Simulation s(0);
        require(s.run(2000) >= 1500, "normal playback failed");
        s.sender_off = -30000000000000, s.next_report = s.elapsed;
        s.run(500);
        s.correct_sender();
        require(s.run(2000) >= 1500, "no recovery from an 8 h step");
    }
    {
        // A longer Response time still waits, and never plays audio twice.
        Simulation s(0);
        s.run(2000);
        s.player->set_delay(3000);
        require(s.run(2500) <= 50, "a longer Response time did not wait");
        require(s.run(1000) >= 500, "playback did not continue after the wait");
    }
    std::cout << "PASS: playback re-positions after a clock correction and waits for a longer Response time\n";
    return 0;
} catch (const std::exception &e) {
    std::cerr << "FAIL: " << e.what() << "\n";
    return 1;
}
