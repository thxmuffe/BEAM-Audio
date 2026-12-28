// iPhone adapter for the audio engine: RemoteIO output and microphone input
// through the app's shared audio session (IOSAudioSession.swift). Other apps'
// audio ("system") comes only from a system broadcast. The default extension
// writes it to a shared ring and a silent output unit reads
// it in the app. The opt-in extension host instead feeds this complete engine
// directly from ReplayKit, without the ring's samples or an app audio pump.
// Owns OS audio only; the engine owns the samples.
#ifndef BA_BROADCAST_ENGINE_HOST
#define BA_BROADCAST_ENGINE_HOST 0
#endif
#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#if !BA_BROADCAST_ENGINE_HOST
#import <AVKit/AVKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#endif
#include <sys/sysctl.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include <stdexcept>
#include <string>
#include <vector>

#include "../../engine/engine.h"
#include "../shared/host_clock.h"
#include "../shared/apple_audio.h"
#include "volume_watch.h"
#include "ba_audio_engine_ios.h"
#include "ba_system_audio_ring.h"

// The app's audio session owner shares one OS session between bindings.
// mixing: other apps keep playing (needed while their audio is broadcast).
extern "C" void *ba_engine_audio_acquire(bool microphone, bool mixing);
extern "C" void ba_engine_audio_release(void *);
extern "C" long ba_engine_audio_resume(void);
extern "C" void ba_engine_audio_failure(char *buffer, long size);
// Why the last ba_engine_audio_acquire failed, in words for the person.
static std::string audio_failure() {
    char text[256] = {0};
    ba_engine_audio_failure(text, sizeof(text));
    return text;
}

namespace {
// The ring the broadcast extension writes, mapped once from the app group.
ba_system_audio_ring *system_ring() {
    static ba_system_audio_ring *ring = [] () -> ba_system_audio_ring * {
        NSString *group = NSBundle.mainBundle.infoDictionary[@BA_SYSTEM_AUDIO_GROUP_KEY];
        NSURL *container = group ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group] : nil;
        ba_system_audio_ring *mapped = container ?
            ba_system_audio_ring_map([container URLByAppendingPathComponent:@BA_SYSTEM_AUDIO_FILE].fileSystemRepresentation, 1) : nullptr;
#if !BA_BROADCAST_ENGINE_HOST
        // The extension counts what ReplayKit delivers; this engine reports it.
        if (mapped) ba_measure_attach(mapped->feed, 0);
#endif
        return mapped;
    }();
    return ring;
}
using ba::check;

#if BA_BROADCAST_ENGINE_HOST
std::mutex system_capture_mutex;
int system_capture_slot = -1;
#endif

class IOSAdapter final : public ba::Adapter {
    AudioComponentInstance output_ = nullptr;
    void *session_ = nullptr;
    bool speaker_override_ = false;  // a calibration switched to the built-in speaker
    uint32_t output_unit_rate_ = 0;  // the output unit's own rate, from start_output
    // Latencies follow the current route (speaker, Bluetooth, AirPlay, wired),
    // so a route change keeps playback on Session time; read on audio threads.
    std::atomic<uint64_t> output_latency_ns_{0}, input_latency_ns_{0};
    id route_observer_ = nil, interruption_observer_ = nil, reset_observer_ = nil;
    std::atomic<bool> lost_{false};  // the OS audio service restarted: our units are dead
    // Coming back after an interruption; on route_queue_ only.
    bool interrupted_ = false, waiting_ = false;
    uint64_t wait_until_ns_ = 0;
#if !BA_BROADCAST_ENGINE_HOST
    id active_observer_ = nil;
    BAVolumeObserver *volume_observer_ = nil;
    ba::VolumeKeys keys_;
    UIBackgroundTaskIdentifier awake_ = UIBackgroundTaskInvalid;
#endif
    // Units are created and released on the engine's control thread and
    // restarted on route_queue_ after an interruption.
    std::mutex units_;
    NSOperationQueue *route_queue_ = nil;
    // Microphone: its own RemoteIO unit, input only.
    AudioComponentInstance input_ = nullptr;
    void *input_session_ = nullptr;
    std::atomic<int> input_slot_{-1};
    // RemoteIO has one microphone. Keep its original owner while calibration
    // uses the same callback, even if the publication ends during the round.
    std::atomic<bool> measuring_{false};
    std::vector<float> mono_ = std::vector<float>(4096), stereo_ = std::vector<float>(8192);
    // System audio: a silent output unit whose callback pulls the ring.
    AudioComponentInstance pump_ = nullptr;
    void *pump_session_ = nullptr;
    int system_slot_ = -1;
    uint64_t read_ = 0;
    std::vector<float> system_ = std::vector<float>(8192);

    static OSStatus pump(void *self, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *, UInt32, UInt32,
                         AudioBufferList *data) {
        auto *adapter = static_cast<IOSAdapter *>(self);
        for (UInt32 b = 0; b < data->mNumberBuffers; ++b) memset(data->mBuffers[b].mData, 0, data->mBuffers[b].mDataByteSize);
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        adapter->pull();
        return noErr;
    }
    // Hands everything new in the ring to the engine, stamped with its capture
    // time. After a gap (or a broadcast restart) it resumes from the newest audio.
    void pull() {
        ba_system_audio_ring *ring = system_ring();
        if (!ring) return;
        const uint64_t written = BA_RING_LOAD(&ring->written);
        const uint64_t end_ns = BA_RING_LOAD(&ring->end_host_ns);
        const uint64_t limit = BA_SYSTEM_AUDIO_FRAMES / 2;
        if (read_ > written || written - read_ > limit) read_ = written > 2048 ? written - 2048 : 0;
        const size_t chunk = system_.size() / 2;
        while (read_ < written) {
            const uint32_t n = uint32_t(std::min<uint64_t>({written - read_, chunk, BA_SYSTEM_AUDIO_FRAMES - read_ % BA_SYSTEM_AUDIO_FRAMES}));
            memcpy(system_.data(), &ring->samples[(read_ % BA_SYSTEM_AUDIO_FRAMES) * 2], n * 2 * sizeof(float));
            const uint64_t host = end_ns - (written - read_) * 1000000000ull / BA_SYSTEM_AUDIO_RATE;
            ba_engine_capture(system_slot_, system_.data(), n, host);
            read_ += n;
        }
    }
    uint32_t start_system(int slot) {
        ba_system_audio_ring *ring = system_ring();
        if (!ring) throw std::runtime_error("system audio needs the AVOIN broadcast extension and its app group");
        if (!BA_RING_LOAD(&ring->running)) throw std::runtime_error("the screen broadcast is not running; tap ON AIR and choose Start Broadcast");
#if BA_BROADCAST_ENGINE_HOST
        std::lock_guard<std::mutex> lock(system_capture_mutex);
        if (system_capture_slot >= 0) throw std::runtime_error("system audio is already captured");
        system_slot_ = system_capture_slot = slot;
        return BA_SYSTEM_AUDIO_RATE;
#else
        if ([NSBundle.mainBundle.infoDictionary[@BA_BROADCAST_ENGINE_KEY] boolValue])
            throw std::runtime_error("system capture needs the broadcast engine endpoint; restart the broadcast and retry ON AIR");
        if (pump_) throw std::runtime_error("system audio is already captured");
        system_slot_ = slot;
        read_ = BA_RING_LOAD(&ring->written);
        pump_session_ = ba_engine_audio_acquire(false, true);
        if (!pump_session_) throw std::runtime_error("audio session could not be activated");
        std::lock_guard<std::mutex> lock(units_);
        AudioComponent component = ba::output_component(kAudioUnitSubType_RemoteIO);
        if (!component) throw std::runtime_error("RemoteIO unavailable");
        check(AudioComponentInstanceNew(component, &pump_), "create system audio unit");
        ba::start_render_unit(pump_, AVAudioSession.sharedInstance.sampleRate, pump, this);
        return BA_SYSTEM_AUDIO_RATE;
#endif
    }
    void stop_system() {
#if BA_BROADCAST_ENGINE_HOST
        std::lock_guard<std::mutex> capture_lock(system_capture_mutex);
        system_capture_slot = -1;
#endif
        std::lock_guard<std::mutex> lock(units_);
        ba::dispose_unit(pump_);
        if (pump_session_) ba_engine_audio_release(pump_session_), pump_session_ = nullptr;
        system_slot_ = -1;
        // Off air here ends the system broadcast as well.
        if (ba_system_audio_ring *ring = system_ring()) BA_RING_STORE(&ring->stop, 1u);
    }

    static OSStatus input_ready(void *self, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32, UInt32 frames,
                                AudioBufferList *) {
        auto *adapter = static_cast<IOSAdapter *>(self);
        if (frames > adapter->mono_.size()) return noErr;
        AudioBufferList list;
        list.mNumberBuffers = 1;
        list.mBuffers[0] = {1, UInt32(frames * sizeof(float)), adapter->mono_.data()};
        if (AudioUnitRender(adapter->input_, flags, time, 1, frames, &list) != noErr) return noErr;
        for (UInt32 i = 0; i < frames; ++i) adapter->stereo_[i * 2] = adapter->stereo_[i * 2 + 1] = adapter->mono_[i];
        // The time stamp is when the buffer reached the unit; the session's
        // input latency puts it back at the microphone.
        const auto host = ba::host_ns(time->mHostTime) - adapter->input_latency_ns_;
        if (adapter->measuring_.load()) ba_engine_capture(ba::MeasurementSlot, adapter->stereo_.data(), frames, host);
        if (adapter->input_slot_ >= 0) ba_engine_capture(adapter->input_slot_, adapter->stereo_.data(), frames, host);
        return noErr;
    }

    static OSStatus render(void *self, AudioUnitRenderActionFlags *, const AudioTimeStamp *time, UInt32, UInt32 frames,
                           AudioBufferList *data) {
        auto *adapter = static_cast<IOSAdapter *>(self);
        // The time stamp is when this buffer is handed to the hardware; the
        // session's output latency brings it to the speaker.
        ba_engine_render(static_cast<float *>(data->mBuffers[0].mData), frames,
                         ba::host_ns(time->mHostTime) + adapter->output_latency_ns_);
        return noErr;
    }

#if !BA_BROADCAST_ENGINE_HOST
    // Every volume button press is one step of the Session's volume
    // (ba_session_volume); the iPhone's own volume moves as usual. iOS tells
    // where it went, while our audio runs, but nothing about a press at its
    // top: so stay a step below it. Only an app in front may do that.
    void volume_moved() {
        AVAudioSession *s = AVAudioSession.sharedInstance;
        const char *port = s.currentRoute.outputs.firstObject.UID.UTF8String;
        const float now = s.outputVolume;
        bool running;
        { std::lock_guard<std::mutex> lock(units_); running = output_ || input_; }
        if (!running) keys_.settle(int64_t(ba::host_now_ns()));
        const int presses = keys_.read(port ? port : "", now, int64_t(ba::host_now_ns()));
        ba::emit_volume_steps(presses);
        stay_below_top();
    }
    void stay_below_top() {
        std::lock_guard<std::mutex> lock(units_);
        if ((output_ || input_) && AVAudioSession.sharedInstance.outputVolume >= 1) move_slider(ba::VolumeKeys::BelowTop);
    }
#endif
    void follow_route() {
        if (route_observer_) return;
        // Its own queue: never read the session on the thread that posts the
        // notification, which may be inside an activation on the control thread.
        route_queue_ = [NSOperationQueue new];
        route_queue_.maxConcurrentOperationCount = 1;
        route_observer_ = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionRouteChangeNotification
                                                                          object:nil
                                                                           queue:route_queue_
                                                                      usingBlock:^(NSNotification *) {
                                                                          ba::audio_route_changed();
                                                                          AVAudioSession *s = AVAudioSession.sharedInstance;
                                                                          output_latency_ns_ = uint64_t(s.outputLatency * 1e9);
                                                                          input_latency_ns_ = uint64_t(s.inputLatency * 1e9);
                                                                          ba::outputs_changed();
                                                                      }];
        // A phone call, Siri or another app's audio stops our units without
        // telling the engine. Start them again when the interruption ends, when
        // the app comes back, and as soon as nothing else plays: many apps
        // never announce their end.
        interruption_observer_ = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionInterruptionNotification
                                                                                 object:nil
                                                                                  queue:route_queue_
                                                                             usingBlock:^(NSNotification *n) {
                                                                                 const bool ended = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeEnded;
                                                                                 ba::audio_interruption(ended);
                                                                                 interrupted_ = true;
                                                                                 if (!ended || !resume_units()) wait_to_resume();
                                                                             }];
#if !BA_BROADCAST_ENGINE_HOST
        volume_observer_ = [BAVolumeObserver new];
        volume_observer_.moved = ^{ [route_queue_ addOperationWithBlock:^{ volume_moved(); }]; };
        [AVAudioSession.sharedInstance addObserver:volume_observer_ forKeyPath:@"outputVolume" options:0 context:nullptr];
        active_observer_ = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                                           object:nil
                                                                            queue:route_queue_
                                                                       usingBlock:^(NSNotification *) {
                                                                           if (!resume_units()) wait_to_resume();
                                                                           stay_below_top();
                                                                       }];
#endif
        reset_observer_ = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                                                                          object:nil
                                                                           queue:route_queue_
                                                                      usingBlock:^(NSNotification *) {
                                                                          lost_ = true;
                                                                          ba::outputs_changed();
                                                                      }];
    }
    // Tries every second. iOS suspends a silent app in the background; the task
    // asks for the half minute it allows. A longer interruption ends with a
    // notification or with the app in front.
    void wait_to_resume() {
        if (waiting_) return;
        waiting_ = true;
        wait_until_ns_ = ba::host_now_ns() + 25000000000ull;
#if !BA_BROADCAST_ENGINE_HOST
        if (awake_ == UIBackgroundTaskInvalid)
            awake_ = [UIApplication.sharedApplication beginBackgroundTaskWithExpirationHandler:^{
                [route_queue_ addOperationWithBlock:^{ stop_waiting(); }];
            }];
#endif
        try_later();
    }
    void try_later() {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [route_queue_ addOperationWithBlock:^{
                if (!waiting_) return;
                const bool free = !AVAudioSession.sharedInstance.isOtherAudioPlaying;
                if (!interrupted_ || (free && resume_units()) || ba::host_now_ns() > wait_until_ns_) stop_waiting();
                else try_later();
            }];
        });
    }
    void stop_waiting() {
        waiting_ = false;
#if !BA_BROADCAST_ENGINE_HOST
        if (awake_ != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:awake_], awake_ = UIBackgroundTaskInvalid;
#endif
    }
    // Whether everything that should run does.
    bool resume_units() {
        std::lock_guard<std::mutex> lock(units_);
        if (!output_ && !input_ && !pump_) return interrupted_ = false, true;
        if (const long refused = ba_engine_audio_resume()) {
            ba::audio_activation_failed(refused);
            interrupted_ = true;
            return false;
        }
        bool running = true;
        for (AudioComponentInstance unit : {output_, input_, pump_})
            if (unit) {
                // A unit the OS stopped can still count as started.
                if (interrupted_) AudioOutputUnitStop(unit);
                const OSStatus status = AudioOutputUnitStart(unit);
                running &= status == noErr;
                if (status != noErr) ba::audio_resume_failed(status);
            }
        interrupted_ = !running;
        return running;
    }

   public:
    const char *host() const override {
#if BA_BROADCAST_ENGINE_HOST
        return "ios-broadcast";
#else
        return "ios-app";
#endif
    }
    bool calibration_hardware() override {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        return session.inputAvailable && session.currentRoute.outputs.count > 0;
    }
    uint32_t device_channels(bool input) const override {
        return input ? 1 : uint32_t(AVAudioSession.sharedInstance.outputNumberOfChannels);
    }
    // The route's microphone while it records, else the one iOS would use.
    std::vector<Input> microphones() override {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        AVAudioSessionPortDescription *port = session.currentRoute.inputs.firstObject;
        const bool recording = port != nil;
        if (!port) port = session.availableInputs.firstObject;
        const char *name = port.portName.UTF8String, *id = port.UID.UTF8String;
        return {{name ? name : "Microphone", 1, id ? id : "", -1, recording ? session.inputLatency * 1e3 : -1}};
    }
    // One output at a time: the current route. Its own speaker is onboard;
    // a Bluetooth or wired speaker is not next to the microphone. While the
    // microphone records (play-and-record), the built-in speaker is the
    // second output: the round switches to it during a silent slot.
    std::vector<Output> outputs() override {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        AVAudioSessionPortDescription *port = session.currentRoute.outputs.firstObject;
        if (!port) return {};
        const bool onboard = [port.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker] ||
                             [port.portType isEqualToString:AVAudioSessionPortBuiltInReceiver];
        const bool bluetooth = [port.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
                               [port.portType isEqualToString:AVAudioSessionPortBluetoothLE] ||
                               [port.portType isEqualToString:AVAudioSessionPortBluetoothHFP];
        const char *name = port.portName.UTF8String;
        // The built-in speaker has one ID, as the route and as the second output.
        const char *id = [port.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker] ? "speaker" : port.UID.UTF8String;
        const bool hdmi = [port.portType isEqualToString:AVAudioSessionPortHDMI];
        std::vector<Output> list{{name ? name : "", device_channels(false), onboard, bluetooth, session.outputVolume, id ? id : "", hdmi, session.outputLatency * 1e3}};
        if (!onboard && [session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord])
            list.push_back({"iPhone speaker", 2, true, false, -1, "speaker"});
        return list;
    }
    // iOS chooses the speaker itself and only its own list can change it: show that.
    void choose_output([[maybe_unused]] const std::string &id) override {
#if !BA_BROADCAST_ENGINE_HOST
        if (id.empty()) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIWindow *window = nil;
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
                if ([scene isKindOfClass:UIWindowScene.class] && !window) window = ((UIWindowScene *)scene).windows.firstObject;
            if (!window) return;
            AVRoutePickerView *view = [[AVRoutePickerView alloc] initWithFrame:CGRectMake(-1000, -1000, 40, 40)];
            [window addSubview:view];
            for (UIView *part in view.subviews)
                if ([part isKindOfClass:UIButton.class]) [(UIButton *)part sendActionsForControlEvents:UIControlEventTouchUpInside];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [view removeFromSuperview]; });
        });
#endif
    }
    bool output_moved() override { return lost_; }
#if !BA_BROADCAST_ENGINE_HOST
    // iOS has no call for this: move Apple's own volume slider, off screen. It
    // works only while the app is in front, and shows its effect a moment later.
    void move_slider(float volume) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
            UIWindow *window = nil;
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
                if ([scene isKindOfClass:UIWindowScene.class] && !window) window = ((UIWindowScene *)scene).windows.firstObject;
            if (!window) return;
            MPVolumeView *view = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 100, 40)];
            [window addSubview:view];
            // The slider takes the current volume first; then it can be moved.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                for (UIView *part in view.subviews)
                    if ([part isKindOfClass:UISlider.class]) {
                        keys_.own_move(int64_t(ba::host_now_ns()));
                        ((UISlider *)part).value = volume;
                        [(UISlider *)part sendActionsForControlEvents:UIControlEventTouchUpInside];
                    }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [view removeFromSuperview]; });
            });
        });
    }
#endif
    float set_output_volume([[maybe_unused]] float volume) override {
        const float now = AVAudioSession.sharedInstance.outputVolume;
#if !BA_BROADCAST_ENGINE_HOST
        if (std::abs(now - volume) > 0.04f) move_slider(volume);
#endif
        return now;
    }
    // iOS tells the knob's position, not its decibels.
    float microphone_gain(int) override {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        return session.isInputGainSettable ? session.inputGain : -1;
    }

    OutputKnob output_knob() override { return {AVAudioSession.sharedInstance.outputVolume}; }
    ba::json output_details() override {
        const auto list = outputs();
        if (list.empty()) return nullptr;
        const Output &now = list.front();
        return {{"name", now.name}, {"kind", now.bluetooth ? "bluetooth" : now.hdmi ? "hdmi" : now.onboard ? "speakers" : "other"}};
    }
    bool switches_outputs() const override { return true; }
    // From the model ("iPhone13,1", "iPad13,4"): no UIKit in the broadcast extension.
    std::string device_type() override {
        char model[64] = {};
        size_t size = sizeof(model) - 1;
        if (sysctlbyname("hw.machine", model, &size, nullptr, 0) == 0 && std::strncmp(model, "iPad", 4) == 0) return "tablet";
        return "phone";
    }
    // The built-in speaker plays through the same output unit after the
    // switch, so at the rate that unit was opened with: the session's current
    // rate can differ (a Bluetooth route at 44.1 kHz, the speaker at 48 kHz),
    // and the sweeps would play slow or fast, stretched past detection.
    uint32_t start_extra_output(size_t index, unsigned) override {
        return index == 1 && output_ ? output_unit_rate_ : 0;
    }
    void switch_output(unsigned) override {
        NSError *error = nil;
        if (![AVAudioSession.sharedInstance overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&error])
            throw std::runtime_error("cannot switch to the iPhone speaker");
        speaker_override_ = true;
    }
    // Back to the route the round started on (the Bluetooth speaker).
    void stop_extra_outputs() override {
        if (speaker_override_) [AVAudioSession.sharedInstance overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:nil];
        speaker_override_ = false;
    }

    uint32_t start_output() override {
        try { return open_output(); } catch (...) { stop_output(); throw; }  // tried again
    }
    uint32_t open_output() {
        session_ = ba_engine_audio_acquire(false, BA_BROADCAST_ENGINE_HOST);
        if (!session_) throw std::runtime_error(audio_failure());
        follow_route();
        std::lock_guard<std::mutex> lock(units_);
        AVAudioSession *session = AVAudioSession.sharedInstance;
        const double rate = session.sampleRate;
        output_latency_ns_ = uint64_t(session.outputLatency * 1e9);
        AudioComponent component = ba::output_component(kAudioUnitSubType_RemoteIO);
        if (!component) throw std::runtime_error("RemoteIO unavailable");
        check(AudioComponentInstanceNew(component, &output_), "create output unit");
        // The session rate, so the unit adds no hidden resampler of its own.
        ba::start_render_unit(output_, rate, render, this);
        output_unit_rate_ = uint32_t(rate);
        lost_ = false;
#if !BA_BROADCAST_ENGINE_HOST
        keys_.settle(int64_t(ba::host_now_ns()));  // the volume may have moved while nothing played
        [route_queue_ addOperationWithBlock:^{ stay_below_top(); }];
#endif
        return uint32_t(rate);
    }

    void stop_output() override {
        std::lock_guard<std::mutex> lock(units_);
        ba::dispose_unit(output_);
        if (session_) ba_engine_audio_release(session_), session_ = nullptr;
    }

    uint32_t start_capture(int slot, ba::CaptureSource source) override {
        if (source == ba::CaptureSource::system) return start_system(slot);
        if (source != ba::CaptureSource::mic) throw std::runtime_error("only the microphone and system audio can be captured on iPhone");
        if (slot == ba::MeasurementSlot) {
            measuring_ = true;
            if (input_) return uint32_t(AVAudioSession.sharedInstance.sampleRate);
        }
        if (input_) throw std::runtime_error("the microphone is already captured");
        input_slot_ = slot;
        input_session_ = ba_engine_audio_acquire(true, false);
        if (!input_session_) {
#if BA_BROADCAST_ENGINE_HOST
            throw std::runtime_error("the microphone cannot be used while ON AIR: the broadcast extension runs this iPhone's audio engine. Stop ON AIR to use it");
#else
            throw std::runtime_error(audio_failure());
#endif
        }
        follow_route();
        std::lock_guard<std::mutex> lock(units_);
        AVAudioSession *session = AVAudioSession.sharedInstance;
        const double rate = session.sampleRate;
        input_latency_ns_ = uint64_t(session.inputLatency * 1e9);
        AudioComponent component = ba::output_component(kAudioUnitSubType_RemoteIO);
        if (!component) throw std::runtime_error("RemoteIO unavailable");
        check(AudioComponentInstanceNew(component, &input_), "create input unit");
        const UInt32 on = 1, off = 0;
        check(AudioUnitSetProperty(input_, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, sizeof(on)), "enable input");
        check(AudioUnitSetProperty(input_, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, sizeof(off)), "disable output");
        const auto f = ba::float_pcm(rate, 1);
        check(AudioUnitSetProperty(input_, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &f, sizeof(f)), "set input format");
        AURenderCallbackStruct callback{input_ready, this};
        check(AudioUnitSetProperty(input_, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, sizeof(callback)),
              "set input callback");
        check(AudioUnitInitialize(input_), "initialize input unit");
        check(AudioOutputUnitStart(input_), "start microphone");
        return uint32_t(rate);
    }

    void stop_capture(int slot) override {
        if (slot == system_slot_) return stop_system();
        if (slot == ba::MeasurementSlot) {
            measuring_ = false;
            if (input_slot_ >= 0) return;
        } else if (measuring_.load()) {
            input_slot_ = -1;
            return;
        }
        std::lock_guard<std::mutex> lock(units_);
        ba::dispose_unit(input_);
        if (input_session_) ba_engine_audio_release(input_session_), input_session_ = nullptr;
    }
};
}  // namespace

uint64_t ba::host_now_ns() { return platform_now_ns(); }

extern "C" bool ba_system_audio_running(void) {
    ba_system_audio_ring *ring = system_ring();
    if (!ring || !BA_RING_LOAD(&ring->running)) return false;
    const uint64_t heartbeat = BA_RING_LOAD(&ring->heartbeat_ns), now = ba::host_now_ns();
    return heartbeat && now >= heartbeat && now - heartbeat < 5000000000ull;
}

extern "C" void ba_system_audio_push(const float *samples, uint32_t frames, uint64_t host_ns) {
#if BA_BROADCAST_ENGINE_HOST
    std::lock_guard<std::mutex> lock(system_capture_mutex);
    if (system_capture_slot >= 0) ba_engine_capture(system_capture_slot, samples, frames, host_ns);
#else
    (void)samples; (void)frames; (void)host_ns;
#endif
}

extern "C" uint16_t ba_audio_engine_start(const char *crash_file, const char *token) {
    static IOSAdapter adapter;
    static uint16_t port = [crash_file, token] {
        try {
            return ba::serve_loopback(adapter, crash_file, token ? token : "");
        } catch (const std::exception &) {
            return uint16_t(0);
        }
    }();
    return port;
}
