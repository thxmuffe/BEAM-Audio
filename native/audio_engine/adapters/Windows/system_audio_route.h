// Included inside adapter.cpp's Windows namespace. A separate copy of the
// executable owns the route and restores it when the engine's pipe closes,
// including engine crashes. It breaks out of the app's kill-on-close job.
struct RouteOutput {
    LONG length;
    wchar_t id[1024];
};
constexpr const wchar_t *RouteOutputName = L"Local\\BEAMAudio.SystemAudioOutput";
struct SharedRouteOutput {
    HANDLE mapping = nullptr;
    explicit SharedRouteOutput(const std::wstring &id) {
        if (id.size() >= 1024) throw std::runtime_error("Audio output identifier is too long.");
        mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0, sizeof(RouteOutput), RouteOutputName);
        auto *data = mapping ? static_cast<RouteOutput *>(MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(RouteOutput))) : nullptr;
        if (!data) {
            if (mapping) CloseHandle(mapping);
            mapping = nullptr;
            throw std::runtime_error("Could not share the physical audio output.");
        }
        InterlockedExchange(&data->length, 0);
        std::copy(id.begin(), id.end(), data->id);
        data->id[id.size()] = 0;
        InterlockedExchange(&data->length, LONG(id.size()));
        UnmapViewOfFile(data);
    }
    ~SharedRouteOutput() { if (mapping) CloseHandle(mapping); }
    static std::wstring read() {
        HANDLE file = OpenFileMappingW(FILE_MAP_READ, FALSE, RouteOutputName);
        if (!file) return {};
        auto *data = static_cast<const RouteOutput *>(MapViewOfFile(file, FILE_MAP_READ, 0, 0, sizeof(RouteOutput)));
        std::wstring id;
        if (data) {
            const LONG n = data->length;
            MemoryBarrier();
            if (n > 0 && n < 1024) id.assign(data->id, n);
            UnmapViewOfFile(data);
        }
        CloseHandle(file);
        return id;
    }
};

struct DeviceShareMode;
struct __declspec(uuid("F8679F50-850A-41CF-9C72-430F290290C8")) AudioPolicy : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE GetMixFormat(PCWSTR, WAVEFORMATEX **) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat(PCWSTR, INT, WAVEFORMATEX **) = 0;
    virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat(PCWSTR) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat(PCWSTR, WAVEFORMATEX *, WAVEFORMATEX *) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod(PCWSTR, INT, PINT64, PINT64) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod(PCWSTR, PINT64) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetShareMode(PCWSTR, DeviceShareMode *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetShareMode(PCWSTR, DeviceShareMode *) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetPropertyValue(PCWSTR, const PROPERTYKEY &, PROPVARIANT *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetPropertyValue(PCWSTR, const PROPERTYKEY &, PROPVARIANT *) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR, ERole) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetEndpointVisibility(PCWSTR, INT) = 0;
};
class __declspec(uuid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")) AudioPolicyClient;

bool cable(const Endpoint &e) {
    return e.name.find("CABLE Input") == 0 && e.name.find("VB-Audio") != std::string::npos;
}
bool virtual_cable(const Endpoint &e) {
    return e.name.find("CABLE ") == 0 && e.name.find("VB-Audio") != std::string::npos;
}
std::wstring wide(const std::string &s) {
    const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), int(s.size()), nullptr, 0);
    if (!n) throw std::runtime_error("invalid audio endpoint name");
    std::wstring out(n, L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), int(s.size()), out.data(), n);
    return out;
}

std::string decode_route_hint(const char *encoded) {
    if (!encoded) return {};
    const std::string value(encoded);
    if (value.size() % 2) throw std::runtime_error("Invalid preferred audio output.");
    const auto digit = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    std::string decoded;
    decoded.reserve(value.size() / 2);
    for (size_t i = 0; i < value.size(); i += 2) {
        const int high = digit(value[i]), low = digit(value[i + 1]);
        if (high < 0 || low < 0) throw std::runtime_error("Invalid preferred audio output.");
        decoded.push_back(char((high << 4) | low));
    }
    return decoded;
}

std::string encode_route_hint(const std::wstring &output) {
    constexpr char digits[] = "0123456789abcdef";
    const auto value = utf8(output.c_str());
    std::string encoded;
    encoded.reserve(value.size() * 2);
    for (unsigned char byte : value) {
        encoded.push_back(digits[byte >> 4]);
        encoded.push_back(digits[byte & 0x0f]);
    }
    return encoded;
}

int route_guardian(const char *preferred_hex = nullptr) {
    check(CoInitializeEx(nullptr, COINIT_MULTITHREADED), "initialize audio routing");
    HANDLE mutex = CreateMutexW(nullptr, FALSE, L"Local\\BEAMAudio.SystemAudioRoute");
    const DWORD locked = mutex ? WaitForSingleObject(mutex, 0) : WAIT_FAILED;
    auto report = [](const ba::json &value) {
        const auto text = value.dump();
        const DWORD size = DWORD(text.size());
        DWORD written = 0;
        return WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), &size, sizeof(size), &written, nullptr) && written == sizeof(size) &&
            WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), text.data(), size, &written, nullptr) && written == size;
    };
    int result = 1;
    try {
        if (locked != WAIT_OBJECT_0 && locked != WAIT_ABANDONED)
            throw std::runtime_error("Another Device on this Windows session is already sharing system audio.");
        const auto list = endpoints(eRender);
        const auto target = std::find_if(list.begin(), list.end(), cable);
        if (target == list.end())
            throw std::runtime_error("Install VB-Audio VB-CABLE from https://vb-audio.com/Cable/ and restart Windows before going ON AIR.");
        Com<IMMDevice> original;
        check(enumerator()->GetDefaultAudioEndpoint(eRender, eConsole, original.put()), "find physical playback output");
        std::vector<std::string> physical_ids;
        for (const auto &e : list) if (!virtual_cable(e)) physical_ids.push_back(utf8(e.id.c_str()));
        const auto preferred = decode_route_hint(preferred_hex);
        const auto physical = wide(ba::physical_output(utf8(endpoint_id(original.p).c_str()), physical_ids, preferred));
        SharedRouteOutput shared(physical);
        Com<AudioPolicy> policy;
        // Windows exposes no documented default-output setter. Keep the
        // established IPolicyConfig ABI isolated to this short-lived helper.
        check(CoCreateInstance(__uuidof(AudioPolicyClient), nullptr, CLSCTX_ALL, __uuidof(AudioPolicy),
            reinterpret_cast<void **>(policy.put())), "open Windows audio routing");
        // Installation or forced termination may have left the virtual sink
        // selected. Normalize those roles first so OFF AIR restores speakers.
        for (unsigned role = 0; role < 3; ++role) {
            Com<IMMDevice> device;
            check(enumerator()->GetDefaultAudioEndpoint(eRender, ERole(role), device.put()), "read default audio output");
            const auto id = endpoint_id(device.p);
            for (const auto &e : list) if (e.id == id && virtual_cable(e))
                check(policy->SetDefaultEndpoint(physical.c_str(), ERole(role)), "restore physical audio output");
        }
        ba::OutputRoute route(utf8(target->id.c_str()), [](unsigned role) {
            Com<IMMDevice> device;
            check(enumerator()->GetDefaultAudioEndpoint(eRender, ERole(role), device.put()), "read default audio output");
            return utf8(endpoint_id(device.p).c_str());
        }, [&](unsigned role, const std::string &id) {
            check(policy->SetDefaultEndpoint(wide(id).c_str(), ERole(role)), "route default audio output");
        });
        if (report({{"ok", true}, {"output", utf8(physical.c_str())}, {"capture", utf8(target->id.c_str())}})) {
            char byte;
            DWORD read = 0;
            // No commands: only the owning engine's pipe lifetime matters.
            while (ReadFile(GetStdHandle(STD_INPUT_HANDLE), &byte, 1, &read, nullptr) && read) {}
        }
        for (unsigned retry = 0; retry < 5 && !route.restore(); ++retry) Sleep(100);
        result = 0;
    } catch (const std::exception &error) { report({{"ok", false}, {"error", error.what()}}); }
    if (mutex) {
        if (locked == WAIT_OBJECT_0 || locked == WAIT_ABANDONED) ReleaseMutex(mutex);
        CloseHandle(mutex);
    }
    enumerator().reset();
    CoUninitialize();
    return result;
}

class SystemAudioRoute {
    HANDLE life_ = nullptr, process_ = nullptr;
  public:
    std::wstring output, capture;
    ~SystemAudioRoute() {
        if (life_) CloseHandle(life_);
        if (process_) { WaitForSingleObject(process_, 5000); CloseHandle(process_); }
    }
    void start(const std::wstring &preferred) {
        SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
        HANDLE child_in = nullptr, child_out = nullptr, reply = nullptr;
        STARTUPINFOEXW si{};
        si.StartupInfo.cb = sizeof(si);
        PROCESS_INFORMATION pi{};
        bool attributes = false;
        try {
            if (!CreatePipe(&child_in, &life_, &sa, 0) || !CreatePipe(&reply, &child_out, &sa, 32768))
                throw std::runtime_error("Could not create the system audio routing helper.");
            SetHandleInformation(life_, HANDLE_FLAG_INHERIT, 0);
            SetHandleInformation(reply, HANDLE_FLAG_INHERIT, 0);
            SIZE_T bytes = 0;
            InitializeProcThreadAttributeList(nullptr, 1, 0, &bytes);
            si.lpAttributeList = static_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(HeapAlloc(GetProcessHeap(), 0, bytes));
            if (!si.lpAttributeList || !InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &bytes))
                throw std::runtime_error("Could not initialize the system audio routing helper.");
            attributes = true;
            HANDLE inherited[] = {child_in, child_out};
            if (!UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherited, sizeof(inherited), nullptr, nullptr))
                throw std::runtime_error("Could not isolate the system audio routing helper.");
            si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
            si.StartupInfo.hStdInput = child_in;
            si.StartupInfo.hStdOutput = si.StartupInfo.hStdError = child_out;
            wchar_t path[32768];
            const DWORD n = GetModuleFileNameW(nullptr, path, 32768);
            if (!n || n >= 32768) throw std::runtime_error("Could not locate the audio engine.");
            std::wstring command = L"\"" + std::wstring(path) + L"\" --system-audio-route " + wide(encode_route_hint(preferred));
            if (!CreateProcessW(path, command.data(), nullptr, nullptr, TRUE,
                CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT | CREATE_BREAKAWAY_FROM_JOB,
                nullptr, nullptr, &si.StartupInfo, &pi))
                throw std::runtime_error("Could not start the audio route recovery helper. Rebuild and restart AVOIN.");
            process_ = pi.hProcess;
            CloseHandle(pi.hThread);
            CloseHandle(child_in); child_in = nullptr;
            CloseHandle(child_out); child_out = nullptr;
            const ULONGLONG deadline = GetTickCount64() + 10000;
            auto read = [&](void *out, DWORD count) {
                DWORD available = 0, got = 0;
                do {
                    if (!PeekNamedPipe(reply, nullptr, 0, nullptr, &available, nullptr))
                        throw std::runtime_error("System audio routing helper stopped.");
                    if (available >= count) break;
                    if (GetTickCount64() >= deadline) throw std::runtime_error("System audio routing timed out.");
                    Sleep(10);
                } while (true);
                if (!ReadFile(reply, out, count, &got, nullptr) || got != count)
                    throw std::runtime_error("Could not read the system audio route.");
            };
            DWORD length = 0;
            read(&length, sizeof(length));
            if (!length || length > 16384) throw std::runtime_error("Invalid system audio route.");
            std::string text(length, '\0');
            read(text.data(), length);
            const auto response = ba::json::parse(text);
            if (!response.at("ok").get<bool>()) throw std::runtime_error(response.at("error").get<std::string>());
            output = wide(response.at("output").get<std::string>()), capture = wide(response.at("capture").get<std::string>());
        } catch (...) {
            if (child_in) CloseHandle(child_in);
            if (child_out) CloseHandle(child_out);
            if (reply) CloseHandle(reply);
            if (attributes) DeleteProcThreadAttributeList(si.lpAttributeList);
            if (si.lpAttributeList) HeapFree(GetProcessHeap(), 0, si.lpAttributeList);
            throw;
        }
        if (reply) CloseHandle(reply);
        if (attributes) DeleteProcThreadAttributeList(si.lpAttributeList);
        if (si.lpAttributeList) HeapFree(GetProcessHeap(), 0, si.lpAttributeList);
    }
};
