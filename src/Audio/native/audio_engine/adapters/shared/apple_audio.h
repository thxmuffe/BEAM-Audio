#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <stdexcept>
#include <string>

namespace ba {
inline void check(OSStatus status, const char *what) {
    if (status != noErr) throw std::runtime_error(std::string(what) + " (OSStatus " + std::to_string(status) + ")");
}

inline AudioStreamBasicDescription float_pcm(double rate, UInt32 channels) {
    AudioStreamBasicDescription f{};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    f.mChannelsPerFrame = channels;
    f.mBitsPerChannel = 32;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = f.mBytesPerPacket = channels * sizeof(float);
    return f;
}

inline AudioComponent output_component(OSType subtype) {
    AudioComponentDescription d{kAudioUnitType_Output, subtype, kAudioUnitManufacturer_Apple, 0, 0};
    return AudioComponentFindNext(nullptr, &d);
}

inline void start_render_unit(AudioUnit unit, double rate, AURenderCallback render, void *context) {
    const auto f = float_pcm(rate, 2);
    check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof(f)), "set output format");
    AURenderCallbackStruct callback{render, context};
    check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof(callback)),
          "set render callback");
    check(AudioUnitInitialize(unit), "initialize output unit");
    check(AudioOutputUnitStart(unit), "start output");
}

inline void dispose_unit(AudioUnit &unit) {
    if (!unit) return;
    AudioOutputUnitStop(unit);
    AudioUnitUninitialize(unit);
    AudioComponentInstanceDispose(unit);
    unit = nullptr;
}
}  // namespace ba
