#include "../../../src/Audio/native/audio_engine/adapters/shared/volume_keys.h"
#undef NDEBUG
#include <cassert>
#include <iostream>

int main() {
    ba::VolumeKeys keys;
    int64_t now = 0;
    const auto after = [&](int ms, float volume, const char *output = "speaker") { return keys.read(output, volume, now += ms * 1000000ll); };
    assert(after(0, .5f) == 0);         // where the presses start from
    assert(after(2000, .5625f) == 1);
    assert(after(200, .5f) == -1);
    assert(after(200, .75f) == 4);      // a slider, as far as four presses
    assert(after(200, .76f) == 0 && after(200, .77f) == 0 && after(200, .79f) == 1);  // a slow one adds up
    assert(after(200, .98f) == 3 && after(200, 1) == 1);  // the last bit to the top is a press
    assert(after(1, 1) == 0);           // told twice
    assert(after(100, 1) == 1 && after(100, 1) == 1);     // at the top it no longer moves: every press counts
    assert(after(100, .9375f) == -1);
    assert(after(200, 0) == -15 && after(100, 0) == -1);
    assert(after(200, -1) == 0);        // unreadable
    keys.own_move(now);
    assert(after(10, .98f) == 0 && after(1, .98f) == 0);  // the app moved it
    assert(after(50, 1) == 1);          // a press right after that counts
    for (int i = 0; i < 3; ++i) {       // stepping back from the top, every press is seen
        keys.own_move(now);
        assert(after(10, ba::VolumeKeys::BelowTop) == 0 && after(100, 1) == 1);
    }
    assert(after(100, .3f, "headset") == 0 && after(300, .4f, "headset") == 0);  // another output finds its volume
    assert(after(1500, .4625f, "headset") == 1);
    keys.settle(now);
    assert(after(10, .9f, "headset") == 0 && after(10, .8f, "headset") == 0);
    std::cout << "PASS: presses count once, at the ends too; outputs that change and the app's own moves do not\n";
}
