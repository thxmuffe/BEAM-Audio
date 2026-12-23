#include "../../native/audio_engine/core/device_io.h"
#include <cassert>
#include <iostream>
#include <limits>

int main() {
    using ba::DeviceIO;
    DeviceIO::set_volume(0, .25f);
    DeviceIO::set_volume(1, .5f);
    for (float value : {-1.f, 2.f, std::numeric_limits<float>::quiet_NaN(),
                        std::numeric_limits<float>::infinity()}) {
        DeviceIO::set_volume(0, value);
        assert(DeviceIO::volume(0) == .25f);
    }
    DeviceIO::set_volume(0, 0);
    DeviceIO::set_volume(0, -1);
    assert(DeviceIO::volume(0) == 0);  // an unavailable read must not unmute
    DeviceIO::set_volume(-1, 1);
    DeviceIO::set_volume(ba::MaxCaptures, 1);
    assert(DeviceIO::volume(0) == 0 && DeviceIO::volume(1) == .5f);
    DeviceIO::set_volume(0, 1);
    assert(DeviceIO::volume(0) == 1);  // a valid full-scale observation still works
    std::cout << "PASS: failed volume reads preserve attenuation/mute; valid changes and slots remain independent\n";
}
