// Linux shell for the audio engine: no sound device. Output is rendered on a
// timer and discarded; the only capture source is a test tone. The engine
// still runs ICE, SRTP, the clock and the level meters, which is what lab VMs
// (no sound card, no audio) need. A real Linux backend would replace this file.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <time.h>
#include <vector>

#include "../../core/engine.h"

namespace {
constexpr uint32_t Rate = 48000, Frames = 480;  // 10 ms blocks

// Calls block(start + n * 10 ms) for n = 0, 1, ... on an ideal clock until stopped.
struct Ticker {
    std::atomic<bool> running{false};
    std::thread thread;
    template <class F>
    void start(F block) {
        running = true;
        thread = std::thread([this, block] {
            const uint64_t start = ba::host_now_ns();
            for (uint64_t n = 0; running; n += Frames) {
                block(n, start + n * 1000000000ull / Rate);
                const uint64_t next = start + (n + Frames) * 1000000000ull / Rate, now = ba::host_now_ns();
                if (next > now) std::this_thread::sleep_for(std::chrono::nanoseconds(next - now));
            }
        });
    }
    void stop() {
        running = false;
        if (thread.joinable()) thread.join();
    }
    ~Ticker() { stop(); }
};

class LinuxShell : public ba::Shell {
    Ticker output_;
    std::map<int, std::unique_ptr<Ticker>> captures_;

   public:
    ~LinuxShell() override { stop_output(); }

    uint32_t start_output() override {
        output_.stop();
        output_.start([](uint64_t, uint64_t at) {
            static thread_local std::vector<float> block(Frames * 2);
            ba_engine_render(block.data(), Frames, at);
        });
        return Rate;
    }

    void stop_output() override { output_.stop(); }

    // 440 Hz at -12 dBFS, like the Windows and macOS test tone.
    uint32_t start_capture(int slot, const std::string &source) override {
        if (source != "tone") throw std::runtime_error("unsupported capture source " + source + " (no sound device)");
        auto ticker = std::make_unique<Ticker>();
        ticker->start([slot](uint64_t n, uint64_t at) {
            static thread_local std::vector<float> block(Frames * 2);
            for (uint32_t i = 0; i < Frames; ++i)
                block[i * 2] = block[i * 2 + 1] = 0.25f * float(std::sin(2 * 3.14159265358979323846 * 440.0 * double(n + i) / Rate));
            ba_engine_capture(slot, block.data(), Frames, at);
        });
        captures_[slot] = std::move(ticker);
        return Rate;
    }

    void stop_capture(int slot) override { captures_.erase(slot); }
};
}  // namespace

uint64_t ba::host_now_ns() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
}

int main(int argc, const char **argv) {
    LinuxShell shell;
    return ba::run(shell, argc, argv);
}
