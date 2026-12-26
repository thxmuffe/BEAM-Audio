// One microphone and its sample clock during an acoustic measurement.
#pragma once
#include "../recording/recorder.h"

namespace ba {
struct MeasurementInput {
    Recorder mic;
    uint32_t rate = 0, channels = 0, base = 0;
    std::string name;
    uint64_t next_host = 0;
    std::atomic<bool> hearing{false};
};
}  // namespace ba
