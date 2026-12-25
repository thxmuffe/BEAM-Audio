#pragma once
#include <cmath>
#include <cstdint>
#include <mutex>
#include <string>

namespace ba {
// Follow volume changes, not levels: turns the readings of an output's own
// volume (0 to 1) into volume key presses, +1 or -1 each, for the Session's
// volume (ba_session_volume). For systems that tell where the volume went, not
// which key was pressed. A slider moved as far counts as as many presses.
class VolumeKeys {
    static constexpr float Step = 1 / 16.f;                // one press on Apple's systems
    static constexpr int64_t Settle = 1'000'000'000;       // an output that just connected finds its volume
    static constexpr int64_t SamePress = 60'000'000;       // one press can be told several times
    std::mutex mutex_;
    std::string output_;
    float at_ = -1;
    int64_t quiet_until_ = 0, last_ = 0;
    bool once_ = false;

   public:
    // At the top a press changes nothing, so nothing tells of it. Stay a whole
    // step below: the systems count in steps, and closer may still be the top.
    static constexpr float BelowTop = 1 - Step;

    // The app is about to move the volume itself: its next reading is no press.
    void own_move(int64_t now) {
        std::lock_guard<std::mutex> lock(mutex_);
        quiet_until_ = now + Settle, once_ = true;
    }
    // Other volumes may follow for a moment: none of them is a press.
    void settle(int64_t now) {
        std::lock_guard<std::mutex> lock(mutex_);
        quiet_until_ = now + Settle, once_ = false;
    }
    // Presses since the last reading. At its end the volume no longer moves:
    // there, being told the same volume again is a press.
    int read(const std::string &output, float volume, int64_t now) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!(volume >= 0 && volume <= 1)) return 0;
        if (output != output_ || at_ < 0) output_ = output, quiet_until_ = now + Settle, once_ = false, at_ = volume;
        if (now < quiet_until_) {
            if (once_) quiet_until_ = 0;
            at_ = volume, last_ = now;
            return 0;
        }
        int presses = int(std::lround((volume - at_) / Step));
        const int end = volume >= 1 ? 1 : volume <= 0 ? -1 : 0;
        if (!presses && end && (volume != at_ || now - last_ > SamePress)) presses = end;
        if (presses) at_ = volume, last_ = now;
        return presses;
    }
};
}  // namespace ba
