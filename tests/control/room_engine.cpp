// A simulated room for Session calibration tests: the real engine core with a
// fake sound card. Every Device in the test runs this program with its own
// BA_TEST_ROOM_SEAT. Each seat has two outputs and one microphone (delivered,
// like every engine capture, as interleaved stereo). All seats
// share one memory-mapped file (BA_TEST_ROOM): each writes its mono output
// mix there, and every microphone hears its own seat 50 ms later and the others
// 55 ms later, plus a 3 ms capture timestamp offset. Each seat plays 3 dB quieter
// and hears 2 dB better than the one before, and starts with another volume. Built by cli-session-calibration-integration.py.
#include "engine/common.h"
#include "engine/engine.h"
#include "adapters/shared/volume_keys.h"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <fcntl.h>
#include <string>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>
#include <utility>

namespace ba {
uint64_t host_now_ns() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
}  // namespace ba

namespace {
constexpr int Rate = 48000, Block = 480, Seats = 8, Delay = Rate / 20, Apart = Rate / 200;

struct Room : ba::Adapter {
    std::thread thread;
    std::atomic<bool> running{false}, measuring{false};
    std::atomic<int> slot{-1};
    float *room = nullptr;
    int seat = std::atoi(std::getenv("BA_TEST_ROOM_SEAT"));

    Room() {
        const int fd = open(std::getenv("BA_TEST_ROOM"), O_RDWR | O_CREAT, 0600);
        if (fd < 0 || ftruncate(fd, (Seats * Rate + Seats) * sizeof(float))) std::abort();
        room = static_cast<float *>(mmap(nullptr, (Seats * Rate + Seats) * sizeof(float), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0));
        if (room == MAP_FAILED || seat < 0 || seat >= Seats) std::abort();
    }
    std::atomic<float> knob{0.5f + 0.1f * seat};
    std::string chosen{"room"};  // the same sound under another ID: a switch of outputs
    void choose_output(const std::string &id) override { chosen = id.empty() ? "room" : id; }
    std::vector<Output> outputs() override { return {{"Room", 2, true, false, knob.load(), chosen}}; }
    ba::VolumeKeys keys;  // as macOS and iOS count presses
    float set_output_volume(float volume) override {  // seen a moment later, as on iOS
        keys.own_move(int64_t(ba::host_now_ns()));
        return knob.exchange(volume);
    }
    // The person presses the volume keys until the volume is here.
    void press_to(float volume) {
        knob = volume;
        const int presses = keys.read("room", volume, int64_t(ba::host_now_ns()));
        for (int i = 0; i < std::abs(presses); ++i) ba::emit({{"event", "volume_key"}, {"step", presses > 0 ? 1 : -1}});
    }
    uint32_t device_channels(bool input) const override { return input ? 1 : 2; }
    uint32_t start_capture(int n, ba::CaptureSource) override {
        if (n == ba::MeasurementSlot) measuring = true;
        else slot = n;
        return Rate;
    }
    void stop_capture(int n) override {
        if (n == ba::MeasurementSlot) return measuring.store(false);
        slot.store(-1);
        std::this_thread::sleep_for(std::chrono::milliseconds(300));  // as long as a Mac may take
    }
    uint32_t start_output() override {
        running = true;
        keys.read("room", knob, int64_t(ba::host_now_ns()));
        thread = std::thread([this] {
            float out[Block * 2] = {}, mic[Block * 2];  // capture frames are interleaved stereo too
            uint64_t now = ba::host_now_ns();
            auto next = std::chrono::steady_clock::now();
            while (running) {
                // After the sound: a knob per seat that a test can turn (0: untouched).
                if (const float asked = std::exchange(room[Seats * Rate + seat], 0.f)) press_to(asked);
                ba_engine_render(out, Block, now);
                const int at = int(now % 1000000000 * Rate / 1000000000);
                const float loud = std::pow(10.f, -3.f * seat / 20) * knob, sensitive = std::pow(10.f, 2.f * seat / 20);
                for (int i = 0; i < Block; ++i) {
                    room[seat * Rate + (at + i) % Rate] = loud * (out[2 * i] + out[2 * i + 1]);
                    float heard = 0;
                    for (int s = 0; s < Seats; ++s) heard += sensitive * room[s * Rate + (at + i + Rate - Delay - (s == seat ? 0 : Apart)) % Rate];
                    mic[2 * i] = mic[2 * i + 1] = heard;
                }
                if (measuring) ba_engine_capture(ba::MeasurementSlot, mic, Block, now + 3000000);
                if (slot >= 0) ba_engine_capture(slot, mic, Block, now + 3000000);
                now += 10000000;
                std::this_thread::sleep_until(next += std::chrono::milliseconds(10));
            }
        });
        return Rate;
    }
    void stop_output() override {
        running = false;
        if (thread.joinable()) thread.join();
        std::fill(room + seat * Rate, room + (seat + 1) * Rate, 0.f);  // a stopped speaker is silent
    }
};
}  // namespace

int main(int argc, char **argv) {
    Room room;
    return ba::run(room, argc, const_cast<const char **>(argv));
}
