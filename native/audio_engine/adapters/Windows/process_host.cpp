#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>

#include <array>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace {
constexpr wchar_t MutexName[] = L"Local\\BEAMAudio.EngineTreeHost.Mutex.v1";
constexpr wchar_t MappingName[] = L"Local\\BEAMAudio.EngineTreeHost.Mapping.v1";
constexpr DWORD HostIdleMs = 5000;
constexpr DWORD HostStartupMs = 10000;

struct HostState {
    volatile LONG pid;
};

std::runtime_error failure(const char *operation, DWORD code = GetLastError()) {
    return std::runtime_error(std::string(operation) + " (Windows error " + std::to_string(code) + ")");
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
    if (!result.file) return result;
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
    if (!process) return false;
    const bool alive = WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
    CloseHandle(process);
    return alive;
}

void spawn_host() {
    const auto path = module_path();
    std::wstring command = quote(path) + L" --host";
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(path.c_str(), command.data(), nullptr, nullptr, FALSE,
                        DETACHED_PROCESS, nullptr, nullptr, &startup, &process))
        throw failure("start the per-user Windows audio host");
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

void release_mutex(HANDLE mutex) {
    ReleaseMutex(mutex);
    CloseHandle(mutex);
}

DWORD ensure_host() {
    bool started = false;
    const ULONGLONG deadline = GetTickCount64() + HostStartupMs;
    while (GetTickCount64() < deadline) {
        const DWORD pid = mapped_pid();
        if (process_alive(pid)) return pid;
        if (!started) spawn_host(), started = true;
        Sleep(20);
    }
    throw std::runtime_error("The per-user Windows audio host did not start.");
}

bool has_child_processes(DWORD parent) {
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE) throw failure("inspect Windows audio host children");
    PROCESSENTRY32W entry{};
    entry.dwSize = sizeof(entry);
    bool found = false;
    if (Process32FirstW(snapshot, &entry)) {
        do {
            if (entry.th32ParentProcessID == parent) {
                found = true;
                break;
            }
        } while (Process32NextW(snapshot, &entry));
    }
    CloseHandle(snapshot);
    return found;
}

int run_host() {
    HANDLE mutex = acquire_mutex();
    DWORD error = ERROR_SUCCESS;
    HANDLE file = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0, sizeof(HostState), MappingName);
    if (!file) {
        release_mutex(mutex);
        throw failure("publish the Windows audio host");
    }
    error = GetLastError();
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

    ULONGLONG idle_since = GetTickCount64();
    for (;;) {
        Sleep(250);
        mutex = acquire_mutex();
        if (DWORD(InterlockedCompareExchange(&state->pid, 0, 0)) != GetCurrentProcessId()) {
            release_mutex(mutex);
            break;
        }
        const ULONGLONG now = GetTickCount64();
        if (has_child_processes(GetCurrentProcessId())) {
            idle_since = now;
        } else if (now - idle_since >= HostIdleMs) {
            InterlockedExchange(&state->pid, 0);
            release_mutex(mutex);
            break;
        }
        release_mutex(mutex);
    }
    UnmapViewOfFile(state);
    CloseHandle(file);
    return 0;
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

struct InheritedHandles {
    HANDLE parent = nullptr;
    std::array<HANDLE, 3> handles{};
    explicit InheritedHandles(HANDLE process) : parent(process) {}
    ~InheritedHandles() {
        for (HANDLE handle : handles) {
            if (!handle) continue;
            HANDLE local = nullptr;
            if (DuplicateHandle(parent, handle, GetCurrentProcess(), &local, 0, FALSE,
                                DUPLICATE_CLOSE_SOURCE | DUPLICATE_SAME_ACCESS))
                CloseHandle(local);
        }
    }
};

InheritedHandles duplicate_standard_handles(HANDLE parent) {
    InheritedHandles result(parent);
    constexpr DWORD ids[] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
    for (size_t i = 0; i < result.handles.size(); ++i) {
        HANDLE source = GetStdHandle(ids[i]);
        if (!source || source == INVALID_HANDLE_VALUE) {
            if (i == 2) source = GetStdHandle(STD_OUTPUT_HANDLE);
            if (!source || source == INVALID_HANDLE_VALUE) throw std::runtime_error("The audio engine has no standard I/O pipe.");
        }
        if (!DuplicateHandle(GetCurrentProcess(), source, parent, &result.handles[i], 0, TRUE,
                             DUPLICATE_SAME_ACCESS))
            throw failure("prepare the audio engine I/O pipes");
    }
    return result;
}

PROCESS_INFORMATION start_child(DWORD parent_pid, const std::wstring &executable,
                                const std::vector<std::wstring> &args) {
    HANDLE parent = OpenProcess(PROCESS_CREATE_PROCESS | PROCESS_DUP_HANDLE | SYNCHRONIZE, FALSE, parent_pid);
    if (!parent) throw failure("open the per-user Windows audio host");
    struct Close { HANDLE value; ~Close() { if (value) CloseHandle(value); } } close_parent{parent};

    auto inherited = duplicate_standard_handles(parent);
    SIZE_T bytes = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &bytes);
    ProcessAttributes attributes;
    attributes.list = static_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(HeapAlloc(GetProcessHeap(), 0, bytes));
    if (!attributes.list) throw failure("allocate audio engine process attributes", ERROR_NOT_ENOUGH_MEMORY);
    if (!InitializeProcThreadAttributeList(attributes.list, 1, 0, &bytes))
        throw failure("prepare the audio engine process");
    attributes.initialized = true;
    if (!UpdateProcThreadAttribute(attributes.list, 0, PROC_THREAD_ATTRIBUTE_PARENT_PROCESS, &parent, sizeof(parent),
                                   nullptr, nullptr))
        throw failure("set the shared audio process tree");

    STARTUPINFOEXW startup{};
    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = inherited.handles[0];
    startup.StartupInfo.hStdOutput = inherited.handles[1];
    startup.StartupInfo.hStdError = inherited.handles[2];
    // The host has only these three inheritable handles; other host handles are non-inheritable.
    startup.lpAttributeList = attributes.list;

    std::wstring command = quote(executable);
    for (const auto &arg : args) command += L" " + quote(arg);
    const std::wstring root = std::to_wstring(parent_pid);
    if (!SetEnvironmentVariableW(L"BA_WINDOWS_CAPTURE_ROOT_PID", root.c_str()))
        throw failure("configure Windows loopback exclusion");

    PROCESS_INFORMATION process{};
    if (!CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr, TRUE,
                        EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW,
                        nullptr, nullptr, &startup.StartupInfo, &process))
        throw failure("start the isolated audio engine");
    return process;
}

DWORD launch_under_host(const std::wstring &executable, const std::vector<std::wstring> &args) {
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        const DWORD host_pid = ensure_host();
        HANDLE mutex = acquire_mutex();
        const DWORD current = mapped_pid();
        if (current != host_pid || !process_alive(host_pid)) {
            release_mutex(mutex);
            continue;
        }
        PROCESS_INFORMATION process{};
        try {
            process = start_child(host_pid, executable, args);
        } catch (...) {
            const bool retry = !process_alive(host_pid);
            release_mutex(mutex);
            if (retry) continue;
            throw;
        }
        release_mutex(mutex);
        CloseHandle(process.hThread);
        WaitForSingleObject(process.hProcess, INFINITE);
        DWORD status = 1;
        GetExitCodeProcess(process.hProcess, &status);
        CloseHandle(process.hProcess);
        return status;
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
    const std::string report = "PROCESS_HOST_CHILD parent=" + std::to_string(parent) + "\n";
    DWORD written = 0;
    HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!output || output == INVALID_HANDLE_VALUE) return 11;
    if (!WriteFile(output, report.data(), DWORD(report.size()), &written, nullptr)) return 12;
    if (written != report.size()) return 13;
    return 0;
}

int self_test() {
    const DWORD host = ensure_host();
    HANDLE mutex = acquire_mutex();
    if (mapped_pid() != host) {
        release_mutex(mutex);
        throw std::runtime_error("The Windows audio host changed during its self-test.");
    }
    const auto executable = module_path();
    for (unsigned i = 0; i < 2; ++i) {
        PROCESS_INFORMATION child = start_child(host, executable, {L"--report-parent"});
        if (parent_pid(child.dwProcessId) != host) {
            CloseHandle(child.hThread);
            CloseHandle(child.hProcess);
            release_mutex(mutex);
            throw std::runtime_error("The engine was not created inside the shared process tree.");
        }
        CloseHandle(child.hThread);
        WaitForSingleObject(child.hProcess, INFINITE);
        DWORD status = 1;
        GetExitCodeProcess(child.hProcess, &status);
        CloseHandle(child.hProcess);
        if (status != 0) {
            release_mutex(mutex);
            throw std::runtime_error("The host child self-test failed with status " + std::to_string(status) + ".");
        }
    }
    release_mutex(mutex);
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
