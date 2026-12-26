// One owner connection controls the Device and its Session slots.
#pragma once
#include "device_io.h"

namespace ba {
struct Engine;
void audio_priority();
void report_sessions();

class Device {
    DeviceIO io;
    void close(std::atomic<Engine *> &slot);
    void follow_output();

   public:
    explicit Device(Shell &shell) : io(shell) {}
    ~Device();
    json command(uint64_t context, const json &c);
};
}  // namespace ba
