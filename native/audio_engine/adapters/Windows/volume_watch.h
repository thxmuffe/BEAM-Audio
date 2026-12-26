#pragma once
#include <windows.h>
#include <atomic>
#include <thread>
#include "../adapter.h"

namespace {
// Follow volume changes, not levels: each volume key press on this computer is
// one step of the Session's volume (ba_session_volume), also when Windows is
// already at 0 or 100, where its own knob no longer moves. The keys still move
// Windows' volume as usual. One engine per Windows session watches them, so
// two Devices on one computer count a press once.
class VolumeWatch {
    std::atomic<bool> stop_{false};
    std::atomic<DWORD> thread_id_{0};
    std::thread thread_;
    static LRESULT CALLBACK pressed(int code, WPARAM message, LPARAM data) {
        if (code == HC_ACTION && (message == WM_KEYDOWN || message == WM_SYSKEYDOWN)) {
            const DWORD key = reinterpret_cast<const KBDLLHOOKSTRUCT *>(data)->vkCode;
            if (key == VK_VOLUME_UP || key == VK_VOLUME_DOWN)
                ba::emit_volume_steps(key == VK_VOLUME_UP ? 1 : -1);
        }
        return CallNextHookEx(nullptr, code, message, data);
    }
    void watch() {
        HANDLE mutex = CreateMutexW(nullptr, FALSE, L"Local\\BEAMAudio.VolumeKeys");
        if (!mutex) return;
        // Another engine may hold the keys; take them over when it ends.
        for (;;) {
            const DWORD got = WaitForSingleObject(mutex, 1000);
            if (stop_) { if (got == WAIT_OBJECT_0 || got == WAIT_ABANDONED) ReleaseMutex(mutex); CloseHandle(mutex); return; }
            if (got == WAIT_OBJECT_0 || got == WAIT_ABANDONED) break;
        }
        MSG message;
        PeekMessageW(&message, nullptr, WM_USER, WM_USER, PM_NOREMOVE);  // this thread's queue, for WM_QUIT
        thread_id_ = GetCurrentThreadId();
        HHOOK hook = stop_ ? nullptr : SetWindowsHookExW(WH_KEYBOARD_LL, pressed, GetModuleHandleW(nullptr), 0);
        if (hook) while (!stop_ && GetMessageW(&message, nullptr, 0, 0) > 0) {}
        if (hook) UnhookWindowsHookEx(hook);
        ReleaseMutex(mutex);
        CloseHandle(mutex);
    }
  public:
    VolumeWatch() : thread_([this] { watch(); }) {}
    ~VolumeWatch() {
        stop_ = true;
        if (const DWORD id = thread_id_) PostThreadMessageW(id, WM_QUIT, 0, 0);
        if (thread_.joinable()) thread_.join();
    }
};
}  // namespace
