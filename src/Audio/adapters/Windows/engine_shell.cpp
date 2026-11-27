// Windows shell for the audio engine: WASAPI shared mode on the default output
// device, the default microphone, system audio through process loopback and a
// test tone. Owns OS audio only; the engine owns the samples.
//
// Every stream is opened as interleaved stereo float32 at the device's own rate
// (system audio: 48 kHz); WASAPI converts the channel layout. Callbacks hand the
// engine the host time of the first frame at the speaker (output) or at capture
// (input), on the QPC clock that ba::host_now_ns() reads.
//
// System audio is every process's output except this engine's own process
// tree, so received audio is not captured again (the Mac tap's exclusion).
// Other engines on the same PC (a second Device) are captured.
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
// clang-format off
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <avrt.h>
#include <mmdeviceapi.h>
// clang-format on

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "../../engine/engine.h"

namespace {
uint64_t qpc_frequency() {
    static const uint64_t frequency = [] {
        LARGE_INTEGER f;
        QueryPerformanceFrequency(&f);
        return uint64_t(f.QuadPart);
    }();
    return frequency;
}

void check(HRESULT hr, const char *what) {
    if (FAILED(hr)) {
        char text[160];
        snprintf(text, sizeof(text), "%s (HRESULT 0x%08lX)", what, static_cast<unsigned long>(hr));
        throw std::runtime_error(text);
    }
}

template <class T>
struct Com {  // owns one COM reference
    T *p = nullptr;
    Com() = default;
    Com(const Com &) = delete;
    Com &operator=(const Com &) = delete;
    ~Com() { reset(); }
    void reset() {
        if (p) p->Release(), p = nullptr;
    }
    T **put() { return reset(), &p; }
    T *operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
};

// Interleaved stereo float32: the one format the engine exchanges.
WAVEFORMATEX stereo_float(uint32_t rate) {
    WAVEFORMATEX f{};
    f.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
    f.nChannels = 2;
    f.nSamplesPerSec = rate;
    f.wBitsPerSample = 32;
    f.nBlockAlign = 8;
    f.nAvgBytesPerSec = rate * 8;
    return f;
}

constexpr REFERENCE_TIME BufferDuration = 200000;  // 20 ms, in 100 ns units
constexpr DWORD ConvertFlags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

// The default endpoint's client and mix rate (render: speakers, capture: microphone).
uint32_t open_default(EDataFlow flow, Com<IAudioClient> &client) {
    Com<IMMDeviceEnumerator> devices;
    check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, __uuidof(IMMDeviceEnumerator),
                           reinterpret_cast<void **>(devices.put())),
          "open audio devices");
    Com<IMMDevice> device;
    const HRESULT found = devices->GetDefaultAudioEndpoint(flow, eConsole, device.put());
    if (found == HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) throw std::runtime_error(flow == eRender ? "no default output device" : "no default microphone");
    check(found, "find default audio device");
    const HRESULT activated = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void **>(client.put()));
    if (activated == E_ACCESSDENIED)
        throw std::runtime_error("microphone access denied; allow it in Settings > Privacy & security > Microphone");
    check(activated, "open audio device");
    WAVEFORMATEX *mix = nullptr;
    check(client->GetMixFormat(&mix), "read device format");
    const uint32_t rate = mix->nSamplesPerSec;
    CoTaskMemFree(mix);
    return rate;
}

// Waits for ActivateAudioInterfaceAsync, which process loopback requires.
struct Activation final : IActivateAudioInterfaceCompletionHandler, IAgileObject {
    std::atomic<ULONG> refs{1};
    HANDLE done = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    HRESULT result = E_FAIL;
    IAudioClient *client = nullptr;
    ~Activation() { CloseHandle(done); }
    STDMETHODIMP QueryInterface(REFIID iid, void **out) override {
        if (iid == __uuidof(IUnknown) || iid == __uuidof(IActivateAudioInterfaceCompletionHandler))
            *out = static_cast<IActivateAudioInterfaceCompletionHandler *>(this);
        else if (iid == __uuidof(IAgileObject))
            *out = static_cast<IAgileObject *>(this);
        else
            return *out = nullptr, E_NOINTERFACE;
        AddRef();
        return S_OK;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return ++refs; }
    STDMETHODIMP_(ULONG) Release() override {
        const ULONG n = --refs;
        if (!n) delete this;
        return n;
    }
    STDMETHODIMP ActivateCompleted(IActivateAudioInterfaceAsyncOperation *operation) override {
        HRESULT hr = E_FAIL;
        IUnknown *unknown = nullptr;
        if (SUCCEEDED(operation->GetActivateResult(&hr, &unknown)) && SUCCEEDED(hr))
            hr = unknown->QueryInterface(__uuidof(IAudioClient), reinterpret_cast<void **>(&client));
        if (unknown) unknown->Release();
        result = hr;
        SetEvent(done);
        return S_OK;
    }
};

// One running capture: microphone, system audio or the test tone. Several run
// at once, each feeding its own engine slot from its own thread.
struct Capture {
    int slot = -1;
    uint32_t rate = 0;
    Com<IAudioClient> client;
    Com<IAudioCaptureClient> capture;
    HANDLE ready = nullptr;
    std::atomic<bool> running{false};
    std::thread thread;
    std::vector<float> silence;

    ~Capture() {
        if (running.exchange(false) && thread.joinable()) thread.join();
        if (client) client->Stop();
        if (ready) CloseHandle(ready);
    }

    void start_client() {
        ready = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        check(client->SetEventHandle(ready), "set capture event");
        check(client->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void **>(capture.put())), "open capture");
        silence.assign(size_t(rate) * 2, 0.0f);  // one second; packets are 10-20 ms
        check(client->Start(), "start capture");
        running = true;
        thread = std::thread([this] { serve(); });
    }

    void serve() {
        CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        DWORD task_index = 0;
        HANDLE task = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_index);
        while (running) {
            if (WaitForSingleObject(ready, 100) != WAIT_OBJECT_0) continue;
            for (;;) {
                UINT32 next = 0;
                if (FAILED(capture->GetNextPacketSize(&next)) || !next) break;
                BYTE *data = nullptr;
                UINT32 frames = 0;
                DWORD flags = 0;
                UINT64 position = 0, qpc = 0;  // qpc: when the first frame was captured, in 100 ns units
                if (FAILED(capture->GetBuffer(&data, &frames, &flags, &position, &qpc))) break;
                const float *in = reinterpret_cast<const float *>(data);
                if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) && frames <= silence.size() / 2) in = silence.data();
                if (!(flags & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR)) ba_engine_capture(slot, in, frames, qpc * 100);
                capture->ReleaseBuffer(frames);
            }
        }
        if (task) AvRevertMmThreadCharacteristics(task);
        CoUninitialize();
    }
};

class WindowsShell final : public ba::Shell {
    Com<IAudioClient> output_;
    Com<IAudioRenderClient> render_;
    Com<IAudioClock> clock_;
    HANDLE output_ready_ = nullptr;
    uint32_t output_rate_ = 0, output_frames_ = 0;
    std::atomic<bool> output_running_{false};
    std::thread output_thread_;
    std::map<int, std::unique_ptr<Capture>> captures_;

    // Fills whatever the device has room for. The device clock says which
    // frame is at the speaker now; the first new frame follows everything
    // already queued, so it plays (written - played) frames later.
    void render_loop() {
        CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        DWORD task_index = 0;
        HANDLE task = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_index);
        UINT64 frequency = 0;
        clock_->GetFrequency(&frequency);
        uint64_t written = output_frames_;  // the silent pre-roll
        while (output_running_) {
            if (WaitForSingleObject(output_ready_, 100) != WAIT_OBJECT_0) continue;
            UINT32 padding = 0;
            if (FAILED(output_->GetCurrentPadding(&padding))) break;
            const UINT32 room = output_frames_ - padding;
            if (!room) continue;
            BYTE *data = nullptr;
            if (FAILED(render_->GetBuffer(room, &data))) break;
            UINT64 position = 0, qpc = 0;
            const bool timed = SUCCEEDED(clock_->GetPosition(&position, &qpc)) && frequency;
            const double played = timed ? double(position) * output_rate_ / double(frequency) : double(written - padding);
            const uint64_t at = timed ? qpc * 100 : ba::host_now_ns();
            float *out = reinterpret_cast<float *>(data);
            for (UINT32 done = 0; done < room;) {
                const UINT32 n = std::min<UINT32>(room - done, 4096);
                const double ahead = double(written + done) - played;
                ba_engine_render(out + size_t(done) * 2, n, at + uint64_t(std::max(0.0, ahead) * 1e9 / output_rate_));
                done += n;
            }
            render_->ReleaseBuffer(room, 0);
            written += room;
        }
        if (task) AvRevertMmThreadCharacteristics(task);
        CoUninitialize();
    }

    static void start_microphone(Capture &c) {
        c.rate = open_default(eCapture, c.client);
        const WAVEFORMATEX f = stereo_float(c.rate);
        const HRESULT hr = c.client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK | ConvertFlags, BufferDuration,
                                                0, &f, nullptr);
        if (hr == E_ACCESSDENIED) throw std::runtime_error("microphone access denied; allow it in Settings > Privacy & security > Microphone");
        check(hr, "open microphone");
        c.start_client();
    }

    // Every process's output except this engine's process tree (Windows 10 2004+).
    static void start_system(Capture &c) {
        AUDIOCLIENT_ACTIVATION_PARAMS params{};
        params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
        params.ProcessLoopbackParams.TargetProcessId = GetCurrentProcessId();
        params.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE;
        PROPVARIANT activation{};
        activation.vt = VT_BLOB;
        activation.blob.cbSize = sizeof(params);
        activation.blob.pBlobData = reinterpret_cast<BYTE *>(&params);
        auto *handler = new Activation();
        IActivateAudioInterfaceAsyncOperation *operation = nullptr;
        HRESULT hr = ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, __uuidof(IAudioClient), &activation, handler, &operation);
        if (SUCCEEDED(hr)) {
            WaitForSingleObject(handler->done, INFINITE);
            hr = handler->result;
            c.client.p = handler->client, handler->client = nullptr;
        }
        if (operation) operation->Release();
        handler->Release();
        check(hr, "open system audio capture (needs Windows 10 version 2004 or later)");
        c.rate = 48000;  // the virtual loopback device has no format of its own
        const WAVEFORMATEX f = stereo_float(c.rate);
        check(c.client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK | ConvertFlags,
                                   BufferDuration, 0, &f, nullptr),
              "start system audio capture");
        c.start_client();
    }

    // 440 Hz at -12 dBFS in 10 ms blocks stamped on an ideal host clock: a
    // capture source with no device drift, for measurements.
    static void start_tone(Capture &c) {
        static constexpr uint32_t rate = 48000, frames = 480;
        c.rate = rate;
        c.running = true;
        c.thread = std::thread([&c] {
            const uint64_t start = ba::host_now_ns();
            std::vector<float> block(frames * 2);
            for (uint64_t n = 0; c.running; n += frames) {
                for (uint32_t i = 0; i < frames; ++i)
                    block[i * 2] = block[i * 2 + 1] = 0.25f * float(std::sin(2 * 3.14159265358979323846 * 440.0 * double(n + i) / rate));
                ba_engine_capture(c.slot, block.data(), frames, start + n * 1000000000ull / rate);
                const uint64_t next = start + (n + frames) * 1000000000ull / rate, now = ba::host_now_ns();
                if (next > now) std::this_thread::sleep_for(std::chrono::nanoseconds(next - now));
            }
        });
    }

   public:
    WindowsShell() { check(CoInitializeEx(nullptr, COINIT_MULTITHREADED), "initialize COM"); }
    ~WindowsShell() override {
        stop_output();
        captures_.clear();
        CoUninitialize();
    }

    uint32_t start_output() override {
        try {
            output_rate_ = open_default(eRender, output_);
            const WAVEFORMATEX f = stereo_float(output_rate_);
            check(output_->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK | ConvertFlags, BufferDuration, 0, &f,
                                      nullptr),
                  "open output");
            output_ready_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
            check(output_->SetEventHandle(output_ready_), "set output event");
            check(output_->GetBufferSize(&output_frames_), "read output buffer size");
            check(output_->GetService(__uuidof(IAudioRenderClient), reinterpret_cast<void **>(render_.put())), "open output");
            check(output_->GetService(__uuidof(IAudioClock), reinterpret_cast<void **>(clock_.put())), "open output clock");
            BYTE *data = nullptr;  // start from silence, so the first event finds the queue full
            check(render_->GetBuffer(output_frames_, &data), "fill output");
            render_->ReleaseBuffer(output_frames_, AUDCLNT_BUFFERFLAGS_SILENT);
            check(output_->Start(), "start output");
        } catch (...) {
            stop_output();
            throw;
        }
        output_running_ = true;
        output_thread_ = std::thread([this] { render_loop(); });
        return output_rate_;
    }

    void stop_output() override {
        if (output_running_.exchange(false) && output_thread_.joinable()) output_thread_.join();
        if (output_) output_->Stop();
        clock_.reset(), render_.reset(), output_.reset();
        if (output_ready_) CloseHandle(output_ready_), output_ready_ = nullptr;
    }

    uint32_t start_capture(int slot, const std::string &source) override {
        auto c = std::make_unique<Capture>();
        c->slot = slot;
        if (source == "system") start_system(*c);
        else if (source == "mic") start_microphone(*c);
        else if (source == "tone") start_tone(*c);
        else throw std::runtime_error("unsupported capture source " + source);
        const uint32_t rate = c->rate;
        captures_[slot] = std::move(c);
        return rate;
    }

    void stop_capture(int slot) override { captures_.erase(slot); }
};
}  // namespace

uint64_t ba::host_now_ns() {
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    const uint64_t ticks = uint64_t(now.QuadPart), f = qpc_frequency();
    return ticks / f * 1000000000ull + ticks % f * 1000000000ull / f;
}

int main(int argc, const char **argv) {
    WindowsShell shell;
    return ba::run(shell, argc, argv);
}
