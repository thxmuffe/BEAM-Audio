// Windows shell: WASAPI shared mode. Normal audio uses the default endpoints;
// Session calibration enumerates all active outputs and microphones. Each
// endpoint retains its own sample clock and QPC timestamps. A failed extra
// endpoint is reported by name without preventing attempts on the others.
// Owns OS audio only; the engine owns the samples. Test signals come from the
// synth (native/synth), not from here.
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
#include <initguid.h>
// clang-format off
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <functiondiscoverykeys_devpkey.h>
// clang-format on

#include <algorithm>
#include <atomic>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "../../core/engine.h"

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

struct Endpoint {
    std::wstring id;
    std::string name;
    GUID container{};
    bool speaker = false;
};

Com<IMMDeviceEnumerator> &enumerator() {
    // Used only by the COM-initialized engine control thread.
    static thread_local Com<IMMDeviceEnumerator> devices;
    if (!devices)
        check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, __uuidof(IMMDeviceEnumerator),
                               reinterpret_cast<void **>(devices.put())), "open audio devices");
    return devices;
}

std::wstring endpoint_id(IMMDevice *device) {
    LPWSTR text = nullptr;
    check(device->GetId(&text), "read audio endpoint ID");
    std::wstring id(text);
    CoTaskMemFree(text);
    return id;
}

std::string utf8(const wchar_t *text) {
    const int size = WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
    std::string value(size, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text, -1, value.data(), size, nullptr, nullptr);
    if (size) value.pop_back();
    return value;
}

std::vector<Endpoint> endpoints(EDataFlow flow, const std::wstring &preferred = {}) {
    std::wstring first = preferred;
    if (first.empty()) {
        Com<IMMDevice> device;
        if (SUCCEEDED(enumerator()->GetDefaultAudioEndpoint(flow, eConsole, device.put()))) first = endpoint_id(device.p);
    }
    Com<IMMDeviceCollection> collection;
    check(enumerator()->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, collection.put()), "list audio endpoints");
    UINT count = 0;
    check(collection->GetCount(&count), "count audio endpoints");
    std::vector<Endpoint> list;
    for (UINT i = 0; i < count; ++i) {
        Com<IMMDevice> device;
        if (FAILED(collection->Item(i, device.put()))) continue;
        Endpoint entry;
        entry.id = endpoint_id(device.p);
        entry.name = utf8(entry.id.c_str());
        Com<IPropertyStore> properties;
        if (SUCCEEDED(device->OpenPropertyStore(STGM_READ, properties.put()))) {
            PROPVARIANT value{};
            if (SUCCEEDED(properties->GetValue(PKEY_Device_FriendlyName, &value)) && value.vt == VT_LPWSTR)
                entry.name = utf8(value.pwszVal);
            PropVariantClear(&value);
            if (SUCCEEDED(properties->GetValue(PKEY_Device_ContainerId, &value)) && value.vt == VT_CLSID && value.puuid)
                entry.container = *value.puuid;
            PropVariantClear(&value);
            if (SUCCEEDED(properties->GetValue(PKEY_AudioEndpoint_FormFactor, &value)) && value.vt == VT_UI4)
                entry.speaker = value.ulVal == Speakers;
            PropVariantClear(&value);
        }
        list.push_back(std::move(entry));
    }
    auto main = std::find_if(list.begin(), list.end(), [&](const Endpoint &e) { return e.id == first; });
    if (main != list.end()) std::rotate(list.begin(), main, main + 1);
    return list;
}

uint32_t open_device(const std::wstring &id, Com<IAudioClient> &client, uint32_t *channels = nullptr) {
    Com<IMMDevice> device;
    check(enumerator()->GetDevice(id.c_str(), device.put()), "find audio endpoint");
    const HRESULT activated = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void **>(client.put()));
    if (activated == E_ACCESSDENIED)
        throw std::runtime_error("microphone access denied; allow it in Settings > Privacy & security > Microphone");
    check(activated, "open audio device");
    WAVEFORMATEX *mix = nullptr;
    check(client->GetMixFormat(&mix), "read device format");
    const uint32_t rate = mix->nSamplesPerSec;
    if (channels) *channels = std::min<uint32_t>(2, mix->nChannels);
    CoTaskMemFree(mix);
    return rate;
}

uint32_t open_default(EDataFlow flow, Com<IAudioClient> &client, std::wstring *id = nullptr, uint32_t *channels = nullptr) {
    Com<IMMDevice> device;
    check(enumerator()->GetDefaultAudioEndpoint(flow, eConsole, device.put()), "find default audio device");
    const auto selected = endpoint_id(device.p);
    if (id) *id = selected;
    return open_device(selected, client, channels);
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

// One running capture: microphone or system audio. Several run
// at once, each feeding its own engine slot from its own thread.
struct Capture {
    int slot = -1;
    uint32_t rate = 0, channels = 2;
    std::wstring id;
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
                if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
                    if (frames > silence.size() / 2) { capture->ReleaseBuffer(frames); continue; }
                    in = silence.data();
                }
                if (!(flags & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR)) ba_engine_capture(slot, in, frames, qpc * 100);
                capture->ReleaseBuffer(frames);
            }
        }
        if (task) AvRevertMmThreadCharacteristics(task);
        CoUninitialize();
    }
};

struct Playback {
    unsigned group_ = 0;
    uint32_t channels = 2;
    std::wstring id;
    Com<IAudioClient> output_;
    Com<IAudioRenderClient> render_;
    Com<IAudioClock> clock_;
    HANDLE output_ready_ = nullptr;
    uint32_t output_rate_ = 0, output_frames_ = 0;
    std::atomic<bool> output_running_{false};
    std::thread output_thread_;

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
                const uint64_t host = at + uint64_t(std::max(0.0, ahead) * 1e9 / output_rate_);
                if (group_) ba_engine_render_output(group_, out + size_t(done) * 2, n, host);
                else ba_engine_render(out + size_t(done) * 2, n, host);
                done += n;
            }
            render_->ReleaseBuffer(room, 0);
            written += room;
        }
        if (task) AvRevertMmThreadCharacteristics(task);
        CoUninitialize();
    }

    ~Playback() { stop(); }
    uint32_t start(const std::wstring &selected = {}, unsigned group = 0, bool measurement = false) {
        group_ = group;
        try {
            if (selected.empty()) output_rate_ = open_default(eRender, output_, &id, &channels);
            else { id = selected; output_rate_ = open_device(id, output_, &channels); }
            if (measurement) output_rate_ = 48000;  // WASAPI converts the endpoint's native format.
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
            stop();
            throw;
        }
        output_running_ = true;
        output_thread_ = std::thread([this] { render_loop(); });
        return output_rate_;
    }

    void stop() {
        if (output_running_.exchange(false) && output_thread_.joinable()) output_thread_.join();
        if (output_) output_->Stop();
        clock_.reset(), render_.reset(), output_.reset();
        if (output_ready_) CloseHandle(output_ready_), output_ready_ = nullptr;
    }

};

class WindowsShell final : public ba::Shell {
    Playback output_;
    std::vector<std::unique_ptr<Playback>> extras_;
    std::vector<Endpoint> outputs_, inputs_;
    ba::json issues_ = ba::json::array();
    std::map<int, std::unique_ptr<Capture>> captures_;

    static void start_microphone(Capture &c, const std::wstring &id = {}) {
        if (id.empty()) c.rate = open_default(eCapture, c.client, &c.id, &c.channels);
        else { c.id = id; c.rate = open_device(id, c.client, &c.channels); }
        if (c.slot <= ba::MeasurementSlot) c.rate = 48000;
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

   public:
    WindowsShell() { check(CoInitializeEx(nullptr, COINIT_MULTITHREADED), "initialize COM"); }
    ~WindowsShell() override {
        stop_extra_outputs();
        stop_output();
        captures_.clear();
        enumerator().reset();
        CoUninitialize();
    }

    uint32_t start_output() override {
        const bool measurement = captures_.count(ba::MeasurementSlot) != 0;
        try { return output_.start({}, 0, measurement); }
        catch (const std::exception &error) {
            if (!measurement) throw;
            issues_.push_back({{"name", "Default output"}, {"kind", "output"}, {"error", error.what()}});
        }
        const auto failed = output_.id;
        for (const auto &candidate : endpoints(eRender)) {
            if (candidate.id == failed) continue;
            try { return output_.start(candidate.id, 0, true); }
            catch (const std::exception &error) {
                issues_.push_back({{"name", candidate.name}, {"kind", "output"}, {"error", error.what()}});
            }
        }
        throw std::runtime_error("no audio output could be opened for calibration");
    }
    void stop_output() override { output_.stop(); }
    uint32_t device_channels(bool input) const override { return input ? capture_channels(ba::MeasurementSlot) : output_.channels; }
    uint32_t capture_channels(int slot) const override {
        const auto found = captures_.find(slot);
        return found == captures_.end() ? 0 : found->second->channels;
    }
    std::vector<std::string> inputs() override {
        auto main = captures_.find(ba::MeasurementSlot);
        inputs_ = endpoints(eCapture, main == captures_.end() ? std::wstring{} : main->second->id);
        std::vector<std::string> names;
        for (const auto &input : inputs_) names.push_back(input.name);
        return names;
    }
    uint32_t start_extra_capture(size_t index, int slot) override {
        if (index >= inputs_.size()) return 0;
        try {
            auto capture = std::make_unique<Capture>();
            capture->slot = slot;
            start_microphone(*capture, inputs_[index].id);
            const uint32_t rate = capture->rate;
            if (rate != 44100 && rate != 48000) throw std::runtime_error("unsupported measurement sample rate");
            captures_[slot] = std::move(capture);
            return rate;
        } catch (const std::exception &error) {
            issues_.push_back({{"name", inputs_[index].name}, {"kind", "input"}, {"error", error.what()}});
            return 0;
        }
    }
    std::vector<Output> outputs() override {
        outputs_ = endpoints(eRender, output_.id);
        std::vector<Output> list;
        for (const auto &output : outputs_) {
            uint32_t channels = 2;
            try {
                Com<IAudioClient> probe;
                open_device(output.id, probe, &channels);
            } catch (const std::exception &) {
                // Still attempt opening it below, and retain the actual error.
            }
            const bool onboard = output.speaker && !inputs_.empty() &&
                !IsEqualGUID(output.container, GUID_NULL) && IsEqualGUID(output.container, inputs_[0].container);
            list.push_back({output.name, channels, onboard});
        }
        return list;
    }
    uint32_t start_extra_output(size_t index, unsigned group) override {
        if (index >= outputs_.size()) return 0;
        try {
            auto output = std::make_unique<Playback>();
            const uint32_t rate = output->start(outputs_[index].id, group, true);
            if (rate != 44100 && rate != 48000) throw std::runtime_error("unsupported measurement sample rate");
            extras_.push_back(std::move(output));
            return rate;
        } catch (const std::exception &error) {
            issues_.push_back({{"name", outputs_[index].name}, {"kind", "output"}, {"error", error.what()}});
            return 0;
        }
    }
    void stop_extra_outputs() override { extras_.clear(); }
    ba::json measurement_issues() const override { return issues_; }

    uint32_t start_capture(int slot, const std::string &source) override {
        auto c = std::make_unique<Capture>();
        c->slot = slot;
        if (source == "system") start_system(*c);
        else if (source == "mic") {
            if (slot == ba::MeasurementSlot) issues_ = ba::json::array();
            try { start_microphone(*c); }
            catch (const std::exception &error) {
                if (slot != ba::MeasurementSlot) throw;
                issues_.push_back({{"name", "Default microphone"}, {"kind", "input"}, {"error", error.what()}});
                const auto failed = c->id;
                c.reset();
                for (const auto &candidate : endpoints(eCapture)) {
                    if (candidate.id == failed) continue;
                    try {
                        auto alternative = std::make_unique<Capture>();
                        alternative->slot = slot;
                        start_microphone(*alternative, candidate.id);
                        c = std::move(alternative);
                        break;
                    } catch (const std::exception &why) {
                        issues_.push_back({{"name", candidate.name}, {"kind", "input"}, {"error", why.what()}});
                    }
                }
                if (!c) throw std::runtime_error("no microphone could be opened for calibration");
            }
        }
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
