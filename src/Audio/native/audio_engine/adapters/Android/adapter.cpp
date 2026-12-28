// Android adapter for the audio engine: AAudio output and microphone, inside the
// app's process like on the iPhone. AudioEngine.kt starts it and answers what only
// Android's Java side knows: outputs, volume, audio focus and permissions. Other
// apps' sound ("system") is not captured. Owns OS audio only; the engine owns the samples.
#include <aaudio/AAudio.h>
#include <jni.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "../../engine/engine.h"
#include "../../playback/playback.h"
#include "../shared/host_clock.h"

namespace {
JavaVM *vm = nullptr;
jobject java_host = nullptr;  // the AudioEngine object

// ---- Calls to AudioEngine.kt, from any engine thread but an audio one

struct Attached {  // a thread leaves the Java VM when it ends
    bool attached = false;
    ~Attached() { if (attached) vm->DetachCurrentThread(); }
};
JNIEnv *java() {
    static thread_local Attached thread;
    JNIEnv *env = nullptr;
    if (vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6) == JNI_EDETACHED) {
        if (vm->AttachCurrentThread(&env, nullptr) != JNI_OK) throw std::runtime_error("no Java thread");
        thread.attached = true;
    }
    return env;
}
std::string text(JNIEnv *env, jstring value) {
    if (!value) return {};
    const char *chars = env->GetStringUTFChars(value, nullptr);
    std::string out = chars ? chars : "";
    if (chars) env->ReleaseStringUTFChars(value, chars);
    env->DeleteLocalRef(value);
    return out;
}
// Every call takes and returns one JSON text: {"op": ...}. Kotlin catches its own errors.
ba::json ask(const ba::json &question) {
    JNIEnv *env = java();
    static const jmethodID method = env->GetMethodID(env->GetObjectClass(java_host), "answer", "(Ljava/lang/String;)Ljava/lang/String;");
    jstring asked = env->NewStringUTF(question.dump(-1, ' ', true).c_str());
    const auto reply = static_cast<jstring>(env->CallObjectMethod(java_host, method, asked));
    env->DeleteLocalRef(asked);
    return ba::json::parse(text(env, reply));
}

void check(aaudio_result_t result, const char *what) {
    if (result < 0) throw std::runtime_error(std::string(what) + ": " + AAudio_convertResultToText(result));
}

// When a frame passes the speaker or microphone. Android reports it for one recent
// frame at a time, a little unevenly: follow the reports slowly, so that playback
// is not adjusted for their noise, and move at once only when they agree on a jump.
class FrameTimes {
    static constexpr double JumpNs = 10e6;
    static constexpr int Agree = 5;
    double origin_ = 0;  // when frame 0 passed, at the nominal rate
    int64_t last_ = -1;
    int jumped_ = 0, reports_ = 0;

   public:
    // fallback: used until Android has reported anything.
    uint64_t at(AAudioStream *stream, int64_t frame, double rate, uint64_t fallback) {
        int64_t position = 0, time = 0;
        if (AAudioStream_getTimestamp(stream, CLOCK_MONOTONIC, &position, &time) == AAUDIO_OK && position > 0 && position != last_) {
            last_ = position;
            const double origin = double(time) - double(position) * 1e9 / rate, off = origin - origin_;
            if (!reports_) origin_ = origin, reports_ = 1;
            // The mean of the first reports, then slowly: one odd first report must
            // not shift the start of a calibration's recording.
            else if (std::abs(off) < JumpNs) origin_ += std::max(0.02, 1.0 / ++reports_) * off, jumped_ = 0;
            else if (++jumped_ >= Agree) origin_ = origin, jumped_ = 0;
        }
        return reports_ ? uint64_t(origin_ + double(frame) * 1e9 / rate) : fallback;
    }
};

struct Stream {
    AAudioStream *stream = nullptr;
    FrameTimes times;
    int64_t frames = 0;  // handed over since it was opened
    double rate = 0;

    void close() {
        if (!stream) return;
        AAudioStream_requestStop(stream);
        aaudio_stream_state_t next = AAUDIO_STREAM_STATE_UNINITIALIZED;
        AAudioStream_waitForStateChange(stream, AAUDIO_STREAM_STATE_STOPPING, &next, 200000000);
        // Android 10 can still be leaving the last callback here.
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
        AAudioStream_close(stream);
        stream = nullptr;
    }
};

class AndroidAdapter final : public ba::Adapter {
    // Opened and closed on the engine's control thread; the microphone is also
    // opened again on the thread where Android reports it was disconnected.
    std::mutex streams_;
    Stream output_, input_;
    std::atomic<int> input_slot_{-1};
    // One microphone: a calibration listens to the same stream as the Session.
    std::atomic<bool> measuring_{false};
    std::atomic<bool> moved_{false}, silent_{false};
    std::string chosen_;   // an output's id, or empty: Android chooses
    int32_t opened_for_ = AAUDIO_UNSPECIFIED;  // the device asked for
    std::vector<float> stereo_ = std::vector<float>(ba::MaxCallback * 2);

    static aaudio_data_callback_result_t render(AAudioStream *stream, void *self, void *data, int32_t frames) {
        auto *a = static_cast<AndroidAdapter *>(self);
        auto &o = a->output_;
        auto *out = static_cast<float *>(data);
        const uint64_t queued = uint64_t(double(std::max<int64_t>(0, o.frames - AAudioStream_getFramesRead(stream))) * 1e9 / o.rate);
        const uint64_t first = o.times.at(stream, o.frames, o.rate, ba::host_now_ns() + queued);
        for (int32_t done = 0; done < frames;) {
            const int32_t n = std::min<int32_t>(frames - done, ba::MaxCallback);
            ba_engine_render(out + done * 2, uint32_t(n), first + uint64_t(double(done) * 1e9 / o.rate));
            done += n;
        }
        // Another app has the sound (a call): keep time, but say nothing.
        if (a->silent_.load(std::memory_order_relaxed)) std::fill_n(out, size_t(frames) * 2, 0.0f);
        o.frames += frames;
        return AAUDIO_CALLBACK_RESULT_CONTINUE;
    }
    static aaudio_data_callback_result_t captured(AAudioStream *stream, void *self, void *data, int32_t frames) {
        auto *a = static_cast<AndroidAdapter *>(self);
        auto &i = a->input_;
        const auto *in = static_cast<const float *>(data);
        const uint64_t length = uint64_t(double(frames) * 1e9 / i.rate);
        const uint64_t first = i.times.at(stream, i.frames, i.rate, ba::host_now_ns() - length);
        const int slot = a->input_slot_.load();
        const bool measuring = a->measuring_.load();
        for (int32_t done = 0; done < frames;) {
            const int32_t n = std::min<int32_t>(frames - done, ba::MaxCallback);
            for (int32_t k = 0; k < n; ++k) a->stereo_[size_t(k) * 2] = a->stereo_[size_t(k) * 2 + 1] = in[done + k];
            const uint64_t at = first + uint64_t(double(done) * 1e9 / i.rate);
            if (measuring) ba_engine_capture(ba::MeasurementSlot, a->stereo_.data(), uint32_t(n), at);
            if (slot >= 0) ba_engine_capture(slot, a->stereo_.data(), uint32_t(n), at);
            done += n;
        }
        i.frames += frames;
        return AAUDIO_CALLBACK_RESULT_CONTINUE;
    }
    // Headphones came or went, or Android's audio service restarted: this stream
    // is dead. Erlang chooses the output again (outputs_changed).
    static void output_ended(AAudioStream *, void *self, aaudio_result_t) {
        static_cast<AndroidAdapter *>(self)->moved_ = true;
        ba::outputs_changed();
    }
    static void input_ended(AAudioStream *, void *self, aaudio_result_t) {
        std::thread([a = static_cast<AndroidAdapter *>(self)] {
            for (int tries = 0; tries < 10; ++tries) {
                std::this_thread::sleep_for(std::chrono::milliseconds(200));
                std::lock_guard<std::mutex> lock(a->streams_);
                if (a->input_slot_ < 0 && !a->measuring_) return;
                try {
                    a->open_input(int32_t(a->input_.rate));  // the sender keeps its rate
                    return;
                } catch (const std::exception &) {}
            }
            ba::audio_resume_failed(AAUDIO_ERROR_DISCONNECTED);
        }).detach();
    }

    template <class Setup>
    static void open(Stream &s, AAudioStream_dataCallback data, AAudioStream_errorCallback ended, void *self, Setup setup, const char *what) {
        s.close();
        AAudioStreamBuilder *builder = nullptr;
        check(AAudio_createStreamBuilder(&builder), what);
        AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_FLOAT);
        AAudioStreamBuilder_setSharingMode(builder, AAUDIO_SHARING_MODE_SHARED);
        // Sound is planned well ahead: an ordinary stream survives a busy phone
        // better than a low-latency one, and its delay is known.
        AAudioStreamBuilder_setPerformanceMode(builder, AAUDIO_PERFORMANCE_MODE_NONE);
        AAudioStreamBuilder_setDataCallback(builder, data, self);
        AAudioStreamBuilder_setErrorCallback(builder, ended, self);
        setup(builder);
        const auto result = AAudioStreamBuilder_openStream(builder, &s.stream);
        AAudioStreamBuilder_delete(builder);
        check(result, what);
        s.times = {}, s.frames = 0, s.rate = AAudioStream_getSampleRate(s.stream);
        if (const auto started = AAudioStream_requestStart(s.stream); started != AAUDIO_OK) {
            s.close();
            check(started, what);
        }
    }
    void open_input(int32_t rate) {
        open(input_, captured, input_ended, this, [&](AAudioStreamBuilder *b) {
            AAudioStreamBuilder_setDirection(b, AAUDIO_DIRECTION_INPUT);
            AAudioStreamBuilder_setChannelCount(b, 1);
            AAudioStreamBuilder_setSampleRate(b, rate);
            // Without the phone's own level control and noise reduction.
            AAudioStreamBuilder_setInputPreset(b, AAUDIO_INPUT_PRESET_VOICE_RECOGNITION);
        }, "open microphone");
    }
    // Android's number for the chosen output now; unspecified when it is not connected.
    int32_t wanted() {
        if (!chosen_.empty())
            for (const auto &o : ask({{"op", "outputs"}}))
                if (o.at("id") == chosen_) return o.at("device");
        return AAUDIO_UNSPECIFIED;
    }

   public:
    const char *host() const override { return "android-app"; }
    std::string device_type() override { return ask({{"op", "device_type"}}); }
    uint32_t device_channels(bool input) const override { return input ? 1 : 2; }
    // A round plays the output in use. Without a microphone it only plays.
    bool calibration_hardware() override { return !outputs().empty(); }

    // The one playing now first.
    std::vector<Output> outputs() override {
        std::lock_guard<std::mutex> lock(streams_);
        const int32_t now = output_.stream ? AAudioStream_getDeviceId(output_.stream) : wanted();
        std::vector<Output> list;
        for (const auto &o : ask({{"op", "outputs"}})) {
            Output row{o.at("name"), 2, o.at("onboard"), o.at("bluetooth"), o.at("volume"), o.at("id"), o.at("hdmi")};
            list.insert(o.at("device") == now ? list.begin() : list.end(), std::move(row));
        }
        return list;
    }
    void choose_output(const std::string &id) override {
        std::lock_guard<std::mutex> lock(streams_);
        chosen_ = id;
        if (output_.stream && wanted() != opened_for_) moved_ = true;
    }
    bool output_moved() override { return moved_; }

    uint32_t start_output() override {
        const std::string refused = ask({{"op", "open"}, {"kind", "speaker"}});
        if (!refused.empty()) throw std::runtime_error(refused);
        try {
            std::lock_guard<std::mutex> lock(streams_);
            moved_ = false;
            opened_for_ = wanted();
            open(output_, render, output_ended, this, [&](AAudioStreamBuilder *b) {
                AAudioStreamBuilder_setDirection(b, AAUDIO_DIRECTION_OUTPUT);
                AAudioStreamBuilder_setChannelCount(b, 2);
                AAudioStreamBuilder_setUsage(b, AAUDIO_USAGE_MEDIA);
                AAudioStreamBuilder_setContentType(b, AAUDIO_CONTENT_TYPE_MUSIC);
                AAudioStreamBuilder_setDeviceId(b, opened_for_);
            }, "open speaker");
            return uint32_t(output_.rate);
        } catch (...) {
            ask({{"op", "close"}, {"kind", "speaker"}});
            throw;
        }
    }
    void stop_output() override {
        {
            std::lock_guard<std::mutex> lock(streams_);
            output_.close();
        }
        ask({{"op", "close"}, {"kind", "speaker"}});
    }

    uint32_t start_capture(int slot, ba::CaptureSource source) override {
        const bool measure = slot == ba::MeasurementSlot;
        if (source != ba::CaptureSource::mic || (slot < 0 && !measure)) throw std::runtime_error("only the microphone can be captured on Android");
        if (measure ? input_slot_ >= 0 : measuring_.load()) {  // open already
            if (measure) measuring_ = true; else input_slot_ = slot;
            return uint32_t(input_.rate);
        }
        if (input_slot_ >= 0) throw std::runtime_error("the microphone is already captured");
        const std::string refused = ask({{"op", "open"}, {"kind", "microphone"}});
        if (!refused.empty()) throw std::runtime_error(refused);
        std::lock_guard<std::mutex> lock(streams_);
        if (measure) measuring_ = true; else input_slot_ = slot;
        try {
            open_input(48000);  // a phone's usual own rate; Android converts others
        } catch (...) {
            input_slot_ = -1, measuring_ = false;
            ask({{"op", "close"}, {"kind", "microphone"}});
            throw;
        }
        return uint32_t(input_.rate);
    }
    void stop_capture(int slot) override {
        if (slot == ba::MeasurementSlot) measuring_ = false; else input_slot_ = -1;
        if (input_slot_ >= 0 || measuring_) return;
        {
            std::lock_guard<std::mutex> lock(streams_);
            input_.close();
        }
        ask({{"op", "close"}, {"kind", "microphone"}});
    }

    float set_output_volume(float volume) override { return ask({{"op", "set_volume"}, {"volume", volume}}); }
    OutputKnob output_knob() override {
        const auto k = ask({{"op", "volume"}});
        return {k.at("volume"), k.at("muted"), k.at("gain_db").is_number() ? k.at("gain_db").get<float>() : NAN};
    }
    ba::json output_details() override {
        { std::lock_guard<std::mutex> lock(streams_); if (!output_.stream) return nullptr; }
        const auto list = outputs();
        if (list.empty()) return nullptr;
        const Output &now = list.front();
        return {{"name", now.name}, {"kind", now.bluetooth ? "bluetooth" : now.hdmi ? "hdmi" : now.onboard ? "speakers" : "other"}};
    }

    void silence(bool on) {
        if (silent_.exchange(on) != on) ba::audio_interruption(!on);
    }
};
AndroidAdapter adapter;
}  // namespace

uint64_t ba::host_now_ns() { return platform_now_ns(); }

extern "C" JNIEXPORT jstring JNICALL Java_org_beamaudio_runtime_AudioEngine_serve(JNIEnv *env, jobject self, jstring socket, jstring crash) {
    env->GetJavaVM(&vm);
    java_host = env->NewGlobalRef(self);
    static std::string crash_file = text(env, crash);  // read when the engine crashes
    try {
        ba::serve_local(adapter, crash_file.c_str(), text(env, socket));
        return nullptr;
    } catch (const std::exception &e) { return env->NewStringUTF(e.what()); }
}
// Can block: never on the main thread.
extern "C" JNIEXPORT void JNICALL Java_org_beamaudio_runtime_AudioEngine_silence(JNIEnv *, jobject, jboolean on) { adapter.silence(on); }
extern "C" JNIEXPORT void JNICALL Java_org_beamaudio_runtime_AudioEngine_volumeSteps(JNIEnv *, jobject, jint presses) { ba::emit_volume_steps(presses); }
