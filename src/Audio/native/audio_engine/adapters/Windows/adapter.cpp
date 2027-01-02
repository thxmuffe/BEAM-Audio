// Windows adapter: WASAPI shared mode. Normal audio uses the chosen output, or the default endpoints;
// Session calibration enumerates all active outputs and microphones. Each
// endpoint retains its own sample clock and QPC timestamps. A failed extra
// endpoint is reported by name without preventing attempts on the others.
// Owns OS audio only; the engine owns the samples. Test signals come from the
// synth (src/Audio/native/synth), not from here.
//
// Every stream is opened as interleaved stereo float32 at the device's own rate
// (system audio: 48 kHz); WASAPI converts the channel layout. Callbacks hand the
// engine the host time of the first frame at the speaker (output) or at capture
// (input), on the QPC clock that ba::host_now_ns() reads.
//
// System loopback excludes the shared per-logon-session host process tree, so
// playback from every local Beam engine is omitted from capture.
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
// clang-format off
#include <audioclient.h>
#include <avrt.h>
#include <endpointvolume.h>
#include <mmdeviceapi.h>
#include <audioclientactivationparams.h>
#include <functiondiscoverykeys_devpkey.h>
// clang-format on

#include <algorithm>
#include <atomic>
#include <cwchar>
#include <cstdlib>
#include <iterator>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "../../engine/engine.h"
#include "../shared/host_clock.h"
#include "output_route.h"
#include "volume_watch.h"

namespace {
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

class ProcessLoopbackActivation final : public IActivateAudioInterfaceCompletionHandler {
    std::atomic<ULONG> references_{1};
    HANDLE ready_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    HRESULT result_ = E_PENDING;
    Com<IUnknown> activated_;

  public:
    ProcessLoopbackActivation() {
        if (!ready_) throw std::runtime_error("Could not create the process-loopback activation event.");
    }
    ~ProcessLoopbackActivation() {
        if (ready_) CloseHandle(ready_);
    }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void **object) override {
        if (!object) return E_POINTER;
        *object = nullptr;
        if (IsEqualIID(id, __uuidof(IUnknown)) || IsEqualIID(id, __uuidof(IAgileObject)) ||
            IsEqualIID(id, __uuidof(IActivateAudioInterfaceCompletionHandler))) {
            *object = static_cast<IActivateAudioInterfaceCompletionHandler *>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG remaining = --references_;
        if (!remaining) delete this;
        return remaining;
    }
    HRESULT STDMETHODCALLTYPE ActivateCompleted(IActivateAudioInterfaceAsyncOperation *operation) override {
        HRESULT activation = E_FAIL;
        result_ = operation->GetActivateResult(&activation, activated_.put());
        if (SUCCEEDED(result_)) result_ = activation;
        SetEvent(ready_);
        return S_OK;
    }
    void wait(Com<IAudioClient> &client) {
        const DWORD waited = WaitForSingleObject(ready_, 15000);
        if (waited == WAIT_TIMEOUT) throw std::runtime_error("Timed out activating WASAPI process loopback.");
        if (waited != WAIT_OBJECT_0) check(HRESULT_FROM_WIN32(GetLastError()), "wait for WASAPI process loopback");
        check(result_, "activate WASAPI process loopback");
        if (!activated_) throw std::runtime_error("WASAPI process-loopback activation returned no audio client.");
        check(activated_->QueryInterface(__uuidof(IAudioClient), reinterpret_cast<void **>(client.put())),
              "open WASAPI process loopback");
    }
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

DWORD process_loopback_root() {
    wchar_t value[32]{};
    const DWORD length = GetEnvironmentVariableW(L"BA_WINDOWS_CAPTURE_ROOT_PID", value, DWORD(std::size(value)));
    if (!length) return GetCurrentProcessId();
    if (length >= std::size(value)) throw std::runtime_error("invalid Windows audio host process ID.");
    wchar_t *end = nullptr;
    const unsigned long pid = std::wcstoul(value, &end, 10);
    if (end == value || *end || !pid || pid > MAXDWORD)
        throw std::runtime_error("invalid Windows audio host process ID.");
    return DWORD(pid);
}

struct Endpoint {
    std::wstring id;
    std::string name;
    GUID container{};
    bool speaker = false, bluetooth = false, hdmi = false;
    int enhancements = -1;  // allowed on this endpoint: 1 or 0; -1: Windows does not say
    bool software = false;  // a driver without hardware: a virtual sound card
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

Endpoint describe(IMMDevice *device) {
    Endpoint entry;
    entry.id = endpoint_id(device);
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
            entry.speaker = value.ulVal == Speakers, entry.hdmi = value.ulVal == DigitalAudioDisplayDevice;
        PropVariantClear(&value);
        if (SUCCEEDED(properties->GetValue(PKEY_Device_EnumeratorName, &value)) && value.vt == VT_LPWSTR) {
            entry.bluetooth = std::wstring(value.pwszVal).find(L"BTH") == 0;
            entry.software = _wcsicmp(value.pwszVal, L"ROOT") == 0;
        }
        PropVariantClear(&value);
        if (SUCCEEDED(properties->GetValue(PKEY_AudioEndpoint_Disable_SysFx, &value)) && value.vt == VT_UI4)
            entry.enhancements = value.ulVal == ENDPOINT_SYSFX_ENABLED;
        PropVariantClear(&value);
    }
    return entry;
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
        list.push_back(describe(device.p));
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

// The endpoint's volume knob, after moving it when set is 0 to 1.
float knob(const std::wstring &id, float set = -1) {
    Com<IMMDevice> device;
    Com<IAudioEndpointVolume> endpoint;
    float volume = -1;
    BOOL muted = FALSE;
    if (FAILED(enumerator()->GetDevice(id.c_str(), device.put())) ||
        FAILED(device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr, reinterpret_cast<void **>(endpoint.put()))) ||
        FAILED(endpoint->GetMasterVolumeLevelScalar(&volume))) return -1;
    if (set >= 0 && SUCCEEDED(endpoint->SetMasterVolumeLevelScalar(set, nullptr))) {
        if (set > 0) endpoint->SetMute(FALSE, nullptr);
        endpoint->GetMasterVolumeLevelScalar(&volume);
    }
    return SUCCEEDED(endpoint->GetMute(&muted)) && muted ? 0.0f : volume;
}

// The effects Windows says are on for a running stream; null when it does not
// say: before Windows 11, or built with an SDK that lacks the interface.
ba::json active_effects(IAudioClient *client) {
#ifdef __IAudioEffectsManager_INTERFACE_DEFINED__
    Com<IAudioEffectsManager> manager;
    AUDIO_EFFECT *effects = nullptr;
    UINT32 count = 0;
    if (!client || FAILED(client->GetService(__uuidof(IAudioEffectsManager), reinterpret_cast<void **>(manager.put()))) ||
        FAILED(manager->GetAudioEffects(&effects, &count))) return nullptr;
    // ksmedia.h's AUDIO_EFFECT_TYPE_* differ in their first field only.
    static const std::map<unsigned long, const char *> names{
        {0x6f64adbe, "echo cancellation"}, {0x6f64adbf, "noise suppression"}, {0x6f64adc0, "automatic gain control"},
        {0x6f64adc1, "beamforming"}, {0x6f64adc2, "constant tone removal"}, {0x6f64adc3, "equalizer"},
        {0x6f64adc4, "loudness equalizer"}, {0x6f64adc5, "bass boost"}, {0x6f64adc6, "virtual surround"},
        {0x6f64adc7, "virtual headphones"}, {0x6f64adc9, "room correction"}, {0x6f64adca, "bass management"},
        {0x6f64adcb, "environmental effects"}, {0x6f64adcc, "speaker protection"}, {0x6f64adcd, "speaker compensation"},
        {0x6f64adce, "dynamic range compression"}, {0x6f64add0, "deep noise suppression"}};
    ba::json on = ba::json::array();
    for (UINT32 i = 0; i < count; ++i) {
        if (effects[i].state != AUDIO_EFFECT_STATE_ON) continue;
        const auto known = names.find(effects[i].id.Data1);
        wchar_t guid[40] = {};
        StringFromGUID2(effects[i].id, guid, 40);
        on.push_back(known == names.end() ? utf8(guid) : std::string(known->second));  // a driver's own: its ID
    }
    CoTaskMemFree(effects);
    return on;
#else
    (void)client;
    return nullptr;
#endif
}

uint32_t open_default(EDataFlow flow, Com<IAudioClient> &client, std::wstring *id = nullptr, uint32_t *channels = nullptr) {
    Com<IMMDevice> device;
    check(enumerator()->GetDefaultAudioEndpoint(flow, eConsole, device.put()), "find default audio device");
    const auto selected = endpoint_id(device.p);
    if (id) *id = selected;
    return open_device(selected, client, channels);
}

#include "system_audio_route.h"

// Tells Erlang when outputs come, go or the default moves; the control thread
// then looks for itself. Windows calls this on its own threads.
struct OutputWatch final : IMMNotificationClient {
    static HRESULT changed() { return ba::outputs_changed(), S_OK; }
    ULONG STDMETHODCALLTYPE AddRef() override { return 1; }  // lives as long as the adapter
    ULONG STDMETHODCALLTYPE Release() override { return 1; }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void **out) override {
        const bool known = IsEqualIID(id, __uuidof(IUnknown)) || IsEqualIID(id, __uuidof(IMMNotificationClient));
        *out = known ? this : nullptr;
        return known ? S_OK : E_NOINTERFACE;
    }
    HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow flow, ERole role, LPCWSTR) override {
        return flow == eRender && role == eConsole ? changed() : S_OK;
    }
    HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR, DWORD) override { return changed(); }
    HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override { return S_OK; }  // its state follows
    HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR) override { return changed(); }
    HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override { return S_OK; }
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
    std::unique_ptr<SystemAudioRoute> route;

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
    std::atomic<bool> output_running_{false}, failed_{false};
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
            if (FAILED(output_->GetCurrentPadding(&padding))) { failed_ = true; break; }
            const UINT32 room = output_frames_ - padding;
            if (!room) continue;
            BYTE *data = nullptr;
            if (FAILED(render_->GetBuffer(room, &data))) { failed_ = true; break; }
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
        if (failed_) OutputWatch::changed();  // unplugged, or its format changed
        if (task) AvRevertMmThreadCharacteristics(task);
        CoUninitialize();
    }

    ~Playback() { stop(); }
    bool running() const { return output_running_.load(); }
    uint32_t start(const std::wstring &selected = {}, unsigned group = 0, bool measurement = false) {
        group_ = group;
        failed_ = false;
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

class WindowsAdapter final : public ba::Adapter {
    Playback output_;
    std::vector<std::unique_ptr<Playback>> extras_;
    std::vector<Endpoint> outputs_, inputs_;
    ba::json issues_ = ba::json::array();
    std::map<int, std::unique_ptr<Capture>> captures_;
    OutputWatch watch_;
    VolumeWatch volume_watch_;
    std::wstring chosen_;  // an endpoint ID, or empty: the default output
    bool rerouting_ = false;

    // The person's default: on air the cable took its place, so the replaced one.
    static std::wstring system_output(const std::vector<Endpoint> &list) {
        return !list.empty() && !virtual_cable(list.front()) ? list.front().id : SharedRouteOutput::read();
    }
    // The endpoint to play on. Never the virtual cable: its audio is recaptured.
    std::wstring target() {
        const auto list = endpoints(eRender);
        const auto usable = [&](const std::wstring &id) {
            return std::any_of(list.begin(), list.end(), [&](const Endpoint &e) { return e.id == id && !virtual_cable(e); });
        };
        if (usable(chosen_)) return chosen_;
        if (const auto system = system_output(list); usable(system)) return system;
        for (const auto &e : list) if (!virtual_cable(e)) return e.id;
        throw std::runtime_error("No physical speakers or headphones are available.");
    }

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

    void start_system(Capture &c) {
        const char *configured_mode = std::getenv("BA_WINDOWS_SYSTEM_CAPTURE");
        const std::string mode = configured_mode ? configured_mode : "process";
        if (mode == "process") {
            AUDIOCLIENT_ACTIVATION_PARAMS parameters{};
            parameters.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
            parameters.ProcessLoopbackParams.TargetProcessId = process_loopback_root();
            parameters.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE;
            PROPVARIANT activation{};
            activation.vt = VT_BLOB;
            activation.blob.cbSize = sizeof(parameters);
            activation.blob.pBlobData = reinterpret_cast<BYTE *>(&parameters);

            Com<ProcessLoopbackActivation> completion;
            completion.p = new ProcessLoopbackActivation();
            Com<IActivateAudioInterfaceAsyncOperation> operation;
            check(ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, __uuidof(IAudioClient), &activation,
                                              completion.p, operation.put()),
                  "request WASAPI process-loopback capture");
            completion->wait(c.client);
            c.id = L"WASAPI process loopback";
            c.rate = 48000;
        } else if (mode == "cable") {
            const auto preferred = output_.running() ? output_.id : target();
            c.route = std::make_unique<SystemAudioRoute>();
            c.route->start(preferred);
            c.id = c.route->capture;
            c.rate = open_device(c.id, c.client);
        } else {
            throw std::runtime_error("BA_WINDOWS_SYSTEM_CAPTURE must be 'process' or 'cable'.");
        }
        const WAVEFORMATEX f = stereo_float(c.rate);
        check(c.client->Initialize(AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK | ConvertFlags,
            BufferDuration, 0, &f, nullptr), "start system audio capture");
        c.start_client();
    }

   public:
    WindowsAdapter() {
        check(CoInitializeEx(nullptr, COINIT_MULTITHREADED), "initialize COM");
        check(enumerator()->RegisterEndpointNotificationCallback(&watch_), "watch audio outputs");
    }
    ~WindowsAdapter() override {
        enumerator()->UnregisterEndpointNotificationCallback(&watch_);
        stop_extra_outputs();
        stop_output();
        captures_.clear();
        enumerator().reset();
        CoUninitialize();
    }

    void choose_output(const std::string &id) override {
        chosen_ = id.empty() ? std::wstring{} : wide(id);
        // The person chose another default while on air: the source now plays
        // there, past the cable. Replace the capture, which routes it again.
        const auto list = endpoints(eRender);
        const bool routed = std::any_of(captures_.begin(), captures_.end(), [](const auto &c) { return bool(c.second->route); });
        if (routed && !rerouting_ && !list.empty() && !virtual_cable(list.front())) {
            rerouting_ = true;
            ba::capture_output_changed();
        }
    }
    std::string default_output() override { return utf8(system_output(endpoints(eRender)).c_str()); }
    bool output_moved() override { return output_.failed_ || target() != output_.id; }

    uint32_t start_output() override {
        const bool measurement = captures_.count(ba::MeasurementSlot) != 0;
        const auto physical = target();
        try { return output_.start(physical, 0, measurement); }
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
    bool calibration_hardware() override { return !inputs().empty() && !outputs().empty(); }
    std::vector<std::string> inputs() override {
        auto main = captures_.find(ba::MeasurementSlot);
        inputs_ = endpoints(eCapture, main == captures_.end() ? std::wstring{} : main->second->id);
        inputs_.erase(std::remove_if(inputs_.begin(), inputs_.end(), virtual_cable), inputs_.end());
        std::vector<std::string> names;
        for (const auto &input : inputs_) names.push_back(input.name);
        return names;
    }
    std::vector<Input> microphones() override {
        std::vector<Input> list;
        inputs();
        for (const auto &input : inputs_) {
            uint32_t channels = 1;
            try {
                Com<IAudioClient> probe;
                open_device(input.id, probe, &channels);
            } catch (const std::exception &) {
                // Listed all the same: access may be denied.
            }
            list.push_back({input.name, channels, utf8(input.id.c_str())});
        }
        return list;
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
        outputs_ = endpoints(eRender, target());
        outputs_.erase(std::remove_if(outputs_.begin(), outputs_.end(), virtual_cable), outputs_.end());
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
            list.push_back({output.name, channels, onboard, output.bluetooth, knob(output.id), utf8(output.id.c_str()), output.hdmi});
        }
        return list;
    }
    float set_output_volume(float volume) override {
        for (const auto &output : endpoints(eRender, output_.id))
            if (!virtual_cable(output)) return knob(output.id, volume);
        return -1;
    }
    OutputKnob output_knob() override {
        Com<IMMDevice> device;
        Com<IAudioEndpointVolume> endpoint;
        OutputKnob now;
        BOOL muted = FALSE;
        float db = 0;
        if (output_.id.empty() || FAILED(enumerator()->GetDevice(output_.id.c_str(), device.put())) ||
            FAILED(device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr, reinterpret_cast<void **>(endpoint.put()))) ||
            FAILED(endpoint->GetMasterVolumeLevelScalar(&now.volume))) return {};
        now.muted = SUCCEEDED(endpoint->GetMute(&muted)) && muted;
        if (SUCCEEDED(endpoint->GetMasterVolumeLevel(&db))) now.gain_db = db;
        return now;
    }
    ba::json output_details() override {
        Com<IMMDevice> device;
        if (output_.id.empty() || FAILED(enumerator()->GetDevice(output_.id.c_str(), device.put()))) return nullptr;
        const Endpoint now = describe(device.p);
        ba::json details = {{"name", now.name},
                            {"kind", now.software || virtual_cable(now) ? "virtual" : now.bluetooth ? "bluetooth" : now.hdmi ? "hdmi" : now.speaker ? "speakers" : "other"}};
        if (now.enhancements >= 0) details["enhancements"] = now.enhancements;
        if (auto effects = active_effects(output_.output_.p); !effects.is_null()) details["effects"] = std::move(effects);
        return details;
    }
    float endpoint_peak() override {
        Com<IMMDevice> device;
        Com<IAudioMeterInformation> meter;
        float peak = -1;
        if (output_.id.empty() || FAILED(enumerator()->GetDevice(output_.id.c_str(), device.put())) ||
            FAILED(device->Activate(__uuidof(IAudioMeterInformation), CLSCTX_ALL, nullptr, reinterpret_cast<void **>(meter.put()))) ||
            FAILED(meter->GetPeakValue(&peak))) return -1;
        return peak;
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

    uint32_t start_capture(int slot, ba::CaptureSource source) override {
        auto c = std::make_unique<Capture>();
        c->slot = slot;
        if (source == ba::CaptureSource::system) start_system(*c);
        else if (source == ba::CaptureSource::mic) {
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
        else throw std::runtime_error("unsupported capture source local");
        const uint32_t rate = c->rate;
        captures_[slot] = std::move(c);
        return rate;
    }

    void stop_capture(int slot) override {
        captures_.erase(slot);
        rerouting_ = false;
    }
};
}  // namespace

uint64_t ba::host_now_ns() { return platform_now_ns(); }

int main(int argc, const char **argv) {
    if (argc == 2 && std::string(argv[1]) == "--system-audio-route") return route_guardian();
    if (argc == 3 && std::string(argv[1]) == "--system-audio-route") return route_guardian(argv[2]);
    // Windows slows a process whose window is not in front and coarsens its
    // timers, which breaks up sound: opt out of both. An older Windows refuses
    // a setting it does not know, so each is set on its own.
    for (const ULONG setting : {ULONG(PROCESS_POWER_THROTTLING_EXECUTION_SPEED), ULONG(0x4) /* IGNORE_TIMER_RESOLUTION */}) {
        PROCESS_POWER_THROTTLING_STATE full{PROCESS_POWER_THROTTLING_CURRENT_VERSION, setting, 0};
        SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, &full, sizeof full);
    }
    WindowsAdapter adapter;
    return ba::run(adapter, argc, argv);
}
