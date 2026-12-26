// Connectivity: ICE connections (libjuice) between this engine and each peer
// engine, through NATs, with STUN and TURN (relay) as configured by Erlang.
// One connection per sender-receiver pair, named by an ID Erlang chooses.
// Erlang carries the connection descriptions in signed Session messages; the
// engine never decides where to connect.
//
// libjuice runs its own thread for all connections. Received packets cross to
// the packet thread through a single-producer queue; the packet thread stays
// the only owner of stream state.
#pragma once
#include <juice/juice.h>

#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>

#include "../engine/common.h"
#include "../adapters/shared/packet_wake.h"

namespace ba {
using ConnId = uint32_t;
// Not a network path: a packet sent to it arrives on this engine's own packet
// thread, as if received. An on-air Device plays its own broadcast through it.
constexpr ConnId LocalConn = 0xFFFFFFFFu;

class Ice {
   public:
    uint64_t context = 0;  // assigned before starting any agents
    Ice();
    ~Ice();
    // Control thread. config: stun ([host, port] or null), turn ([[host, port,
    // username, password], ...]), and optional bind_address. Emits ice_description
    // as candidates arrive and when gathering ends; ice_state on state changes.
    void connect(ConnId id, const json &config);
    void set_remote(ConnId id, const std::string &description);
    json close(ConnId id);
    void close_all();
    // Any thread.
    bool send(ConnId id, const uint8_t *data, size_t size, bool audio = false);
    json connection_stats();
    // Packet thread: the next received packet, if any. host_ns: when libjuice
    // handed it over, on the host clock (clock measurement uses it).
    struct Inbound {
        ConnId conn;
        uint16_t size;
        uint64_t host_ns;
        uint8_t data[1500];
    };
    bool pop(Inbound &out);
    // Packet thread only: what this Device sends to itself (LocalConn), its
    // own broadcast, read after the senders drain in the same turn.
    bool pop_local(Inbound &out);
    // Connectivity thread: queue bytes with their original arrival timestamp.
    void push(ConnId id, const char *data, size_t size);
    // Packet thread: ordinary RTP may accumulate until the next bounded turn.
    void batch_media(bool enabled) { batch_media_.store(enabled, std::memory_order_release); }
    json queue_stats() const;
    // Media bytes handed to and taken from the network so far, all connections
    // together, without IP, ICE and TURN overhead. Any thread.
    uint64_t sent_bytes() const { return sent_bytes_.load(std::memory_order_relaxed); }
    uint64_t received_bytes() const { return received_bytes_.load(std::memory_order_relaxed); }
    // Any producer can interrupt the packet thread's wait (including capture).
    enum WakeReason { network, capture, control, WakeReasons };
    void wake(WakeReason reason) noexcept;
    bool wait(std::chrono::nanoseconds most) { return wake_.wait(most); }
    json wake_counts() const;

   private:
    struct Conn {
        Ice *ice;
        ConnId id;
        juice_agent_t *agent = nullptr;
        uint64_t audio_sent = 0, audio_send_errors = 0;  // guarded by mutex_
        std::string local_description;
        bool remote_set = false;
        std::set<std::string> remote_candidates;
        json stats() const;
    };
    static void on_state(juice_agent_t *agent, juice_state_t state, void *user);
    static void on_gathered(juice_agent_t *agent, void *user);
    static void on_candidate(juice_agent_t *agent, const char *, void *user);
    static void describe(juice_agent_t *agent, Conn *conn);
    static void on_recv(juice_agent_t *agent, const char *data, size_t size, void *user);

    std::mutex mutex_;  // guards conns_ (create/destroy vs send)
    std::deque<Inbound> local_;  // packet thread only
    std::map<ConnId, std::unique_ptr<Conn>> conns_;
    static constexpr uint32_t Slots = 1024;
    std::unique_ptr<std::array<Inbound, Slots>> queue_{new std::array<Inbound, Slots>()};
    std::atomic<uint64_t> written_{0}, read_{0}, dropped_{0}, sent_bytes_{0}, received_bytes_{0};
    std::atomic<bool> batch_media_{false};
    std::atomic<uint64_t> deferred_media_{0}, pressure_wakes_{0};
    PacketWake wake_;
    std::array<std::atomic<uint64_t>, WakeReasons> wake_counts_{};
};
}  // namespace ba
