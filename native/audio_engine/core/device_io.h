// Device hardware leases. Only the control thread opens and closes devices.
// Each Session has its own capture rings, sender clocks and playback buffers.
#pragma once
#include "engine.h"
#include <array>
#include <atomic>
#include <stdexcept>

namespace ba {
constexpr int MaxCaptures = 4;
class DeviceIO {
    struct Input {
        std::string source;
        uint32_t rate = 0;
        unsigned users = 0;
    };
    std::array<Input, MaxCaptures> inputs;
    unsigned outputs = 0;  // Sessions that use it; it may be closed meanwhile (follow_output)
    bool open = false;
    uint32_t rate = 0;

public:
    // Calibration corrects the hardware presentation timestamp for all Sessions.
    std::atomic<int64_t> output_correction_ns{0};
    Shell &shell;
    explicit DeviceIO(Shell &s) : shell(s) {}

    uint32_t start_output() {
        if (!open) rate = shell.start_output(), open = true;
        ++outputs;
        return rate;
    }
    void stop_output() {
        if (!--outputs && open) shell.stop_output(), open = false;
    }
    // Moves a running output to the speaker now chosen. Its rate; 0: not in use.
    uint32_t follow_output() {
        if (!outputs) return 0;
        if (open && shell.output_moved()) shell.stop_output(), open = false;
        if (!open) rate = shell.start_output(), open = true;
        return rate;
    }
    // Each hardware input's volume knob (ba_engine_capture_volume).
    static inline std::array<std::atomic<float>, MaxCaptures> volumes{};
    static float volume(int slot) { return slot < 0 ? -1.0f : volumes[size_t(slot)].load(std::memory_order_relaxed); }
    // Unknown/transient OS reads must not replace a known knob with full scale
    // or unmute it. Negative, as a newly opened capture starts: not known.
    static void set_volume(int slot, float volume) {
        if (slot >= 0 && slot < MaxCaptures && volume >= 0 && volume <= 1)
            volumes[size_t(slot)].store(volume, std::memory_order_relaxed);
    }

    uint32_t start_capture(std::atomic<int> &route, const std::string &source) {
        int free_slot = -1;
        for (int i = 0; i < MaxCaptures; ++i) {
            auto &input = inputs[i];
            if (input.users && input.source == source) {
                ++input.users;
                route.store(i);
                return input.rate;
            }
            if (!input.users && free_slot < 0) free_slot = i;
        }
        if (free_slot < 0) throw std::runtime_error("too many hardware inputs");
        auto &input = inputs[free_slot];
        input.source = source;
        volumes[size_t(free_slot)].store(-1.0f, std::memory_order_relaxed);
        input.rate = shell.start_capture(free_slot, source);
        input.users = 1;
        route.store(free_slot);
        return input.rate;
    }
    void stop_capture(std::atomic<int> &route) {
        const int slot = route.exchange(-1);
        if (!--inputs[slot].users) shell.stop_capture(slot);
    }
};
}
