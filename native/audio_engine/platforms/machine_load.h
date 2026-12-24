// How busy the whole machine and this process are, for diagnosis. One thread
// reads it, about once a second. What the OS does not tell is left out.
// OS calls live outside the media core, as in packet_wake.h.
#pragma once
#include <algorithm>
#include <cstdint>
#include <nlohmann/json.hpp>
#include <thread>
#if defined(__APPLE__)
#include <mach/mach.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#elif defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <psapi.h>
#else
#include <fstream>
#include <string>
#include <sys/resource.h>
#include <unistd.h>
#endif

namespace ba {
class MachineLoad {
    // Busy and all processor time since the machine started, in the OS's own
    // unit; the used share of memory; this process's processor time and memory.
    struct Reading {
        uint64_t busy = 0, all = 0, process_ns = 0, process_bytes = 0;
        double memory_pct = -1;
    };
    Reading last_;
    uint64_t last_ns_ = 0;

#if defined(_WIN32)
    static uint64_t ticks(const FILETIME &t) { return uint64_t(t.dwHighDateTime) << 32 | t.dwLowDateTime; }  // 100 ns
#else
    static uint64_t process_time_ns() {
        rusage use{};
        if (getrusage(RUSAGE_SELF, &use)) return 0;
        return uint64_t(use.ru_utime.tv_sec + use.ru_stime.tv_sec) * 1000000000 +
               uint64_t(use.ru_utime.tv_usec + use.ru_stime.tv_usec) * 1000;
    }
#endif

    static Reading read_now() {
        Reading r;
#if defined(__APPLE__)
        static const mach_port_t host = mach_host_self();
        host_cpu_load_info_data_t cpu{};
        mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
        if (host_statistics(host, HOST_CPU_LOAD_INFO, reinterpret_cast<host_info_t>(&cpu), &count) == KERN_SUCCESS) {
            // Each counter is 32 bits and may wrap; read() leaves out a step back.
            for (auto state : cpu.cpu_ticks) r.all += state;
            r.busy = r.all - cpu.cpu_ticks[CPU_STATE_IDLE];
        }
        vm_statistics64_data_t vm{};
        count = HOST_VM_INFO64_COUNT;
        uint64_t total = 0;
        size_t size = sizeof(total);
        // As Activity Monitor counts it: programs' own, wired and compressed memory.
        if (host_statistics64(host, HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&vm), &count) == KERN_SUCCESS &&
            !sysctlbyname("hw.memsize", &total, &size, nullptr, 0) && total) {
            const uint64_t own = vm.internal_page_count > vm.purgeable_count ? vm.internal_page_count - vm.purgeable_count : 0;
            r.memory_pct = 100.0 * double((own + vm.wire_count + vm.compressor_page_count) * vm_kernel_page_size) / double(total);
        }
        task_vm_info_data_t task{};
        count = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&task), &count) == KERN_SUCCESS)
            r.process_bytes = task.phys_footprint;
        r.process_ns = process_time_ns();
#elif defined(_WIN32)
        FILETIME idle, kernel, user, created, ended;
        if (GetSystemTimes(&idle, &kernel, &user)) {
            r.all = ticks(kernel) + ticks(user);  // kernel includes idle
            r.busy = r.all - ticks(idle);
        }
        MEMORYSTATUSEX memory{};
        memory.dwLength = sizeof(memory);
        if (GlobalMemoryStatusEx(&memory)) r.memory_pct = double(memory.dwMemoryLoad);
        if (GetProcessTimes(GetCurrentProcess(), &created, &ended, &kernel, &user))
            r.process_ns = (ticks(kernel) + ticks(user)) * 100;
        PROCESS_MEMORY_COUNTERS own{};
        if (K32GetProcessMemoryInfo(GetCurrentProcess(), &own, sizeof(own))) r.process_bytes = own.PagefileUsage;
#else
        std::ifstream stat("/proc/stat"), memory("/proc/meminfo"), own("/proc/self/statm");
        std::string word;
        uint64_t value = 0, total = 0, available = 0, resident = 0;
        stat >> word;
        // user nice system idle iowait irq softirq steal
        for (int i = 0; i < 8 && stat >> value; ++i) {
            r.all += value;
            if (i != 3 && i != 4) r.busy += value;
        }
        while (memory >> word >> value) {
            if (word == "MemTotal:") total = value;
            if (word == "MemAvailable:") available = value;
            memory.ignore(64, '\n');
        }
        if (total && available) r.memory_pct = 100.0 * double(total - std::min(total, available)) / double(total);
        if (own >> value >> resident) r.process_bytes = resident * uint64_t(sysconf(_SC_PAGESIZE));
        r.process_ns = process_time_ns();
#endif
        return r;
    }

   public:
    // Shares since the previous read, so the first has none. engine_cpu_pct is
    // of the whole machine too, all its processors together. On iOS the engine
    // is inside the app, and its numbers are the app's.
    nlohmann::json read(uint64_t now_ns) {
        const Reading r = read_now();
        nlohmann::json out = nlohmann::json::object();
        if (last_ns_ && r.all > last_.all && r.busy >= last_.busy)
            out["cpu_pct"] = std::min(100.0, 100.0 * double(r.busy - last_.busy) / double(r.all - last_.all));
        if (last_ns_ && now_ns > last_ns_ && r.process_ns >= last_.process_ns)
            out["engine_cpu_pct"] = 100.0 * double(r.process_ns - last_.process_ns) / double(now_ns - last_ns_) /
                                    double(std::max(1u, std::thread::hardware_concurrency()));
        if (r.memory_pct >= 0) out["memory_pct"] = std::min(100.0, r.memory_pct);
        if (r.process_bytes) out["engine_mb"] = double(r.process_bytes) / 1048576;
        last_ = r, last_ns_ = now_ns;
        return out;
    }
};
}  // namespace ba
