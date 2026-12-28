// One owner connection controls the Device and its Session slots.
#pragma once
#include "device_io.h"

namespace ba {
struct Engine;
void audio_priority();
void report_sessions();

class Device {
    DeviceIO io;
    std::atomic<Engine *> &session_slot(uint64_t context, bool opening, bool exclusive);
    void close(std::atomic<Engine *> &slot);
    bool follow_output();  // false: a calibration round keeps the output

   public:
    explicit Device(Adapter &adapter) : io(adapter) {}
    ~Device();
    json command(uint64_t context, const json &c);
};
}  // namespace ba
