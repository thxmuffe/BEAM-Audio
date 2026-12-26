// Local input: timestamped frames from a program on this machine (the synth,
// later a DSP result), received on a loopback UDP port and captured like a
// sound device's. One datagram: the host ns of its first frame (uint64, native
// byte order), then interleaved stereo float32. Both programs read the same
// host clock (ba::host_now_ns); Erlang only tells the sender the port.
#pragma once
#include "../engine/engine.h"

#if defined(_WIN32)
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

#include <atomic>
#include <stdexcept>
#include <thread>
#include <vector>

namespace ba {
class LocalInput {
#if defined(_WIN32)
    using Socket = SOCKET;
    static void close_socket(Socket s) { closesocket(s); }
#else
    using Socket = int;
    static void close_socket(Socket s) { close(s); }
#endif
    static constexpr uint32_t MaxFrames = 2048;
    Socket socket_;
    sockaddr_in address_{};
    std::atomic<bool> running_{true};
    std::thread thread_;

   public:
    template<class Capture> explicit LocalInput(Capture capture) {
#if defined(_WIN32)
        WSADATA data;
        WSAStartup(MAKEWORD(2, 2), &data);
#endif
        socket_ = ::socket(AF_INET, SOCK_DGRAM, 0);
        address_.sin_family = AF_INET, address_.sin_addr.s_addr = htonl(INADDR_LOOPBACK), address_.sin_port = 0;
        socklen_t size = sizeof(address_);
        if (bind(socket_, reinterpret_cast<sockaddr *>(&address_), sizeof(address_)) ||
            getsockname(socket_, reinterpret_cast<sockaddr *>(&address_), &size)) {
            close_socket(socket_);
            throw std::runtime_error("local input has no loopback port");
        }
        thread_ = std::thread([this, capture] {
            std::vector<uint64_t> packet(1 + MaxFrames);  // 8-byte aligned: the stamp, then the frames
            for (;;) {
                const int n = int(recv(socket_, reinterpret_cast<char *>(packet.data()), int(packet.size() * 8), 0));
                if (!running_.load()) return;
                if (n >= 16 && (n - 8) % 8 == 0)
                    capture(reinterpret_cast<const float *>(packet.data() + 1), uint32_t(n - 8) / 8, packet[0]);
            }
        });
    }
    ~LocalInput() {
        running_ = false;
        sendto(socket_, "", 0, 0, reinterpret_cast<sockaddr *>(&address_), sizeof(address_));  // wakes recv
        thread_.join();
        close_socket(socket_);
    }
    uint16_t port() const { return ntohs(address_.sin_port); }
};
}  // namespace ba
