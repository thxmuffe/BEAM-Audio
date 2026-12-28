// Native unit test: a player after its sender's clock is corrected by hours,
// and the Response time a player says it needs when its output reads in large chunks.
// Simulated time; no OS audio devices, engine process, network or Device runtime.
#include "../../../src/Audio/native/audio_engine/playback/playback.h"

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
    float level = 0;  // the last sample played
    bool sending = true, counted = false;  // counted: as a stream in the mix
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
            if (sending && elapsed >= next_report)
                player->set_timeline(uint32_t(captured), Session0 + elapsed + sender_off), next_report = elapsed + 250000000;
            for (; (next_block + 1) * ba::Block <= captured; ++next_block)
                if (sending) player->buffer(uint32_t(next_block * ba::Block), frame.data(), frame.size());
            float mix[480 * ba::Channels] = {};
            counted = player->render(mix, 480, Session0 + elapsed + Tick, 48000);
            level = std::fabs(mix[479 * ba::Channels]);
            if (level > 0.1f) audible += 10;
        }
        return audible;
    }
};

// A player whose output fetches `chunk` frames at a time (a locked iPhone: 4096).
// Each packet arrives 30 ms after its last frame was captured.
struct Chunks {
    int64_t late = 0, needed_ms = 0;
    Chunks(uint32_t chunk, int64_t delay_ms) {
        constexpr int64_t Session0 = 5000000000000, Step = 1000000, Network = 30, Lead = 10000000;
        const uint64_t start = host;
        ba::Clock clock;
        clock.update(int64_t(start), Session0, 0);
        ba::Playback player(ba::json{{"rate", 48000}, {"position", 0}, {"delay_ms", delay_ms}}, clock);
        const std::vector<uint8_t> frame = flac_frame();
        std::vector<float> mix(chunk * ba::Channels);
        int64_t block = 0, rendered = 0;
        for (int64_t ms = 0; ms < 5000; ++ms) {
            host = start + uint64_t(ms * Step);
            if (ms % 250 == 0) player.set_timeline(uint32_t(ms * 48), Session0 + ms * Step);
            for (; (block + 1) * ba::Block <= (ms - Network) * 48; ++block)
                player.buffer(uint32_t(block * ba::Block), frame.data(), frame.size());
            if (ms * 48 >= rendered * chunk)
                player.render(mix.data(), chunk, Session0 + rendered++ * chunk * 1000000000 / 48000 + Lead, 48000);
            // Starting up is not what is measured.
            if (ms == 1000) player.take_response(), late = player.counters().at("late");
        }
        late = player.counters().at("late").get<int64_t>() - late;
        needed_ms = player.take_response().at("max_ms");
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
    {
        // The broadcaster's knob: heard at once, whatever the Response time.
        Simulation s(0);
        s.run(1000);
        const float full = s.level;
        for (const float knob : {0.5f, 0.0f, 1.0f}) {
            s.player->set_volume(knob);
            s.run(30);
            require(std::fabs(s.level - full * knob * knob) < 0.01f, "volume " + std::to_string(knob) + " was not applied");
        }
    }
    {
        // The sender quits: what has arrived plays out, then the stream no
        // longer takes a share of the mix. A short gap keeps it.
        Simulation s(0);
        s.run(1000);
        require(s.counted, "a playing stream was not counted");
        s.sending = false, s.run(500), s.sending = true;
        require(s.counted, "a 300 ms gap took the stream out of the mix");
        s.run(1000), s.sending = false, s.run(1000);
        require(!s.counted, "a stream without audio still turns the others down");
        s.sending = true, s.run(500);
        require(s.counted, "a stream that came back was not counted");
    }
    for (const uint32_t chunk : {512u, 4096u}) {
        const int64_t needed = Chunks(chunk, 1000).needed_ms, late = Chunks(chunk, needed).late;
        require(late == 0, std::to_string(late) + " packets came late at the " + std::to_string(needed) +
                " ms a player reading " + std::to_string(chunk) + " frames at a time said it needs");
        require(needed <= 30 + 10 + 4 + 5 + int64_t(chunk) / 48, "a player asks for more than it needs");
    }
    std::cout << "PASS: playback re-positions after a clock correction, waits for a longer Response time, follows the stream's volume "
                 "and counts its output's chunk in the time it needs\n";
    return 0;
} catch (const std::exception &e) {
    std::cerr << "FAIL: " << e.what() << "\n";
    return 1;
}
