#pragma once
#include <algorithm>
#include <cstdint>

namespace ba {
constexpr double JumpSeconds = 0.02;  // beyond this, re-position instead of slewing
// Input that does not continue where the previous callback ended is a hole or
// an overlap (a device reconfiguring), not drift: re-position at once.
constexpr int64_t GapNs = 5000000;

// Keeps a device position on the Session timeline by nudging a rate.
struct Servo {
    static constexpr double Kp = 1e-5, Ki = 2e-8, Max = 1e-3;
    double filtered = 0, integral = 0;
    bool primed = false;
    void reset() { filtered = integral = 0, primed = false; }
    // error: device position minus desired position, in stream samples.
    double correction(double error) {
        filtered = primed ? filtered + 0.05 * (error - filtered) : error;
        primed = true;
        integral = std::clamp(integral + filtered, -Max / Ki, Max / Ki);
        return std::clamp(Kp * filtered + Ki * integral, -Max, Max);
    }
};
}  // namespace ba
