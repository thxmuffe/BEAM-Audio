// A port close normally ends the engine through stdin EOF. Bound cleanup,
// and watch the actual BEAM process independently of the audio/control thread.
#pragma once

#include <windows.h>

#include <stdexcept>
#include <thread>

namespace ba {
class ProcessLifetime {
    HANDLE done_ = nullptr, disconnected_ = nullptr, parent_ = nullptr;
    std::thread watcher_;

    void close_handles() {
        if (parent_) CloseHandle(parent_);
        if (disconnected_) CloseHandle(disconnected_);
        if (done_) CloseHandle(done_);
    }

   public:
    explicit ProcessLifetime(DWORD parent_pid) {
        try {
            done_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            disconnected_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            if (!done_ || !disconnected_) throw std::runtime_error("create engine lifetime events");
            if (parent_pid) {
                // Retain a handle, rather than polling a PID that Windows can reuse.
                parent_ = OpenProcess(SYNCHRONIZE, FALSE, parent_pid);
                if (!parent_) {
                    if (GetLastError() != ERROR_INVALID_PARAMETER)
                        throw std::runtime_error("watch engine parent process");
                    SetEvent(disconnected_);  // parent died before startup completed
                }
            }
            watcher_ = std::thread([this] {
                HANDLE events[] = {done_, disconnected_, parent_};
                const DWORD result = WaitForMultipleObjects(parent_ ? 3 : 2, events, FALSE, INFINITE);
                if (result == WAIT_OBJECT_0) return;
                // EOF still gets normal cleanup. A stuck OS call, thread join
                // or resolver must not leave the executable running forever.
                if (WaitForSingleObject(done_, 2000) != WAIT_OBJECT_0)
                    TerminateProcess(GetCurrentProcess(), 1);
            });
        } catch (...) {
            close_handles();
            throw;
        }
    }
    ProcessLifetime(const ProcessLifetime &) = delete;
    ProcessLifetime &operator=(const ProcessLifetime &) = delete;
    ~ProcessLifetime() {
        SetEvent(done_);
        watcher_.join();
        close_handles();
    }
    void disconnect() { SetEvent(disconnected_); }
};
}  // namespace ba
