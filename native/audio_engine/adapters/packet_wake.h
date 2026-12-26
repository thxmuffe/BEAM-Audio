// Coalescing packet-thread wake-up. Signal is safe from a capture callback:
// no allocation, user mutex or wait. OS primitives live outside the media core.
#pragma once
#include <atomic>
#include <chrono>
#include <stdexcept>
#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#elif defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <cerrno>
#include <semaphore.h>
#include <time.h>
#endif

namespace ba {
class PacketWake {
    std::atomic<bool> pending_{false};
    static_assert(std::atomic<bool>::is_always_lock_free);
#if defined(__APPLE__)
    dispatch_semaphore_t event_ = dispatch_semaphore_create(0);
#elif defined(_WIN32)
    HANDLE event_ = CreateSemaphoreW(nullptr, 0, MAXLONG, nullptr);
#else
    sem_t event_;
#endif
   public:
    PacketWake() {
#if defined(__APPLE__) || defined(_WIN32)
        if (!event_) throw std::runtime_error("packet wake creation failed");
#else
        if (sem_init(&event_, 0, 0)) throw std::runtime_error("packet wake creation failed");
#endif
    }
    ~PacketWake() {
#if defined(__APPLE__)
#if !OS_OBJECT_USE_OBJC
        dispatch_release(event_);
#endif
#elif defined(_WIN32)
        CloseHandle(event_);
#else
        sem_destroy(&event_);
#endif
    }
    void signal() noexcept {
        if (pending_.exchange(true, std::memory_order_acq_rel)) return;
#if defined(__APPLE__)
        dispatch_semaphore_signal(event_);
#elif defined(_WIN32)
        ReleaseSemaphore(event_, 1, nullptr);
#else
        sem_post(&event_);
#endif
    }
    bool wait(std::chrono::nanoseconds most) {
#if defined(__APPLE__)
        const bool signalled = dispatch_semaphore_wait(event_, dispatch_time(DISPATCH_TIME_NOW, most.count())) == 0;
#elif defined(_WIN32)
        const bool signalled = WaitForSingleObject(event_, DWORD((most.count() + 999999) / 1000000)) == WAIT_OBJECT_0;
#else
        timespec until{};
        clock_gettime(CLOCK_REALTIME, &until);
        const auto ns = until.tv_nsec + most.count();
        until.tv_sec += ns / 1000000000, until.tv_nsec = ns % 1000000000;
        int result;
        do { result = sem_timedwait(&event_, &until); } while (result && errno == EINTR);
        const bool signalled = result == 0;
#endif
        // Work queued before this clear is drained on the following turn.
        // A signal racing a timeout can leave one harmless extra wake-up.
        pending_.store(false, std::memory_order_release);
        return signalled;
    }
};
}  // namespace ba
