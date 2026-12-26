// macOS shell for the audio engine: the chosen or default output device, the system
// audio tap and the default microphone. Owns OS audio only; the engine owns the samples.
// Test signals come from the synth (native/synth), not from here.
// Real-time callbacks hand interleaved stereo float32 and the host time of the
// first frame at the speaker (output) or at capture (input) to the engine.
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>
#include <libproc.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <sys/file.h>
#include <unistd.h>

#include <atomic>
#include <map>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <vector>

#include "../../engine/common.h"
#include "../../engine/engine.h"
#include "../../speaker/volume_keys.h"

namespace {
mach_timebase_info_data_t timebase() {
    static const mach_timebase_info_data_t base = [] {
        mach_timebase_info_data_t b;
        mach_timebase_info(&b);
        return b;
    }();
    return base;
}
uint64_t host_ns(uint64_t ticks) { return __uint128_t(ticks) * timebase().numer / timebase().denom; }

void check(OSStatus status, const char *what) {
    if (status != noErr) throw std::runtime_error(std::string(what) + " (OSStatus " + std::to_string(status) + ")");
}
AudioObjectPropertyAddress address(AudioObjectPropertySelector s, AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    return {s, scope, kAudioObjectPropertyElementMain};
}
template <class T>
T property(AudioObjectID object, AudioObjectPropertySelector s, AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    T value{};
    UInt32 size = sizeof(value);
    auto a = address(s, scope);
    check(AudioObjectGetPropertyData(object, &a, 0, nullptr, &size, &value), "read audio property");
    return value;
}
std::vector<AudioObjectID> object_list(AudioObjectID object, AudioObjectPropertyAddress property) {
    UInt32 size = 0;
    check(AudioObjectGetPropertyDataSize(object, &property, 0, nullptr, &size), "size audio object list");
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    if (size) check(AudioObjectGetPropertyData(object, &property, 0, nullptr, &size, ids.data()), "read audio object list");
    ids.resize(size / sizeof(AudioObjectID));
    return ids;
}

// One running capture: a system tap or the microphone. Several
// run at once, each feeding its own engine slot.
struct Capture {
    int slot = -1;
    AudioObjectID tap = kAudioObjectUnknown, aggregate = kAudioObjectUnknown, device = kAudioObjectUnknown;
    AudioObjectID tapped_output = kAudioObjectUnknown;
    std::atomic<bool> output_changed{false};  // reported once; Erlang then replaces this capture
    AudioDeviceIOProcID io = nullptr;
    uint64_t latency_ns = 0;  // input path before the callback sees a frame
    std::vector<float> interleaved = std::vector<float>(8192 * 2);
};

// Frames between the hardware and the callback in one scope of a device.
UInt32 device_latency(AudioObjectID device, AudioObjectPropertyScope scope) {
    UInt32 stream_latency = 0;
    auto streams = address(kAudioDevicePropertyStreams, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &streams, 0, nullptr, &size) == noErr && size >= sizeof(AudioStreamID)) {
        std::vector<AudioStreamID> ids(size / sizeof(AudioStreamID));
        if (AudioObjectGetPropertyData(device, &streams, 0, nullptr, &size, ids.data()) == noErr)
            stream_latency = property<UInt32>(ids[0], kAudioStreamPropertyLatency);
    }
    return property<UInt32>(device, kAudioDevicePropertyLatency, scope) + property<UInt32>(device, kAudioDevicePropertySafetyOffset, scope) +
           stream_latency;
}

// Channels a device offers in one scope.
uint32_t device_channel_count(AudioObjectID device, bool input) {
    auto a = address(kAudioDevicePropertyStreamConfiguration, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(device, &a, 0, nullptr, &bytes) != noErr || !bytes) return 0;
    std::vector<uint8_t> storage(bytes);
    auto *list = reinterpret_cast<AudioBufferList *>(storage.data());
    if (AudioObjectGetPropertyData(device, &a, 0, nullptr, &bytes, list) != noErr) return 0;
    uint32_t channels = 0;
    for (UInt32 i = 0; i < list->mNumberBuffers; ++i) channels += list->mBuffers[i].mNumberChannels;
    return channels;
}

// Hardware a calibration sweep can reach: not virtual, aggregate or AirPlay
// devices (AirPlay adds about 2 s, beyond what a round can measure).
bool physical_output(AudioObjectID device) {
    UInt32 transport = 0, size = sizeof(transport);
    auto a = address(kAudioDevicePropertyTransportType);
    if (AudioObjectGetPropertyData(device, &a, 0, nullptr, &size, &transport) != noErr) return false;
    switch (transport) {
        case kAudioDeviceTransportTypeBuiltIn: case kAudioDeviceTransportTypeUSB: case kAudioDeviceTransportTypeBluetooth:
        case kAudioDeviceTransportTypeBluetoothLE: case kAudioDeviceTransportTypeHDMI: case kAudioDeviceTransportTypeDisplayPort:
        case kAudioDeviceTransportTypeThunderbolt: case kAudioDeviceTransportTypeFireWire: case kAudioDeviceTransportTypePCI:
            return true;
        default:
            return false;
    }
}
UInt32 transport_type(AudioObjectID device) {
    UInt32 transport = 0, size = sizeof(transport);
    auto a = address(kAudioDevicePropertyTransportType);
    return AudioObjectGetPropertyData(device, &a, 0, nullptr, &size, &transport) == noErr ? transport : 0;
}
bool builtin_output(AudioObjectID device) { return transport_type(device) == kAudioDeviceTransportTypeBuiltIn; }
bool bluetooth_output(AudioObjectID device) {
    const UInt32 t = transport_type(device);
    return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE;
}
std::string device_name(AudioObjectID device) {
    try {
        NSString *name = CFBridgingRelease(property<CFStringRef>(device, kAudioObjectPropertyName));
        return name.UTF8String ? name.UTF8String : "";
    } catch (const std::runtime_error &) {
        return "";
    }
}

std::string device_uid(AudioObjectID device) {
    try {
        NSString *uid = CFBridgingRelease(property<CFStringRef>(device, kAudioDevicePropertyDeviceUID));
        return uid.UTF8String ? uid.UTF8String : "";
    } catch (const std::runtime_error &) {
        return "";
    }
}
bool hdmi_output(AudioObjectID device) {
    const UInt32 t = transport_type(device);
    return t == kAudioDeviceTransportTypeHDMI || t == kAudioDeviceTransportTypeDisplayPort;
}
constexpr AudioObjectPropertySelector Outputs[] = {kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices};
OSStatus outputs_changed(AudioObjectID, UInt32, const AudioObjectPropertyAddress *, void *) {
    ba::emit({{"event", "outputs_changed"}});
    return noErr;
}

// An output device a Session calibration opened besides the default output.
struct Extra {
    AudioComponentInstance unit = nullptr;
    unsigned group = 0;
    uint64_t latency_ns = 0;
};
OSStatus render_extra(void *context, AudioUnitRenderActionFlags *, const AudioTimeStamp *time, UInt32, UInt32 frames,
                      AudioBufferList *data) {
    auto *x = static_cast<Extra *>(context);
    ba_engine_render_output(x->group, static_cast<float *>(data->mBuffers[0].mData), frames, host_ns(time->mHostTime) + x->latency_ns);
    return noErr;
}

// Capture never includes our own playback: exclude every running audio engine
// on this Mac (the app's, the CLI's, the Web Device's), whatever its path. A
// feedback loop through the speakers is the failure this prevents.
NSArray<NSNumber *> *engine_processes() {
    const auto processes = object_list(kAudioObjectSystemObject, address(kAudioHardwarePropertyProcessObjectList));
    NSMutableArray<NSNumber *> *excluded = [NSMutableArray array];
    for (AudioObjectID process : processes) {
        pid_t pid = 0;
        UInt32 n = sizeof(pid);
        auto p = address(kAudioProcessPropertyPID);
        if (AudioObjectGetPropertyData(process, &p, 0, nullptr, &n, &pid) != noErr) continue;
        char name[2 * MAXCOMLEN + 1] = {};
        if (proc_name(pid, name, sizeof(name)) > 0 && !strcmp(name, "ba_audio_engine")) [excluded addObject:@(process)];
    }
    return excluded;
}

bool music_on_output(AudioObjectID output) {
    for (AudioObjectID process : object_list(kAudioObjectSystemObject, address(kAudioHardwarePropertyProcessObjectList))) {
        try {
            if (!property<UInt32>(process, kAudioProcessPropertyIsRunningOutput)) continue;
            NSString *bundle = CFBridgingRelease(property<CFStringRef>(process, kAudioProcessPropertyBundleID));
            if (![bundle isEqualToString:@"com.apple.Music"]) continue;
            const auto outputs = object_list(process, address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput));
            if (std::find(outputs.begin(), outputs.end(), output) != outputs.end()) return true;
        } catch (const std::runtime_error &) {
            // The process can end while the HAL list is being read.
        }
    }
    return false;
}

OSStatus captured(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *in, const AudioTimeStamp *time, AudioBufferList *,
                  const AudioTimeStamp *, void *context) {
    auto *c = static_cast<Capture *>(context);
    if (!in->mNumberBuffers) return noErr;
    const auto &first = in->mBuffers[0];
    const uint64_t host = host_ns(time->mHostTime) - c->latency_ns;
    if (in->mNumberBuffers == 1 && first.mNumberChannels == 2) {
        ba_engine_capture(c->slot, static_cast<const float *>(first.mData), first.mDataByteSize / 8, host);
        return noErr;
    }
    // Non-interleaved or mono: interleave into preallocated stereo frames.
    const UInt32 frames = std::min<UInt32>(first.mDataByteSize / sizeof(float) / std::max<UInt32>(first.mNumberChannels, 1), 8192);
    const float *left = static_cast<const float *>(first.mData);
    const float *right = in->mNumberBuffers > 1 ? static_cast<const float *>(in->mBuffers[1].mData) : left;
    const UInt32 stride = first.mNumberChannels ? first.mNumberChannels : 1;
    for (UInt32 i = 0; i < frames; ++i) {
        c->interleaved[i * 2] = left[i * stride];
        c->interleaved[i * 2 + 1] = in->mNumberBuffers > 1 ? right[i] : left[i * stride];
    }
    ba_engine_capture(c->slot, c->interleaved.data(), frames, host);
    return noErr;
}

// Engines start and stop while capturing (another Device on this Mac may begin
// playing): keep the tap's exclusions current. Rewrite the tap only when the
// set changes; a rewrite can restart its capture clock.
OSStatus processes_changed(AudioObjectID, UInt32, const AudioObjectPropertyAddress *, void *context) {
    auto *c = static_cast<Capture *>(context);
    if (c->tap == kAudioObjectUnknown) return noErr;
    @autoreleasepool {
        CATapDescription *description = CFBridgingRelease(property<CFTypeRef>(c->tap, kAudioTapPropertyDescription));
        NSArray<NSNumber *> *excluded = engine_processes();
        if (![[NSSet setWithArray:description.processes ?: @[]] isEqualToSet:[NSSet setWithArray:excluded]]) {
            description.processes = excluded;
            CFTypeRef raw = (__bridge CFTypeRef)description;
            auto a = address(kAudioTapPropertyDescription);
            AudioObjectSetPropertyData(c->tap, &a, 0, nullptr, sizeof(raw), &raw);
        }
    }
    return noErr;
}

// A tap stays on the output it was made for. When another output becomes the
// default (a Bluetooth speaker disconnects), it would capture silence for ever:
// tell Erlang, which starts a new capture at the new output's rate.
OSStatus default_output_changed(AudioObjectID, UInt32, const AudioObjectPropertyAddress *, void *context) {
    auto *c = static_cast<Capture *>(context);
    AudioObjectID now = kAudioObjectUnknown;
    UInt32 size = sizeof(now);
    auto a = address(kAudioHardwarePropertyDefaultOutputDevice);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size, &now) != noErr) return noErr;
    if (now == kAudioObjectUnknown || now == c->tapped_output || c->output_changed.exchange(true)) return noErr;
    ba::emit({{"event", "capture_output_changed"}});
    return noErr;
}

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
        for (int i = 0; i < std::abs(presses); ++i) ba::emit({{"event", "volume_key"}, {"step", presses > 0 ? 1 : -1}});
        if (presses > 0) watch->stay_below_top(output);
        return noErr;
    }
};

class MacShell final : public ba::Shell {
    AudioComponentInstance output_ = nullptr;
    uint64_t output_latency_ns_ = 0;
    std::map<int, std::unique_ptr<Capture>> captures_;
    std::vector<AudioObjectID> output_ids_;  // outputs() as last listed
    std::vector<std::unique_ptr<Extra>> extras_;
    VolumeWatch volume_watch_;

    static OSStatus render(void *self, AudioUnitRenderActionFlags *, const AudioTimeStamp *time, UInt32, UInt32 frames,
                           AudioBufferList *data) {
        auto *shell = static_cast<MacShell *>(self);
        float *out = static_cast<float *>(data->mBuffers[0].mData);
        // The time stamp is when this buffer leaves the HAL; add the device's
        // own latency to get when its first frame reaches the speaker.
        ba_engine_render(out, frames, host_ns(time->mHostTime) + shell->output_latency_ns_);
        return noErr;
    }

    // The default input device. macOS asks the user once; a refusal is an error.
    static uint32_t start_microphone(Capture &c) {
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
            dispatch_semaphore_t answered = dispatch_semaphore_create(0);
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                     completionHandler:^(BOOL) { dispatch_semaphore_signal(answered); }];
            dispatch_semaphore_wait(answered, DISPATCH_TIME_FOREVER);
        }
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized)
            throw std::runtime_error("microphone access denied; allow it in System Settings > Privacy & Security > Microphone");
        const AudioObjectID device = property<AudioObjectID>(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
        if (device == kAudioObjectUnknown) throw std::runtime_error("no default microphone");
        const auto format = property<AudioStreamBasicDescription>(device, kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput);
        if (format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) || format.mBitsPerChannel != 32)
            throw std::runtime_error("microphone is not float32");
        c.latency_ns = uint64_t(device_latency(device, kAudioObjectPropertyScopeInput) * 1e9 / format.mSampleRate);
        check(AudioDeviceCreateIOProcID(device, captured, &c, &c.io), "create microphone callback");
        c.device = device;
        check(AudioDeviceStart(device, c.io), "start microphone");
        return uint32_t(format.mSampleRate);
    }

    // Every process's output except our engines, through a private tap.
    static uint32_t start_system(Capture &c) {
        const AudioObjectID out = property<AudioObjectID>(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice);
        c.tapped_output = out;
        NSString *uid = CFBridgingRelease(property<CFStringRef>(out, kAudioDevicePropertyDeviceUID));
        CATapDescription *description = [[CATapDescription alloc] initExcludingProcesses:engine_processes() andDeviceUID:uid withStream:0];
        description.name = @"BEAM Audio engine capture";
        description.privateTap = YES;
        description.muteBehavior = CATapMutedWhenTapped;
        check(AudioHardwareCreateProcessTap(description, &c.tap), "create system audio tap (needs System Audio Recording permission)");
        NSDictionary *composition = @{
            @kAudioAggregateDeviceNameKey : @"BEAM Audio engine capture",
            @kAudioAggregateDeviceUIDKey : NSUUID.UUID.UUIDString,
            @kAudioAggregateDeviceIsPrivateKey : @YES,
            @kAudioAggregateDeviceTapListKey : @[ @{@kAudioSubTapUIDKey : description.UUID.UUIDString} ],
            @kAudioAggregateDeviceTapAutoStartKey : @NO
        };
        check(AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)composition, &c.aggregate), "create tap device");
        const auto format = property<AudioStreamBasicDescription>(c.tap, kAudioTapPropertyFormat);
        if (format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) || format.mBitsPerChannel != 32)
            throw std::runtime_error("system tap is not float32");
        check(AudioDeviceCreateIOProcID(c.aggregate, captured, &c, &c.io), "create capture callback");
        c.device = c.aggregate;
        check(AudioDeviceStart(c.aggregate, c.io), "start system audio capture (check System Audio Recording permission)");
        auto processes = address(kAudioHardwarePropertyProcessObjectList);
        check(AudioObjectAddPropertyListener(kAudioObjectSystemObject, &processes, processes_changed, &c), "watch audio processes");
        auto output = address(kAudioHardwarePropertyDefaultOutputDevice);
        check(AudioObjectAddPropertyListener(kAudioObjectSystemObject, &output, default_output_changed, &c), "watch default output");
        default_output_changed(kAudioObjectSystemObject, 1, &output, &c);  // it may have changed while the tap was made
        return uint32_t(format.mSampleRate);
    }

    static void release(Capture &c) {
        if (c.tap != kAudioObjectUnknown) {
            auto processes = address(kAudioHardwarePropertyProcessObjectList);
            AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &processes, processes_changed, &c);
            auto output = address(kAudioHardwarePropertyDefaultOutputDevice);
            AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &output, default_output_changed, &c);
        }
        if (c.io) AudioDeviceStop(c.device, c.io), AudioDeviceDestroyIOProcID(c.device, c.io), c.io = nullptr;
        if (c.aggregate != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(c.aggregate), c.aggregate = kAudioObjectUnknown;
        if (c.tap != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(c.tap), c.tap = kAudioObjectUnknown;
    }

    std::string chosen_;  // a device UID, or empty: the default output
    AudioObjectID opened_ = kAudioObjectUnknown;

    AudioObjectID target() const {
        if (!chosen_.empty())
            for (AudioObjectID d : object_list(kAudioObjectSystemObject, address(kAudioHardwarePropertyDevices)))
                if (physical_output(d) && device_channel_count(d, false) && device_uid(d) == chosen_) return d;
        return property<AudioObjectID>(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice);
    }
    static Output describe(AudioObjectID d) {
        return {device_name(d), device_channel_count(d, false), builtin_output(d), bluetooth_output(d), knob(d, -1), device_uid(d), hdmi_output(d)};
    }

   public:
    MacShell() {
        for (auto selector : Outputs) {
            auto a = address(selector);
            AudioObjectAddPropertyListener(kAudioObjectSystemObject, &a, outputs_changed, nullptr);
        }
    }
    ~MacShell() override {
        for (auto selector : Outputs) {
            auto a = address(selector);
            AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &a, outputs_changed, nullptr);
        }
    }
    void choose_output(const std::string &id) override { chosen_ = id; }
    std::string default_output() override {
        return device_uid(property<AudioObjectID>(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice));
    }
    bool output_moved() override { return target() != opened_; }

    bool calibration_hardware() override {
        const auto mic = property<AudioObjectID>(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
        return mic != kAudioObjectUnknown && target() != kAudioObjectUnknown && device_channels(true) && device_channels(false);
    }
    uint32_t device_channels(bool input) const override {
        const auto device = input ? property<AudioObjectID>(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice) : target();
        return device_channel_count(device, input);
    }

    // The output start_output opens first, then every other physical output device.
    std::vector<Output> outputs() override {
        std::vector<Output> list;
        output_ids_.clear();
        const auto main = target();
        if (main == kAudioObjectUnknown) return list;
        list.push_back(describe(main));
        output_ids_.push_back(main);
        for (AudioObjectID d : object_list(kAudioObjectSystemObject, address(kAudioHardwarePropertyDevices))) {
            if (d == main || !physical_output(d)) continue;
            if (!device_channel_count(d, false)) continue;
            list.push_back(describe(d));
            output_ids_.push_back(d);
        }
        return list;
    }

    float set_output_volume(float volume) override {
        const auto output = target();
        auto a = address(Knob[0], kAudioObjectPropertyScopeOutput), m = address(Knob[1], kAudioObjectPropertyScopeOutput);
        Float32 value = volume;
        UInt32 unmuted = 0;
        volume_watch_.keys.own_move(int64_t(ba::host_now_ns()));
        AudioObjectSetPropertyData(output, &a, 0, nullptr, sizeof(value), &value);
        if (volume > 0) AudioObjectSetPropertyData(output, &m, 0, nullptr, sizeof(unmuted), &unmuted);
        return knob(output, -1);
    }

    float microphone_gain(int slot) override {
        auto it = captures_.find(slot);
        if (it == captures_.end()) return -1;
        auto a = address(Knob[0], kAudioObjectPropertyScopeInput);
        Float32 gain;
        UInt32 size = sizeof(gain);
        return AudioObjectGetPropertyData(it->second->device, &a, 0, nullptr, &size, &gain) == noErr ? gain : -1;
    }

    OutputKnob output_knob() override {
        const auto output = opened_ == kAudioObjectUnknown ? target() : opened_;
        OutputKnob now;
        auto a = address(Knob[0], kAudioObjectPropertyScopeOutput), m = address(Knob[1], kAudioObjectPropertyScopeOutput);
        UInt32 muted = 0, size = sizeof(now.volume);
        if (AudioObjectGetPropertyData(output, &a, 0, nullptr, &size, &now.volume) != noErr) return {};
        size = sizeof(muted);
        now.muted = AudioObjectGetPropertyData(output, &m, 0, nullptr, &size, &muted) == noErr && muted;
        // Some devices have a main control, others only one per channel.
        for (AudioObjectPropertyElement element : {0u, 1u}) {
            auto d = address(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput);
            d.mElement = element;
            Float32 db = 0;
            size = sizeof(db);
            if (AudioObjectGetPropertyData(output, &d, 0, nullptr, &size, &db) != noErr) continue;
            now.gain_db = db;
            break;
        }
        return now;
    }

    ba::json output_details() override {
        if (opened_ == kAudioObjectUnknown) return nullptr;
        return {{"name", device_name(opened_)},
                {"kind", transport_type(opened_) == kAudioDeviceTransportTypeVirtual ? "virtual" : bluetooth_output(opened_) ? "bluetooth" : hdmi_output(opened_) ? "hdmi" : builtin_output(opened_) ? "speakers" : "other"}};
    }

    // From the built-in speakers' name: a MacBook's sit either side of the
    // keyboard, an iMac's below the screen with the microphone above it.
    uint32_t onboard_reach_mm() override {
        for (AudioObjectID d : object_list(kAudioObjectSystemObject, address(kAudioHardwarePropertyDevices))) {
            if (!builtin_output(d) || !device_channel_count(d, false)) continue;
            const std::string name = device_name(d);
            if (name.find("MacBook") != std::string::npos) return 200;
            if (name.find("iMac") != std::string::npos) return 350;
            return 300;
        }
        return 200;
    }

    uint32_t start_extra_output(size_t index, unsigned group) override {
        if (index == 0 || index >= output_ids_.size()) return 0;
        const AudioObjectID device = output_ids_[index];
        auto x = std::make_unique<Extra>();
        x->group = group;
        try {
            const double rate = property<Float64>(device, kAudioDevicePropertyNominalSampleRate);
            if (rate != 44100 && rate != 48000) return 0;
            x->latency_ns = uint64_t(device_latency(device, kAudioObjectPropertyScopeOutput) * 1e9 / rate);
            AudioComponentDescription d{kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0};
            AudioComponent component = AudioComponentFindNext(nullptr, &d);
            if (!component) return 0;
            check(AudioComponentInstanceNew(component, &x->unit), "create extra output unit");
            AudioObjectID id = device;
            check(AudioUnitSetProperty(x->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, sizeof(id)),
                  "select extra output device");
            AudioStreamBasicDescription f{};
            f.mSampleRate = rate, f.mFormatID = kAudioFormatLinearPCM;
            f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
            f.mChannelsPerFrame = 2, f.mBitsPerChannel = 32, f.mFramesPerPacket = 1, f.mBytesPerFrame = 8, f.mBytesPerPacket = 8;
            check(AudioUnitSetProperty(x->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof(f)),
                  "set extra output format");
            AURenderCallbackStruct callback{render_extra, x.get()};
            check(AudioUnitSetProperty(x->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                                       sizeof(callback)), "set extra render callback");
            check(AudioUnitInitialize(x->unit), "initialize extra output");
            check(AudioOutputUnitStart(x->unit), "start extra output");
            extras_.push_back(std::move(x));
            return uint32_t(rate);
        } catch (const std::runtime_error &) {
            // A device that will not open (busy, unplugged) is left out of the round.
            if (x->unit) AudioUnitUninitialize(x->unit), AudioComponentInstanceDispose(x->unit);
            return 0;
        }
    }

    // AudioOutputUnitStop returns once the device's I/O has stopped.
    void stop_extra_outputs() override {
        for (auto &x : extras_) {
            AudioOutputUnitStop(x->unit);
            AudioUnitUninitialize(x->unit);
            AudioComponentInstanceDispose(x->unit);
        }
        extras_.clear();
    }

    uint32_t start_output() override {
        try { return open_output(); } catch (...) { stop_output(); throw; }  // tried again
    }
    uint32_t open_output() {
        const AudioObjectID device = target();
        if (device == kAudioObjectUnknown) throw std::runtime_error("no default output device");
        const double rate = property<Float64>(device, kAudioDevicePropertyNominalSampleRate);
        output_latency_ns_ = uint64_t(device_latency(device, kAudioObjectPropertyScopeOutput) * 1e9 / rate);
        AudioComponentDescription d{kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent component = AudioComponentFindNext(nullptr, &d);
        if (!component) throw std::runtime_error("output unit unavailable");
        check(AudioComponentInstanceNew(component, &output_), "create output unit");
        check(AudioUnitSetProperty(output_, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof(device)),
              "select output device");
        // Device rate, so the unit adds no hidden resampler of its own.
        AudioStreamBasicDescription f{};
        f.mSampleRate = rate, f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
        f.mChannelsPerFrame = 2, f.mBitsPerChannel = 32, f.mFramesPerPacket = 1, f.mBytesPerFrame = 8, f.mBytesPerPacket = 8;
        check(AudioUnitSetProperty(output_, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof(f)), "set output format");
        AURenderCallbackStruct callback{render, this};
        check(AudioUnitSetProperty(output_, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof(callback)),
              "set render callback");
        check(AudioUnitInitialize(output_), "initialize output unit");
        check(AudioOutputUnitStart(output_), "start output");
        opened_ = device;
        return uint32_t(rate);
    }

    void stop_output() override {
        if (!output_) return;
        AudioOutputUnitStop(output_);
        AudioUnitUninitialize(output_);
        AudioComponentInstanceDispose(output_);
        output_ = nullptr;
    }

    uint32_t start_capture(int slot, ba::CaptureSource source) override {
        auto c = std::make_unique<Capture>();
        c->slot = slot;
        uint32_t rate = 0;
        try {
            if (source == ba::CaptureSource::system) rate = start_system(*c);
            else if (source == ba::CaptureSource::mic) rate = start_microphone(*c);
            else throw std::runtime_error("unsupported capture source local");
        } catch (...) {
            release(*c);
            throw;
        }
        captures_[slot] = std::move(c);
        return rate;
    }

    void stop_capture(int slot) override {
        auto it = captures_.find(slot);
        if (it == captures_.end()) return;
        release(*it->second);
        captures_.erase(it);
    }

    ba::json playback_step(const std::string &direction) override {
        @autoreleasepool {
            // Play/pause also works while paused; track steps need a playing track.
            const bool toggle = direction == "playpause";
            bool music_captured = false;
            for (const auto &[slot, capture] : captures_) {
                if (capture->tap != kAudioObjectUnknown && music_on_output(capture->tapped_output)) {
                    music_captured = true;
                    break;
                }
            }
            // Paused Music is not on any output, so resuming needs only a running broadcast.
            if (!music_captured && !(toggle && !captures_.empty())) return {{"status", "no_playable_track"}};

            // Only fixed AppleScript commands are used. Network text never
            // becomes AppleScript or an application identifier.
            NSString *command = toggle ? @"playpause" : direction == "next" ? @"next track" : @"previous track";
            NSString *source = [NSString stringWithFormat:
                @"if application \"/System/Applications/Music.app\" is not running then return {false, \"\"}\n"
                 "with timeout of 3 seconds\n"
                 "tell application \"/System/Applications/Music.app\"\n"
                 "%@"
                 "if class of current track is URL track then return {false, \"\"}\n"
                 "if duration of current track is less than or equal to 0 then return {false, \"\"}\n"
                 "%@\n"
                 "try\n"
                 "if player state is playing then return {true, name of current track}\n"
                 "end try\n"
                 "return {true, \"\"}\n"
                 "end tell\n"
                 "end timeout", toggle ? @"" : @"if player state is not playing then return {false, \"\"}\n", command];
            NSDictionary *error = nil;
            NSAppleEventDescriptor *result = [[[NSAppleScript alloc] initWithSource:source] executeAndReturnError:&error];
            if (!result) {
                const auto code = [error[NSAppleScriptErrorNumber] integerValue];
                return {{"status", code == -1743 || code == -1744 ? "automation_denied" : "unavailable"}};
            }
            if (![[result descriptorAtIndex:1] booleanValue]) return {{"status", "no_playable_track"}};
            ba::json response = {{"status", "done"}};
            NSData *track = [[[result descriptorAtIndex:2] stringValue] dataUsingEncoding:NSUTF8StringEncoding];
            if (track.length && track.length <= 512) {
                response["track"] = std::string(static_cast<const char *>(track.bytes), track.length);
            }
            return response;
        }
    }
};
}  // namespace

uint64_t ba::host_now_ns() { return host_ns(mach_absolute_time()); }

int main(int argc, const char **argv) {
    @autoreleasepool {
        MacShell shell;
        return ba::run(shell, argc, argv);
    }
}
