#pragma once
#import <CoreAudio/CoreAudio.h>
#include <vector>
#include "../shared/apple_audio.h"

namespace {
AudioObjectPropertyAddress address(AudioObjectPropertySelector s, AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    return {s, scope, kAudioObjectPropertyElementMain};
}
template <class T>
T property(AudioObjectID object, AudioObjectPropertySelector s, AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    T value{};
    UInt32 size = sizeof(value);
    auto a = address(s, scope);
    ba::check(AudioObjectGetPropertyData(object, &a, 0, nullptr, &size, &value), "read audio property");
    return value;
}
std::vector<AudioObjectID> object_list(AudioObjectID object, AudioObjectPropertyAddress property) {
    UInt32 size = 0;
    ba::check(AudioObjectGetPropertyDataSize(object, &property, 0, nullptr, &size), "size audio object list");
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    if (size) ba::check(AudioObjectGetPropertyData(object, &property, 0, nullptr, &size, ids.data()), "read audio object list");
    ids.resize(size / sizeof(AudioObjectID));
    return ids;
}
}  // namespace
