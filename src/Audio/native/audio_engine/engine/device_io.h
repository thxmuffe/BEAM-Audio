// Device hardware leases. Only the control thread opens and closes devices.
// Each Session has its own capture rings, sender clocks and playback buffers.
#pragma once
#include "../adapters/adapter.h"
#include <array>
#include <atomic>
#include <stdexcept>

namespace ba {
constexpr int MaxCaptures = 4;
class DeviceIO {
    struct Input {
        CaptureSource source{};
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
    Adapter &adapter;
    explicit DeviceIO(Adapter &s) : adapter(s) {}

    uint32_t start_output() {
        if (!open) rate = adapter.start_output(), open = true;
        ++outputs;
        return rate;
    }
    void stop_output() {
        if (!--outputs && open) adapter.stop_output(), open = false;
    }
    // Moves a running output to the speaker now chosen. Its rate; 0: not in use.
    uint32_t follow_output() {
        if (!outputs) return 0;
        if (open && adapter.output_moved()) adapter.stop_output(), open = false;
        if (!open) rate = adapter.start_output(), open = true;
        return rate;
    }
    uint32_t start_capture(std::atomic<int> &route, ba::CaptureSource source) {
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
        input.rate = adapter.start_capture(free_slot, source);
        input.users = 1;
        route.store(free_slot);
        return input.rate;
    }
    void stop_capture(std::atomic<int> &route) {
        const int slot = route.exchange(-1);
        if (!--inputs[slot].users) adapter.stop_capture(slot);
    }
};
}
