#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>
#include <sddl.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cwchar>
#include <iterator>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <thread>

namespace {
constexpr wchar_t MutexName[] = L"Local\\BEAMAudio.EngineTreeHost.Mutex.v2";
constexpr wchar_t MappingName[] = L"Local\\BEAMAudio.EngineTreeHost.Mapping.v2";
constexpr DWORD HostIdleMs = 5000;
constexpr DWORD HostStartupMs = 10000;
constexpr DWORD LaunchMagic = 0x42414C31;
constexpr DWORD MaxStringChars = 32767;
constexpr wchar_t PipePrefix[] = L"\\\\.\\pipe\\BEAMAudio.EngineTreeHost.v2.";
volatile LONG ActiveClients = 0;

struct HostState {
    volatile LONG pid;
};

struct LaunchRequest {
    DWORD magic;
    DWORD executable_chars;
    DWORD command_chars;
    DWORD directory_chars;
    DWORD environment_chars;
    ULONG_PTR standard_handles[3];
};

struct LaunchResponse {
    DWORD kind;
    DWORD value;
};

struct WindowsError : std::runtime_error {
    DWORD code;
    WindowsError(const char *operation, DWORD value)
        : std::runtime_error(std::string(operation) + " (Windows error " + std::to_string(value) + ")"), code(value) {}
};

WindowsError failure(const char *operation, DWORD code = GetLastError()) {
    return WindowsError(operation, code);
}

struct ScopedHandle {
    HANDLE value = nullptr;
    explicit ScopedHandle(HANDLE handle = nullptr) : value(handle) {}
    ScopedHandle(const ScopedHandle &) = delete;
    ScopedHandle &operator=(const ScopedHandle &) = delete;
    ~ScopedHandle() {
        if (value) CloseHandle(value);
    }
    HANDLE release() {
        return std::exchange(value, nullptr);
    }
};

std::wstring pipe_name() {
    DWORD session = 0;
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &session)) throw failure("identify the Windows audio session");
    return PipePrefix + std::to_wstring(session);
}

struct PipeSecurity {
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    SECURITY_ATTRIBUTES attributes{};
    PipeSecurity() {
        ScopedHandle token;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.value))
            throw failure("read the Windows audio host identity");
        DWORD bytes = 0;
        GetTokenInformation(token.value, TokenUser, nullptr, 0, &bytes);
        if (GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
            throw failure("read the Windows audio host identity");
        }
        std::vector<unsigned char> buffer(bytes);
        if (!GetTokenInformation(token.value, TokenUser, buffer.data(), bytes, &bytes))
            throw failure("read the Windows audio host identity");
        LPWSTR sid = nullptr;
        if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER *>(buffer.data())->User.Sid, &sid))
            throw failure("format the Windows audio host identity");
        const std::wstring sddl = L"D:P(A;;GA;;;" + std::wstring(sid) + L")";
        LocalFree(sid);
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.c_str(), SDDL_REVISION_1, &descriptor, nullptr))
            throw failure("secure the Windows audio host pipe");
        attributes.nLength = sizeof(attributes);
        attributes.lpSecurityDescriptor = descriptor;
    }
    PipeSecurity(const PipeSecurity &) = delete;
    PipeSecurity &operator=(const PipeSecurity &) = delete;
    ~PipeSecurity() {
        if (descriptor) LocalFree(descriptor);
    }
};

bool read_all(HANDLE handle, void *buffer, size_t bytes) {
    auto *data = static_cast<unsigned char *>(buffer);
    while (bytes) {
        DWORD count = 0;
        const DWORD request = DWORD(std::min<size_t>(bytes, MAXDWORD));
        if (!ReadFile(handle, data, request, &count, nullptr) || !count) return false;
        data += count;
        bytes -= count;
    }
    return true;
}

bool write_all(HANDLE handle, const void *buffer, size_t bytes) {
    auto *data = static_cast<const unsigned char *>(buffer);
    while (bytes) {
        DWORD count = 0;
        const DWORD request = DWORD(std::min<size_t>(bytes, MAXDWORD));
        if (!WriteFile(handle, data, request, &count, nullptr) || !count) return false;
        data += count;
        bytes -= count;
    }
    return true;
}

std::wstring module_path() {
    std::vector<wchar_t> path(32768);
    const DWORD n = GetModuleFileNameW(nullptr, path.data(), DWORD(path.size()));
    if (!n || n >= path.size()) throw failure("locate the Windows audio host");
    return std::wstring(path.data(), n);
}

std::wstring quote(const std::wstring &arg) {
    std::wstring out(1, L'"');
    size_t slashes = 0;
    for (wchar_t c : arg) {
        if (c == L'\\') {
            ++slashes;
        } else if (c == L'"') {
            out.append(slashes * 2 + 1, L'\\');
            out.push_back(c);
            slashes = 0;
        } else {
            out.append(slashes, L'\\');
            slashes = 0;
            out.push_back(c);
        }
    }
    out.append(slashes * 2, L'\\');
    out.push_back(L'"');
    return out;
}

struct Mapping {
    HANDLE file = nullptr;
    HostState *state = nullptr;
    Mapping() = default;
    Mapping(const Mapping &) = delete;
    Mapping &operator=(const Mapping &) = delete;
    Mapping(Mapping &&other) noexcept : file(std::exchange(other.file, nullptr)),
                                       state(std::exchange(other.state, nullptr)) {}
    Mapping &operator=(Mapping &&) = delete;
    ~Mapping() {
        if (state) UnmapViewOfFile(state);
        if (file) CloseHandle(file);
    }
};

Mapping open_mapping(DWORD access) {
    Mapping result;
    result.file = OpenFileMappingW(access, FALSE, MappingName);
    if (!result.file) {
        if (GetLastError() == ERROR_FILE_NOT_FOUND) return result;
        throw failure("open the Windows audio host state");
    }
    result.state = static_cast<HostState *>(MapViewOfFile(result.file, access, 0, 0, sizeof(HostState)));
    if (!result.state) throw failure("read the Windows audio host state");
    return result;
}

DWORD mapped_pid() {
    auto map = open_mapping(FILE_MAP_READ | FILE_MAP_WRITE);
    return map.state ? DWORD(InterlockedCompareExchange(&map.state->pid, 0, 0)) : 0;
}

bool process_alive(DWORD pid) {
    if (!pid) return false;
    HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, pid);
    if (!process) {
        if (GetLastError() == ERROR_INVALID_PARAMETER) return false;
        throw failure("inspect the Windows audio host process");
    }
    ScopedHandle handle(process);
    const DWORD state = WaitForSingleObject(handle.value, 0);
    if (state == WAIT_TIMEOUT) return true;
    if (state == WAIT_OBJECT_0) return false;
    throw failure("inspect the Windows audio host process");
}

void spawn_host() {
    const auto path = module_path();
    std::wstring command = quote(path) + L" --host";
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(path.c_str(), command.data(), nullptr, nullptr, FALSE,
                        DETACHED_PROCESS, nullptr, nullptr, &startup, &process))
        throw failure("start the per-logon-session Windows audio host");
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
}

HANDLE acquire_mutex() {
    HANDLE mutex = CreateMutexW(nullptr, FALSE, MutexName);
    if (!mutex) throw failure("open the Windows audio host mutex");
    const DWORD result = WaitForSingleObject(mutex, INFINITE);
    if (result != WAIT_OBJECT_0 && result != WAIT_ABANDONED) {
        CloseHandle(mutex);
        throw failure("lock the Windows audio host");
    }
    return mutex;
}

HANDLE try_acquire_mutex() {
    HANDLE mutex = CreateMutexW(nullptr, FALSE, MutexName);
    if (!mutex) throw failure("open the Windows audio host mutex");
    const DWORD result = WaitForSingleObject(mutex, 0);
    if (result == WAIT_TIMEOUT) {
        CloseHandle(mutex);
        return nullptr;
    }
    if (result != WAIT_OBJECT_0 && result != WAIT_ABANDONED) {
        CloseHandle(mutex);
        throw failure("lock the Windows audio host");
    }
    return mutex;
}

void release_mutex(HANDLE mutex) {
    ReleaseMutex(mutex);
    CloseHandle(mutex);
}

struct MutexLock {
    HANDLE value = nullptr;
    explicit MutexLock(HANDLE mutex) : value(mutex) {}
    MutexLock(const MutexLock &) = delete;
    MutexLock &operator=(const MutexLock &) = delete;
    ~MutexLock() {
        if (value) release_mutex(value);
    }
    void unlock() {
        if (value) release_mutex(std::exchange(value, nullptr));
    }
};

DWORD ensure_host() {
    bool started = false;
    const ULONGLONG deadline = GetTickCount64() + HostStartupMs;
    while (GetTickCount64() < deadline) {
        const DWORD pid = mapped_pid();
        if (process_alive(pid)) return pid;
        if (!started) {
            spawn_host();
            started = true;
        }
        Sleep(20);
    }
    throw std::runtime_error("The per-logon-session Windows audio host did not start.");
}

bool has_child_processes(DWORD parent) {
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE) throw failure("inspect Windows audio host children");
    ScopedHandle close_snapshot(snapshot);
    PROCESSENTRY32W entry{};
    entry.dwSize = sizeof(entry);
    if (!Process32FirstW(snapshot, &entry)) {
        if (GetLastError() == ERROR_NO_MORE_FILES) return false;
        throw failure("inspect Windows audio host children");
    }
    do {
        if (entry.th32ParentProcessID == parent) return true;
    } while (Process32NextW(snapshot, &entry));
    if (GetLastError() != ERROR_NO_MORE_FILES) throw failure("inspect Windows audio host children");
    return false;
}

struct ProcessAttributes {
    LPPROC_THREAD_ATTRIBUTE_LIST list = nullptr;
    bool initialized = false;
    ~ProcessAttributes() {
        if (initialized) {
            DeleteProcThreadAttributeList(list);
        }
        if (list) {
            HeapFree(GetProcessHeap(), 0, list);
        }
    }
};

std::vector<wchar_t> current_environment() {
    LPWCH source = GetEnvironmentStringsW();
    if (!source) throw failure("read the audio engine environment");
    struct Release { LPWCH value; ~Release() { FreeEnvironmentStringsW(value); } } release{source};
    std::vector<wchar_t> result;
    for (LPWCH entry = source; *entry; entry += std::wcslen(entry) + 1) {
        const size_t length = std::wcslen(entry) + 1;
        result.insert(result.end(), entry, entry + length);
        if (result.size() > MaxStringChars)
            throw std::runtime_error("The audio engine environment is too large.");
    }
    if (result.empty()) result.push_back(L'\0');
    result.push_back(L'\0');
    return result;
}

std::vector<wchar_t> child_environment(const std::vector<wchar_t> &source) {
    if (source.size() < 2 || source[source.size() - 1] || source[source.size() - 2])
        throw std::runtime_error("The audio engine environment is malformed.");
    std::vector<std::wstring> entries;
    for (size_t offset = 0; offset < source.size() - 1 && source[offset];) {
        const size_t length = std::wcslen(source.data() + offset);
        if (offset + length >= source.size() - 1)
            throw std::runtime_error("The audio engine environment is malformed.");
        std::wstring entry(source.data() + offset, length);
        const size_t separator = entry.find(L'=');
        if (separator != std::wstring::npos && separator &&
            _wcsicmp(entry.substr(0, separator).c_str(), L"BA_WINDOWS_CAPTURE_ROOT_PID") == 0) {
            offset += length + 1;
            continue;
        }
        entries.push_back(std::move(entry));
        offset += length + 1;
    }
    entries.push_back(L"BA_WINDOWS_CAPTURE_ROOT_PID=" + std::to_wstring(GetCurrentProcessId()));
    std::sort(entries.begin(), entries.end(), [](const std::wstring &left, const std::wstring &right) {
        return _wcsicmp(left.c_str(), right.c_str()) < 0;
    });
    std::vector<wchar_t> result;
    for (const auto &entry : entries) {
        result.insert(result.end(), entry.begin(), entry.end());
        result.push_back(L'\0');
    }
    result.push_back(L'\0');
    if (result.size() > MaxStringChars)
        throw std::runtime_error("The audio engine environment is too large.");
    return result;
}

struct RemoteHandles {
    std::array<HANDLE, 3> values{};
    ~RemoteHandles() {
        for (HANDLE handle : values) if (handle) CloseHandle(handle);
    }
};

void send_response(HANDLE pipe, DWORD kind, DWORD value) {
    const LaunchResponse response{kind, value};
    write_all(pipe, &response, sizeof(response));
}

PROCESS_INFORMATION start_child(const std::wstring &executable, std::wstring &command,
                                const std::wstring &directory,
                                const std::vector<wchar_t> &environment,
                                const std::array<HANDLE, 3> &handles) {
    SIZE_T bytes = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &bytes);
    ProcessAttributes attributes;
    attributes.list = static_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(HeapAlloc(GetProcessHeap(), 0, bytes));
    if (!attributes.list) throw failure("allocate audio engine process attributes", ERROR_NOT_ENOUGH_MEMORY);
    if (!InitializeProcThreadAttributeList(attributes.list, 1, 0, &bytes))
        throw failure("prepare the audio engine process");
    attributes.initialized = true;
    if (!UpdateProcThreadAttribute(attributes.list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                   const_cast<HANDLE *>(handles.data()), sizeof(HANDLE) * handles.size(), nullptr, nullptr))
        throw failure("isolate the audio engine I/O pipes");

    STARTUPINFOEXW startup{};
    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = handles[0];
    startup.StartupInfo.hStdOutput = handles[1];
    startup.StartupInfo.hStdError = handles[2];
    startup.lpAttributeList = attributes.list;

    PROCESS_INFORMATION process{};
    if (!CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr, TRUE,
                        EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                        const_cast<wchar_t *>(environment.data()), directory.c_str(), &startup.StartupInfo, &process))
        throw failure("start the isolated audio engine");
    return process;
}

void serve_client(HANDLE pipe) {
    struct Close { HANDLE value; ~Close() { if (value) CloseHandle(value); } } close_pipe{pipe};
    struct Active { ~Active() { InterlockedDecrement(&ActiveClients); } } active;
    LaunchRequest request{};
    if (!read_all(pipe, &request, sizeof(request))) return;
    if (request.magic != LaunchMagic || !request.executable_chars || !request.command_chars ||
        !request.directory_chars || request.executable_chars > MaxStringChars ||
        request.command_chars > MaxStringChars || request.directory_chars > MaxStringChars ||
        request.environment_chars < 2 || request.environment_chars > MaxStringChars) {
        send_response(pipe, 3, ERROR_INVALID_DATA);
        return;
    }
    RemoteHandles handles;
    for (size_t i = 0; i < handles.values.size(); ++i)
        handles.values[i] = reinterpret_cast<HANDLE>(request.standard_handles[i]);
    try {
        for (size_t i = 0; i < handles.values.size(); ++i) {
            DWORD flags = 0;
            if (!handles.values[i] || handles.values[i] == INVALID_HANDLE_VALUE ||
                !GetHandleInformation(handles.values[i], &flags) || !(flags & HANDLE_FLAG_INHERIT))
                throw std::runtime_error("The audio host received an invalid standard handle.");
            for (size_t j = 0; j < i; ++j)
                if (handles.values[i] == handles.values[j])
                    throw std::runtime_error("The audio host received duplicate standard handles.");
        }
        std::wstring executable(request.executable_chars, L'\0');
        std::wstring command(request.command_chars, L'\0');
        std::wstring directory(request.directory_chars, L'\0');
        std::vector<wchar_t> environment(request.environment_chars);
        if (!read_all(pipe, executable.data(), executable.size() * sizeof(wchar_t)) ||
            !read_all(pipe, command.data(), command.size() * sizeof(wchar_t)) ||
            !read_all(pipe, directory.data(), directory.size() * sizeof(wchar_t)) ||
            !read_all(pipe, environment.data(), environment.size() * sizeof(wchar_t)))
            throw std::runtime_error("The audio host received an incomplete launch request.");
        if (executable.find(L'\0') != std::wstring::npos || command.find(L'\0') != std::wstring::npos ||
            directory.find(L'\0') != std::wstring::npos)
            throw std::runtime_error("The audio host received malformed launch strings.");
        auto child_env = child_environment(environment);
        PROCESS_INFORMATION process = start_child(executable, command, directory, child_env, handles.values);
        for (HANDLE &handle : handles.values) {
            CloseHandle(handle);
            handle = nullptr;
        }
        CloseHandle(process.hThread);
        send_response(pipe, 1, 0);
        ScopedHandle child(process.hProcess);
        if (WaitForSingleObject(child.value, INFINITE) != WAIT_OBJECT_0)
            throw failure("wait for the isolated audio engine");
        DWORD status = 0;
        if (!GetExitCodeProcess(child.value, &status))
            throw failure("read the isolated audio engine exit status");
        send_response(pipe, 2, status);
    } catch (const std::exception &error) {
        const auto *windows_error = dynamic_cast<const WindowsError *>(&error);
        send_response(pipe, 3, windows_error ? windows_error->code : ERROR_INVALID_DATA);
    }
}

bool idle_exit(HostState *state, ULONGLONG &idle_since) {
    const ULONGLONG now = GetTickCount64();
    if (InterlockedCompareExchange(&ActiveClients, 0, 0) || has_child_processes(GetCurrentProcessId())) {
        idle_since = now;
        return false;
    }
    if (now - idle_since < HostIdleMs) return false;
    HANDLE mutex = try_acquire_mutex();
    if (!mutex) return false;
    const bool idle = DWORD(InterlockedCompareExchange(&state->pid, 0, 0)) == GetCurrentProcessId() &&
                      !InterlockedCompareExchange(&ActiveClients, 0, 0) &&
                      !has_child_processes(GetCurrentProcessId());
    if (idle) InterlockedExchange(&state->pid, 0);
    release_mutex(mutex);
    return idle;
}

int run_host() {
    HANDLE mutex = acquire_mutex();
    HANDLE file = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0, sizeof(HostState), MappingName);
    if (!file) {
        release_mutex(mutex);
        throw failure("publish the Windows audio host");
    }
    const DWORD error = GetLastError();
    auto *state = static_cast<HostState *>(MapViewOfFile(file, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, sizeof(HostState)));
    if (!state) {
        CloseHandle(file);
        release_mutex(mutex);
        throw failure("publish the Windows audio host");
    }
    const DWORD previous = DWORD(InterlockedCompareExchange(&state->pid, 0, 0));
    if (error == ERROR_ALREADY_EXISTS && previous && previous != GetCurrentProcessId() && process_alive(previous)) {
        UnmapViewOfFile(state);
        CloseHandle(file);
        release_mutex(mutex);
        return 0;
    }
    InterlockedExchange(&state->pid, LONG(GetCurrentProcessId()));
    release_mutex(mutex);

    PipeSecurity security;
    const std::wstring name = pipe_name();
    ULONGLONG idle_since = GetTickCount64();
    for (;;) {
        HANDLE pipe = CreateNamedPipeW(name.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES, 4096, 4096, 0, &security.attributes);
        if (pipe == INVALID_HANDLE_VALUE) throw failure("create the Windows audio host pipe");
        HANDLE event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (!event) {
            CloseHandle(pipe);
            throw failure("wait for Windows audio host clients");
        }
        OVERLAPPED overlapped{};
        overlapped.hEvent = event;
        const BOOL connected_now = ConnectNamedPipe(pipe, &overlapped);
        const DWORD connect_error = connected_now ? ERROR_SUCCESS : GetLastError();
        bool connected = connected_now || connect_error == ERROR_PIPE_CONNECTED;
        bool stop = false;
        if (!connected && connect_error != ERROR_IO_PENDING) {
            CloseHandle(event);
            CloseHandle(pipe);
            throw failure("accept a Windows audio host client", connect_error);
        }
        while (!connected && !stop) {
            const DWORD waited = WaitForSingleObject(event, 250);
            if (waited == WAIT_OBJECT_0) {
                DWORD transferred = 0;
                if (!GetOverlappedResult(pipe, &overlapped, &transferred, FALSE))
                    throw failure("accept a Windows audio host client");
                connected = true;
            } else if (waited == WAIT_TIMEOUT) {
                stop = idle_exit(state, idle_since);
            } else {
                throw failure("wait for Windows audio host clients");
            }
        }
        if (stop) {
            if (!CancelIoEx(pipe, &overlapped) && GetLastError() != ERROR_NOT_FOUND)
                throw failure("cancel the Windows audio host pipe");
            DWORD transferred = 0;
            if (!GetOverlappedResult(pipe, &overlapped, &transferred, TRUE) &&
                GetLastError() != ERROR_OPERATION_ABORTED)
                throw failure("close the Windows audio host pipe");
            CloseHandle(event);
            CloseHandle(pipe);
            break;
        }
        CloseHandle(event);
        InterlockedIncrement(&ActiveClients);
        idle_since = GetTickCount64();
        try {
            std::thread(serve_client, pipe).detach();
        } catch (const std::exception &) {
            InterlockedDecrement(&ActiveClients);
            CloseHandle(pipe);
            throw;
        }
    }
    UnmapViewOfFile(state);
    CloseHandle(file);
    return 0;
}

struct RemoteStandardHandles {
    HANDLE process = nullptr;
    std::array<HANDLE, 3> handles{};
    explicit RemoteStandardHandles(HANDLE value) : process(value) {}
    ~RemoteStandardHandles() {
        for (HANDLE handle : handles) {
            if (!handle) continue;
            HANDLE local = nullptr;
            if (DuplicateHandle(process, handle, GetCurrentProcess(), &local, 0, FALSE,
                                DUPLICATE_CLOSE_SOURCE | DUPLICATE_SAME_ACCESS))
                CloseHandle(local);
        }
    }
};

HANDLE open_host_pipe(const std::wstring &name) {
    const ULONGLONG deadline = GetTickCount64() + HostStartupMs;
    while (GetTickCount64() < deadline) {
        HANDLE pipe = CreateFileW(name.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (pipe != INVALID_HANDLE_VALUE) return pipe;
        const DWORD error = GetLastError();
        if (error != ERROR_PIPE_BUSY && error != ERROR_FILE_NOT_FOUND && error != ERROR_SEM_TIMEOUT)
            throw failure("connect to the Windows audio host", error);
        WaitNamedPipeW(name.c_str(), 100);
    }
    throw std::runtime_error("The Windows audio host pipe did not become available.");
}

DWORD launch_under_host(const std::wstring &executable, const std::vector<std::wstring> &args) {
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        const DWORD host_pid = ensure_host();
        MutexLock mutex(acquire_mutex());
        if (mapped_pid() != host_pid || !process_alive(host_pid)) continue;
        ScopedHandle host(OpenProcess(PROCESS_DUP_HANDLE, FALSE, host_pid));
        if (!host.value) {
            const DWORD error = GetLastError();
            if (!process_alive(host_pid)) continue;
            throw failure("open the per-logon-session Windows audio host", error);
        }
        RemoteStandardHandles remote(host.value);
        constexpr DWORD ids[] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
        for (size_t i = 0; i < remote.handles.size(); ++i) {
            HANDLE source = GetStdHandle(ids[i]);
            if (!source || source == INVALID_HANDLE_VALUE) {
                if (i == 2) source = GetStdHandle(STD_OUTPUT_HANDLE);
                if (!source || source == INVALID_HANDLE_VALUE)
                    throw std::runtime_error("The audio engine has no standard I/O pipe.");
            }
            if (!DuplicateHandle(GetCurrentProcess(), source, host.value, &remote.handles[i], 0, TRUE,
                                 DUPLICATE_SAME_ACCESS))
                throw failure("prepare the audio engine I/O pipes");
        }
        const std::wstring name = pipe_name();
        ScopedHandle pipe(open_host_pipe(name));
        std::wstring command = quote(executable);
        for (const auto &arg : args) command += L" " + quote(arg);
        std::wstring directory(32768, L'\0');
        const DWORD directory_length = GetCurrentDirectoryW(DWORD(directory.size()), directory.data());
        if (!directory_length || directory_length >= directory.size()) throw failure("read the audio engine working directory");
        directory.resize(directory_length);
        auto environment = current_environment();
        if (executable.size() > MaxStringChars || command.size() > MaxStringChars ||
            directory.size() > MaxStringChars || environment.size() > MaxStringChars)
            throw std::runtime_error("The audio engine launch request is too large.");
        LaunchRequest request{LaunchMagic, DWORD(executable.size()), DWORD(command.size()), DWORD(directory.size()),
                              DWORD(environment.size()), {}};
        for (size_t i = 0; i < remote.handles.size(); ++i)
            request.standard_handles[i] = reinterpret_cast<ULONG_PTR>(remote.handles[i]);
        if (!write_all(pipe.value, &request, sizeof(request)) ||
            !write_all(pipe.value, executable.data(), executable.size() * sizeof(wchar_t)) ||
            !write_all(pipe.value, command.data(), command.size() * sizeof(wchar_t)) ||
            !write_all(pipe.value, directory.data(), directory.size() * sizeof(wchar_t)) ||
            !write_all(pipe.value, environment.data(), environment.size() * sizeof(wchar_t)))
            throw std::runtime_error("The Windows audio host disconnected during launch.");
        remote.handles.fill(nullptr);
        LaunchResponse response{};
        if (!read_all(pipe.value, &response, sizeof(response)))
            throw std::runtime_error("The Windows audio host disconnected before starting the engine.");
        if (response.kind == 3) throw failure("start the isolated audio engine", response.value);
        if (response.kind != 1) throw std::runtime_error("The Windows audio host returned an invalid launch response.");
        mutex.unlock();
        if (!read_all(pipe.value, &response, sizeof(response)))
            throw std::runtime_error("The Windows audio host disconnected while the engine was running.");
        if (response.kind == 3) throw failure("monitor the isolated audio engine", response.value);
        if (response.kind != 2)
            throw std::runtime_error("The Windows audio host returned an invalid exit response.");
        return response.value;
    }
    throw std::runtime_error("The shared Windows audio host kept restarting.");
}

DWORD parent_pid(DWORD pid) {
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE) throw failure("inspect the audio engine process tree");
    PROCESSENTRY32W entry{};
    entry.dwSize = sizeof(entry);
    DWORD parent = 0;
    if (Process32FirstW(snapshot, &entry)) {
        do {
            if (entry.th32ProcessID == pid) {
                parent = entry.th32ParentProcessID;
                break;
            }
        } while (Process32NextW(snapshot, &entry));
    }
    CloseHandle(snapshot);
    return parent;
}

int report_parent() {
    const DWORD parent = parent_pid(GetCurrentProcessId());
    if (!parent) return 10;
    wchar_t root[32]{};
    const DWORD length = GetEnvironmentVariableW(L"BA_WINDOWS_CAPTURE_ROOT_PID", root, DWORD(std::size(root)));
    if (!length || length >= std::size(root)) return 14;
    wchar_t *end = nullptr;
    const unsigned long expected = std::wcstoul(root, &end, 10);
    if (end == root || *end || expected != parent) return 15;
    const std::string report = "PROCESS_HOST_CHILD parent=" + std::to_string(parent) + "\n";
    DWORD written = 0;
    HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!output || output == INVALID_HANDLE_VALUE) return 11;
    if (!WriteFile(output, report.data(), DWORD(report.size()), &written, nullptr)) return 12;
    if (written != report.size()) return 13;
    return 0;
}

int self_test() {
    ensure_host();
    const auto executable = module_path();
    for (unsigned i = 0; i < 2; ++i) {
        const DWORD status = launch_under_host(executable, {L"--report-parent"});
        if (status != 0)
            throw std::runtime_error("The host child self-test failed with status " + std::to_string(status) + ".");
    }
    constexpr char success[] = "PASS: shared process tree and inherited pipes\n";
    DWORD written = 0;
    HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!output || output == INVALID_HANDLE_VALUE ||
        !WriteFile(output, success, DWORD(sizeof(success) - 1), &written, nullptr) ||
        written != sizeof(success) - 1)
        throw std::runtime_error("The Windows audio host self-test could not report its result.");
    return 0;
}
}  // namespace

int wmain(int argc, wchar_t **argv) {
    try {
        if (argc == 2 && std::wstring(argv[1]) == L"--host") return run_host();
        if (argc == 2 && std::wstring(argv[1]) == L"--report-parent") return report_parent();
        if (argc == 2 && std::wstring(argv[1]) == L"--self-test") return self_test();
        if (argc >= 3 && std::wstring(argv[1]) == L"--launch") {
            std::vector<std::wstring> args;
            for (int i = 3; i < argc; ++i) args.emplace_back(argv[i]);
            return int(launch_under_host(argv[2], args));
        }
        throw std::runtime_error("Invalid Windows audio host command.");
    } catch (const std::exception &error) {
        const std::string message = std::string("Windows audio process host: ") + error.what() + "\n";
        DWORD written = 0;
        WriteFile(GetStdHandle(STD_ERROR_HANDLE), message.data(), DWORD(message.size()), &written, nullptr);
        return 1;
    }
}
