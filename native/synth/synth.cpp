// Synth: makes sound outside the audio engine and sends it to the engine's
// local input (native/audio_engine/capture/local_input.h) as timestamped frames.
// ba_synth starts it with --port <the engine's loopback port>; it stops when
// ba_synth closes its stdin. It plays the 440 Hz test tone at -12 dBFS until
// its first command on stdin, which silences it; each command plays a signal
// (signals.h) once at the same level, from host time AT (ns, the engine's host
// clock; at once if already past), then silence:
//   tones AT HZ:MS HZ:MS ...   a tone sequence
//   sweep AT F1 F2 MS          an exponential sine sweep from F1 to F2 Hz
#if defined(_WIN32)
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <time.h>
#endif
#if defined(__APPLE__)
#include <mach/mach_time.h>
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "signals.h"

namespace {
// The engine's host clock (ba::host_now_ns in each platform shell): frame
// stamps are on it, so the engine captures them as if from a device.
uint64_t host_now_ns() {
#if defined(__APPLE__)
    static mach_timebase_info_data_t base = [] {
        mach_timebase_info_data_t b;
        mach_timebase_info(&b);
        return b;
    }();
    return uint64_t(__uint128_t(mach_absolute_time()) * base.numer / base.denom);
#elif defined(_WIN32)
    LARGE_INTEGER now, frequency;
    QueryPerformanceCounter(&now), QueryPerformanceFrequency(&frequency);
    const uint64_t ticks = uint64_t(now.QuadPart), f = uint64_t(frequency.QuadPart);
    return ticks / f * 1000000000ull + ticks % f * 1000000000ull / f;
#else
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
#endif
}
}  // namespace

int main(int argc, const char **argv) {
    // A finite local measurement can pre-load the entire mono clip before
    // opening the recorder. No network jitter or startup test tone.
    if (argc == 7 && !strcmp(argv[1], "--render-sweep")) {
        const int rate = std::atoi(argv[3]), f1 = std::atoi(argv[4]), f2 = std::atoi(argv[5]), ms = std::atoi(argv[6]);
        if (rate < 40000 || rate > 192000 || f1 <= 0 || f1 >= f2 || f2 > rate / 2 || ms < 1 || ms > 60000) return 2;
        const auto clip = signals::sweep(f1, f2, ms, rate);
        std::ofstream file(argv[2], std::ios::binary);
        file.write(reinterpret_cast<const char *>(clip.data()), clip.size() * sizeof(float));
        file.close();
        return file ? 0 : 1;
    }
    int port = 0;
    for (int i = 1; i + 1 < argc; ++i)
        if (!strcmp(argv[i], "--port")) port = std::stoi(argv[i + 1]);
    if (port <= 0 || port > 65535) return fprintf(stderr, "usage: ba_synth --port <engine local input>\n"), 2;
#if defined(_WIN32)
    WSADATA data;
    WSAStartup(MAKEWORD(2, 2), &data);
#endif
    const auto out = socket(AF_INET, SOCK_DGRAM, 0);
    sockaddr_in engine{};
    engine.sin_family = AF_INET, engine.sin_addr.s_addr = htonl(INADDR_LOOPBACK), engine.sin_port = htons(uint16_t(port));
    if (connect(out, reinterpret_cast<sockaddr *>(&engine), sizeof(engine))) return fprintf(stderr, "ba_synth: no engine port\n"), 1;

    using signals::Rate;
    constexpr uint32_t Frames = 480;  // 10 ms blocks
    std::mutex lock;
    std::vector<float> queued;  // a new clip's samples, taken at the next block
    uint64_t queued_at = 0;     // its start, host ns
    bool fresh = false;
    std::atomic<bool> running{true};
    std::thread tone([&] {
        std::vector<uint64_t> packet(1 + Frames);  // the stamp, then stereo float32
        float *block = reinterpret_cast<float *>(packet.data() + 1);
        signals::Player test_tone({{440.0, UINT64_MAX}});
        bool toning = true;  // the 440 Hz tone, until the first command
        std::vector<float> clip, next;
        size_t at = 0;                     // the next sample of `clip`
        uint64_t next_frame = UINT64_MAX;  // where `next` starts: frame k plays at host start + k / Rate
        const uint64_t start = host_now_ns();
        for (uint64_t n = 0; running; n += Frames) {
            {
                std::lock_guard<std::mutex> guard(lock);
                if (fresh) {
                    next.swap(queued), queued.clear(), clip.clear(), toning = false, fresh = false;
                    // The first frame at or after the start; a start already past plays at once.
                    const uint64_t from = queued_at > start ? queued_at - start : 0;
                    next_frame = std::max(n, uint64_t(std::ceil(double(from) * Rate / 1e9)));
                }
            }
            for (uint32_t i = 0; i < Frames; ++i) {
                if (n + i == next_frame) clip.swap(next), next.clear(), at = 0, next_frame = UINT64_MAX;
                block[i * 2] = block[i * 2 + 1] = at < clip.size() ? clip[at++] : toning ? test_tone.next() : 0.0f;
            }
            packet[0] = start + n * 1000000000ull / Rate;
            send(out, reinterpret_cast<const char *>(packet.data()), int(packet.size() * 8), 0);
            const uint64_t due = start + (n + Frames) * 1000000000ull / Rate, now = host_now_ns();
            if (due > now) std::this_thread::sleep_for(std::chrono::nanoseconds(due - now));
        }
    });
    for (std::string line; std::getline(std::cin, line);) {
        std::istringstream words(line);
        std::string word;
        uint64_t when = 0;
        if (!(words >> word >> when)) continue;
        std::vector<float> samples;
        if (word == "tones") {
            samples = signals::tones(signals::parse_tones(words));
        } else if (word == "sweep") {
            double f1 = 0, f2 = 0, ms = 0;
            if (!(words >> f1 >> f2 >> ms) || f1 <= 0 || f2 <= f1 || f2 > Rate / 2 || ms <= 0 || ms > 60000) continue;
            samples = signals::sweep(f1, f2, ms);
        } else {
            continue;
        }
        std::lock_guard<std::mutex> guard(lock);
        queued = std::move(samples), queued_at = when, fresh = true;
    }
    running = false;
    tone.join();
    return 0;
}
