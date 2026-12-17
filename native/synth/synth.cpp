// Synth: makes sound outside the audio engine and sends it to the engine's
// local input (native/audio_engine/core/local_input.h) as timestamped frames.
// ba_synth starts it with --port <the engine's loopback port>; it stops when
// ba_synth closes its stdin. It plays the 440 Hz test tone at -12 dBFS until
// a line on stdin, "tones HZ:MS HZ:MS ...", replaces it with that sequence at
// the same level, played once, then silence.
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

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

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

    constexpr uint32_t Rate = 48000, Frames = 480;  // 10 ms blocks
    struct Tone {
        double hz;
        uint64_t frames;
    };
    std::mutex lock;
    std::vector<Tone> queued;  // a new sequence, taken at the next block
    bool fresh = false;
    std::atomic<bool> running{true};
    std::thread tone([&] {
        std::vector<uint64_t> packet(1 + Frames);  // the stamp, then stereo float32
        float *block = reinterpret_cast<float *>(packet.data() + 1);
        std::vector<Tone> sequence{{440.0, UINT64_MAX}};
        size_t at = 0;
        uint64_t played = 0;  // frames of sequence[at]
        double phase = 0;
        const uint64_t start = host_now_ns();
        for (uint64_t n = 0; running; n += Frames) {
            {
                std::lock_guard<std::mutex> guard(lock);
                if (fresh) sequence.swap(queued), fresh = false, at = 0, played = 0;
            }
            for (uint32_t i = 0; i < Frames; ++i) {
                const double hz = at < sequence.size() ? sequence[at].hz : 0;
                if (at < sequence.size() && ++played >= sequence[at].frames) ++at, played = 0;
                phase = std::fmod(phase + 2 * 3.14159265358979323846 * hz / Rate, 2 * 3.14159265358979323846);
                block[i * 2] = block[i * 2 + 1] = hz ? 0.25f * float(std::sin(phase)) : 0.0f;
            }
            packet[0] = start + n * 1000000000ull / Rate;
            send(out, reinterpret_cast<const char *>(packet.data()), int(packet.size() * 8), 0);
            const uint64_t next = start + (n + Frames) * 1000000000ull / Rate, now = host_now_ns();
            if (next > now) std::this_thread::sleep_for(std::chrono::nanoseconds(next - now));
        }
    });
    for (std::string line; std::getline(std::cin, line);) {
        std::istringstream words(line);
        std::string word;
        if (!(words >> word) || word != "tones") continue;
        std::vector<Tone> tones;
        for (double hz, ms; words >> hz && words.get() == ':' && words >> ms;) tones.push_back({hz, uint64_t(ms * Rate / 1000)});
        std::lock_guard<std::mutex> guard(lock);
        queued = std::move(tones), fresh = true;
    }
    running = false;
    tone.join();
    return 0;
}
