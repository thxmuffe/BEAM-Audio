#pragma once
#include "audio_properties.h"
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#include "../adapter.h"
#include "../shared/volume_keys.h"

namespace {
// An output's own volume and mute. Many HDMI displays have none.
constexpr AudioObjectPropertySelector Knob[] = {kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute};
float knob(AudioObjectID output, float none) {
    Float32 volume = none;
    UInt32 muted = 0, size = sizeof(volume);
    auto a = address(Knob[0], kAudioObjectPropertyScopeOutput), m = address(Knob[1], kAudioObjectPropertyScopeOutput);
    if (AudioObjectGetPropertyData(output, &a, 0, nullptr, &size, &volume) != noErr) volume = none;
    size = sizeof(muted);
    if (AudioObjectGetPropertyData(output, &m, 0, nullptr, &size, &muted) != noErr) muted = 0;
    return muted ? 0.0f : volume;
}

// Every volume key press on this Mac is one step of the Session's volume
// (ba_session_volume). The keys move the default output's volume as usual.
// macOS tells nothing of a press at the top, so stay a step below it. No permission is
// needed, unlike for reading the keys. One engine on this Mac counts them, so
// two Devices on it count a press once; another takes over when it ends.
struct VolumeWatch {
    ba::VolumeKeys keys;

    VolumeWatch() {
        AudioObjectAddPropertyListener(kAudioObjectSystemObject, &default_output, rerouted, this);
        follow();
    }
    ~VolumeWatch() {
        AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &default_output, rerouted, this);
        std::lock_guard<std::mutex> lock(mutex_);
        AudioObjectRemovePropertyListener(output_, &volume, moved, this);
        if (counting_ >= 0) close(counting_);
    }

   private:
    AudioObjectPropertyAddress default_output = address(kAudioHardwarePropertyDefaultOutputDevice);
    AudioObjectPropertyAddress volume = address(Knob[0], kAudioObjectPropertyScopeOutput);
    std::mutex mutex_;
    AudioObjectID output_ = kAudioObjectUnknown;
    int counting_ = open([NSTemporaryDirectory() stringByAppendingPathComponent:@"beam-audio-volume-keys.lock"].fileSystemRepresentation,
                         O_RDWR | O_CREAT | O_CLOEXEC, 0600);

    void follow() {
        AudioObjectID now = kAudioObjectUnknown;
        UInt32 size = sizeof(now);
        std::lock_guard<std::mutex> lock(mutex_);
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &default_output, 0, nullptr, &size, &now) != noErr || now == output_) return;
        if (output_ != kAudioObjectUnknown) AudioObjectRemovePropertyListener(output_, &volume, moved, this);
        output_ = now;
        AudioObjectAddPropertyListener(now, &volume, moved, this);
        keys.read(std::to_string(now), level(now), int64_t(ba::host_now_ns()));  // where the presses start from
        if (counting()) stay_below_top(now);
    }
    bool counting() const { return flock(counting_, LOCK_EX | LOCK_NB) == 0; }
    void stay_below_top(AudioObjectID output) {
        if (level(output) < 1) return;
        const Float32 below = ba::VolumeKeys::BelowTop;
        keys.own_move(int64_t(ba::host_now_ns()));
        AudioObjectSetPropertyData(output, &volume, 0, nullptr, sizeof(below), &below);
    }
    float level(AudioObjectID output) const {
        Float32 value = -1;
        UInt32 size = sizeof(value);
        return AudioObjectGetPropertyData(output, &volume, 0, nullptr, &size, &value) == noErr ? value : -1;
    }
    static OSStatus rerouted(AudioObjectID, UInt32, const AudioObjectPropertyAddress *, void *self) {
        static_cast<VolumeWatch *>(self)->follow();
        return noErr;
    }
    static OSStatus moved(AudioObjectID output, UInt32, const AudioObjectPropertyAddress *, void *self) {
        auto *watch = static_cast<VolumeWatch *>(self);
        const int presses = watch->keys.read(std::to_string(output), watch->level(output), int64_t(ba::host_now_ns()));
        if (!presses || !watch->counting()) return noErr;
        ba::emit_volume_steps(presses);
        if (presses > 0) watch->stay_below_top(output);
        return noErr;
    }
};
}  // namespace
