// Broadcast upload extension: iOS hands it the audio of other apps while the
// person runs a system broadcast (started from ON AIR or Control Center). It
// keeps only that audio, converts it with AVAudioConverter to the ring's fixed
// format. The opt-in engine host feeds the complete local engine directly;
// the default build writes the shared ring for the app's engine. Screen video
// and the microphone track are dropped.
#import <AVFAudio/AVFAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <ReplayKit/ReplayKit.h>
#include <mach/mach_time.h>

#include "../ba_system_audio_ring.h"
#include "../ba_audio_engine_ios.h"
#import <Security/Security.h>

static uint64_t host_now_ns(void) {
    static mach_timebase_info_data_t base;
    if (!base.denom) mach_timebase_info(&base);
    return (uint64_t)((__uint128_t)mach_absolute_time() * base.numer / base.denom);
}

// The native engine has process lifetime. ReplayKit may create a new handler
// in that same process, so its control capability must have the same lifetime.
static NSString *control_token(void) {
    static NSString *token;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint8_t bytes[32];
        if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) return;
        NSMutableString *text = [NSMutableString stringWithCapacity:64];
        for (size_t i = 0; i < sizeof(bytes); ++i) [text appendFormat:@"%02x", bytes[i]];
        token = text.copy;
    });
    return token;
}

static void post_changed(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR(BA_SYSTEM_AUDIO_CHANGED), NULL, NULL, true);
}

@interface BASystemAudioHandler : RPBroadcastSampleHandler
@end

@implementation BASystemAudioHandler {
    ba_system_audio_ring *_ring;
    AVAudioFormat *_output;
    AVAudioConverter *_converter;
    AVAudioFormat *_input;
    AVAudioPCMBuffer *_converted;
    BOOL _copyErrorReported;
    BOOL _engineHosted;
    NSURL *_endpoint;
    NSDictionary *_engineEndpoint;
    uint64_t _advertisedAt;

}

- (void)broadcastStartedWithSetupInfo:(NSDictionary<NSString *, NSObject *> *)setupInfo {
    NSString *group = NSBundle.mainBundle.infoDictionary[@BA_SYSTEM_AUDIO_GROUP_KEY];
    NSURL *container = group ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group] : nil;
    _ring = container ? ba_system_audio_ring_map([container URLByAppendingPathComponent:@BA_SYSTEM_AUDIO_FILE].fileSystemRepresentation, 1) : NULL;
    if (!_ring) {
        [self finishBroadcastWithError:[NSError errorWithDomain:@"OpenSound" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"Could not reach OpenSound. Reinstall the app."}]];
        return;
    }
    _engineHosted = [NSBundle.mainBundle.infoDictionary[@BA_BROADCAST_ENGINE_KEY] boolValue];
    // The app's engine reports these counters, so they live in the shared ring.
    if (!_engineHosted) ba_measure_attach(_ring->feed, 1);
    if (_engineHosted) {
        NSString *token = control_token();
        if (!token) {
            [self finishBroadcastWithError:[NSError errorWithDomain:@"OpenSound" code:2
                userInfo:@{NSLocalizedDescriptionKey: @"Could not create the audio engine control capability."}]];
            return;
        }
        NSURL *library = [container URLByAppendingPathComponent:@"Library" isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:library withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *crash = [library URLByAppendingPathComponent:@"broadcast-engine-crash.txt"].path;
        uint16_t port = ba_audio_engine_start(crash.fileSystemRepresentation, token.UTF8String);
        _endpoint = [container URLByAppendingPathComponent:@BA_BROADCAST_ENGINE_ENDPOINT];
        _engineEndpoint = @{@"port": @(port), @"token": token, @"instance": NSUUID.UUID.UUIDString};
        if (!port || ![self advertiseEngine]) {
            [self finishBroadcastWithError:[NSError errorWithDomain:@"OpenSound" code:3
                userInfo:@{NSLocalizedDescriptionKey: @"Could not start or advertise the broadcast audio engine."}]];
            return;
        }
    }
    _output = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                               sampleRate:BA_SYSTEM_AUDIO_RATE channels:2 interleaved:YES];
    BA_RING_STORE(&_ring->stop, 0u);
    BA_RING_STORE(&_ring->heartbeat_ns, host_now_ns());
    BA_RING_STORE(&_ring->running, 1u);
    post_changed();
}

- (BOOL)advertiseEngine {
    NSMutableDictionary *endpoint = [_engineEndpoint mutableCopy];
    endpoint[@"expires_ms"] = @((int64_t)(NSDate.date.timeIntervalSince1970 * 1000) + 5000);
    NSData *json = [NSJSONSerialization dataWithJSONObject:endpoint options:0 error:nil];
    _advertisedAt = host_now_ns();
    return json && [json writeToURL:_endpoint options:NSDataWritingAtomic error:nil];
}

- (void)markStopped {
    // Withdraw the endpoint before notifying the app, so a host refresh cannot
    // reconnect to this engine while ReplayKit is finishing the broadcast.
    if (_endpoint) [NSFileManager.defaultManager removeItemAtURL:_endpoint error:nil];
    if (_ring) BA_RING_STORE(&_ring->running, 0u);
    post_changed();
}

- (void)broadcastFinished { [self markStopped]; }

- (void)processSampleBuffer:(CMSampleBufferRef)sampleBuffer withType:(RPSampleBufferType)type {
    if (!_ring) return;
    // OpenSound went off air: end the system broadcast too (iOS shows the reason).
    if (BA_RING_LOAD(&_ring->stop)) {
        [self markStopped];
        [self finishBroadcastWithError:[NSError errorWithDomain:@"OpenSound" code:0
            userInfo:@{NSLocalizedDescriptionKey: @"OpenSound went off air."}]];
        return;
    }
    const uint64_t now = host_now_ns();
    BA_RING_STORE(&_ring->heartbeat_ns, now);
    if (_engineHosted && now - _advertisedAt >= 1000000000ull && ![self advertiseEngine]) {
        NSLog(@"OpenSound could not refresh the broadcast engine endpoint");
    }
    ba_measure_buffer(type == RPSampleBufferTypeAudioApp ? 1 : type == RPSampleBufferTypeAudioMic ? 2 : 0,
                      type == RPSampleBufferTypeVideo ? 1 : (uint32_t)MAX(0, CMSampleBufferGetNumSamples(sampleBuffer)));
    if (type != RPSampleBufferTypeAudioApp) return;
    [self write:sampleBuffer];
}

- (void)write:(CMSampleBufferRef)sample {
    CMAudioFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    const CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (!description || frames <= 0) return;
    // A new input format (rate, channels, sample type) needs a new converter.
    if (!_input || !CMFormatDescriptionEqual(_input.formatDescription, description)) {
        _input = [[AVAudioFormat alloc] initWithCMAudioFormatDescription:description];
        _converter = _input ? [[AVAudioConverter alloc] initFromFormat:_input toFormat:_output] : nil;
    }
    if (!_converter) { ba_measure_dropped(); return; }
    AVAudioPCMBuffer *in = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_input frameCapacity:(AVAudioFrameCount)frames];
    if (!in) { ba_measure_dropped(); return; }
    // frameLength sets each AudioBuffer's mDataByteSize. Copying first gives
    // Core Media a zero-byte destination and fails with OSStatus -12731.
    in.frameLength = (AVAudioFrameCount)frames;
    const OSStatus copied = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, 0, (int32_t)frames, in.mutableAudioBufferList);
    if (copied != noErr) {
        // Metadata only, once per extension instance: never log audio samples.
        if (!_copyErrorReported) NSLog(@"OpenSound ReplayKit PCM copy failed (OSStatus %d)", (int)copied);
        _copyErrorReported = YES;
        ba_measure_dropped();
        return;
    }

    const AVAudioFrameCount room = (AVAudioFrameCount)(frames * BA_SYSTEM_AUDIO_RATE / _input.sampleRate) + 64;
    if (!_converted || _converted.frameCapacity < room) _converted = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_output frameCapacity:room];
    __block BOOL given = NO;
    NSError *error = nil;
    [_converter convertToBuffer:_converted error:&error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount packets, AVAudioConverterInputStatus *status) {
        if (given) { *status = AVAudioConverterInputStatus_NoDataNow; return nil; }
        given = YES; *status = AVAudioConverterInputStatus_HaveData; return in;
    }];
    const uint32_t out = _converted.frameLength;
    if (error || !out) { ba_measure_dropped(); return; }

    // Capture time: the buffer's presentation time is on the host clock.
    const CMTime pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), 1000000000, kCMTimeRoundingMethod_Default);
    const uint64_t start_ns = pts.flags & kCMTimeFlags_Valid ? (uint64_t)pts.value : host_now_ns();
    const uint64_t end_ns = start_ns + (uint64_t)(frames * 1e9 / _input.sampleRate);

    const float *samples = _converted.floatChannelData[0];
    ba_measure_pcm(samples, out * 2);
    if (_engineHosted) {
        // ReplayKit and the entire native engine share this extension process.
        // PCM never travels through the app or the control connection.
        ba_system_audio_push(samples, out, start_ns);
        return;
    }
    uint64_t written = _ring->written;
    for (uint32_t done = 0; done < out;) {
        const uint32_t at = (uint32_t)(written % BA_SYSTEM_AUDIO_FRAMES);
        const uint32_t n = MIN(out - done, BA_SYSTEM_AUDIO_FRAMES - at);
        memcpy(&_ring->samples[at * 2], &samples[done * 2], n * 2 * sizeof(float));
        done += n, written += n;
    }
    BA_RING_STORE(&_ring->end_host_ns, end_ns);
    BA_RING_STORE(&_ring->written, written);
}

@end
