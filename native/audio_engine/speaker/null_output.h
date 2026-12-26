// A clocked output sink for labs/tests. Run the normal render callback and
// meters, but discard its samples without opening an OS audio device.
#pragma once
#include "../engine/engine.h"
#include <atomic>
#include <chrono>
#include <thread>
#include <vector>

namespace ba {
class NullOutput {
    static constexpr uint32_t Rate = 48000, Frames = 480;  // 10 ms, stereo
    std::atomic<bool> running_{false};
    std::thread thread_;

   public:
    ~NullOutput() { stop(); }
    uint32_t start() {
        stop();
        running_ = true;
        thread_ = std::thread([this] {
            std::vector<float> block(Frames * 2);
            const uint64_t start = host_now_ns();
            for (uint64_t n = 0; running_; n += Frames) {
                ba_engine_render(block.data(), Frames, start + n * 1000000000ull / Rate);
                const uint64_t next = start + (n + Frames) * 1000000000ull / Rate, now = host_now_ns();
                if (next > now) std::this_thread::sleep_for(std::chrono::nanoseconds(next - now));
            }
        });
        return Rate;
    }
    void stop() {
        running_ = false;
        if (thread_.joinable()) thread_.join();
    }
};

// Only the output changes. Capture and other platform operations keep their
// usual adapters; tests use the synth (the engine's local input) as the input.
class NullOutputShell : public Shell {
    Shell &platform_;
    NullOutput output_;

   public:
    explicit NullOutputShell(Shell &platform) : platform_(platform) {}
    const char *output_backend() const override { return "null"; }
    uint32_t start_output() override { return output_.start(); }
    void stop_output() override { output_.stop(); }
    uint32_t start_capture(int slot, ba::CaptureSource source) override { return platform_.start_capture(slot, source); }
    void stop_capture(int slot) override { platform_.stop_capture(slot); }
    json playback_step(const std::string &direction) override { return platform_.playback_step(direction); }
};
}  // namespace ba
