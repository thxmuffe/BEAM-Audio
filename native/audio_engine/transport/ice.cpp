#include "ice.h"
#include "net.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sstream>
#include <thread>
#include <vector>

namespace ba {
namespace {
// "a=candidate:... typ host ..." -> "host" (host, srflx, prflx, relay).
std::string candidate_type(const char *candidate) {
    const char *typ = strstr(candidate, " typ ");
    if (!typ) return "unknown";
    std::string type(typ + 5);
    return type.substr(0, type.find(' '));
}
const char *state_name(juice_state_t state) {
    switch (state) {
        case JUICE_STATE_DISCONNECTED: return "disconnected";
        case JUICE_STATE_GATHERING: return "gathering";
        case JUICE_STATE_CONNECTING: return "connecting";
        case JUICE_STATE_CONNECTED: return "connected";
        case JUICE_STATE_COMPLETED: return "completed";
        case JUICE_STATE_FAILED: return "failed";
    }
    return "unknown";
}
}  // namespace

Ice::Ice() {
    // libjuice logs to standard output by default, which is the engine's
    // protocol channel to Erlang: one log line corrupts it. Send it to stderr.
    juice_set_log_handler([](juice_log_level_t, const char *message) { fprintf(stderr, "libjuice: %s\n", message); });
    juice_set_log_level(getenv("BA_ICE_DEBUG") ? JUICE_LOG_LEVEL_DEBUG : JUICE_LOG_LEVEL_WARN);
}

Ice::~Ice() {
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto &[id, conn] : conns_) juice_destroy(conn->agent);
    conns_.clear();
}

void Ice::connect(ConnId id, const json &config) {
    auto conn = std::make_unique<Conn>();
    conn->ice = this, conn->id = id;
    juice_config_t c{};
    c.concurrency_mode = JUICE_CONCURRENCY_MODE_POLL;  // one libjuice thread for every connection
    std::string bind_address;
    if (config.contains("bind_address")) {
        bind_address = config.at("bind_address").get<std::string>();
        c.bind_address = bind_address.c_str();
    }
    std::string stun_host;
    if (config.contains("stun") && config["stun"].is_array()) {
        stun_host = config["stun"].at(0).get<std::string>();
        c.stun_server_host = stun_host.c_str();
        c.stun_server_port = config["stun"].at(1).get<uint16_t>();
    }
    std::vector<std::string> strings;
    std::vector<juice_turn_server_t> turn;
    if (config.contains("turn")) {
        strings.reserve(config["turn"].size() * 3);
        for (const auto &t : config["turn"]) {
            strings.push_back(t.at(0)), strings.push_back(t.at(2)), strings.push_back(t.at(3));
            juice_turn_server_t server{};
            server.host = strings[strings.size() - 3].c_str();
            server.port = t.at(1).get<uint16_t>();
            server.username = strings[strings.size() - 2].c_str();
            server.password = strings.back().c_str();
            turn.push_back(server);
        }
        c.turn_servers = turn.data();
        c.turn_servers_count = int(turn.size());
    }
    c.cb_state_changed = on_state, c.cb_gathering_done = on_gathered, c.cb_recv = on_recv;
    c.cb_candidate = on_candidate;
    c.user_ptr = conn.get();
    conn->agent = juice_create(&c);
    if (!conn->agent) fail("ICE connection could not be created");
    Conn *raw = conn.get();
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (conns_.count(id)) fail("ICE connection already exists");
        conns_[id] = std::move(conn);
    }
    if (juice_gather_candidates(raw->agent)) fail("ICE gathering failed to start");
}

void Ice::set_remote(ConnId id, const std::string &description) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = conns_.find(id);
    if (it == conns_.end()) fail("no such ICE connection");
    Conn &conn = *it->second;
    if (juice_set_remote_description(conn.agent, description.c_str())) fail("invalid ICE description");
    // libjuice ignores repeated descriptions with the same credentials.
    // Add only their new candidates, until the peer signals completion.
    std::istringstream lines(description);
    std::string line;
    while (std::getline(lines, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        // The wire format renumbers foundations when candidate priorities change.
        // Match the candidate attributes, not that unstable number.
        if (line.rfind("a=candidate:", 0) == 0 && line.find(' ') != std::string::npos &&
            conn.remote_candidates.insert(line.substr(line.find(' '))).second && conn.remote_set) {
            if (juice_add_remote_candidate(conn.agent, line.c_str())) fail("invalid ICE candidate");
        }
    }
    conn.remote_set = true;
    if (description.find("a=end-of-candidates") != std::string::npos)
        juice_set_remote_gathering_done(conn.agent);
}

json Ice::Conn::stats() const {
    return {{"conn", id}, {"audio_sent", audio_sent}, {"audio_send_errors", audio_send_errors}};
}

json Ice::close(ConnId id) {
    std::unique_ptr<Conn> conn;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = conns_.find(id);
        if (it == conns_.end()) return nullptr;
        conn = std::move(it->second);
        conns_.erase(it);
    }
    // juice_destroy joins the agent's resolver thread (libjuice agent.c). With
    // the network just gone a STUN/TURN host lookup takes seconds, and every
    // engine command waited behind this one (iPhone, 2026-11-30). Destroy it
    // aside: the connection is already out of the map, so nothing sends on it,
    // and Erlang ignores late events for a connection it closed.
    auto stats = conn->stats();
    std::thread([c = std::move(conn)] { juice_destroy(c->agent); }).detach();
    return stats;
}

void Ice::close_all() {
    std::map<ConnId, std::unique_ptr<Conn>> all;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        all.swap(conns_);
    }
    for (auto &[id, conn] : all) juice_destroy(conn->agent);
}

bool Ice::send(ConnId id, const uint8_t *data, size_t size, bool audio) {
    if (id == LocalConn) {
        // The packet thread's own sender: no lock, no wake; read this turn.
        if (size > sizeof(Inbound::data) || local_.size() >= Slots) return ++dropped_, false;
        Inbound &in = local_.emplace_back();
        in.conn = id, in.size = uint16_t(size), in.host_ns = host_now_ns();
        memcpy(in.data, data, size);
        return true;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = conns_.find(id);
    if (it == conns_.end()) return false;
    Conn &conn = *it->second;
    const bool sent = juice_send(conn.agent, reinterpret_cast<const char *>(data), size) == 0;
    if (sent) sent_bytes_.fetch_add(size, std::memory_order_relaxed);
    if (audio) {
        if (sent) ++conn.audio_sent;
        else ++conn.audio_send_errors;
    }
    return sent;
}

json Ice::connection_stats() {
    std::lock_guard<std::mutex> lock(mutex_);
    json rows = json::array();
    for (const auto &[id, conn] : conns_) rows.push_back(conn->stats());
    return rows;
}

bool Ice::pop(Inbound &out) {
    const uint64_t r = read_.load(std::memory_order_relaxed);
    if (r == written_.load(std::memory_order_acquire)) return false;
    out = (*queue_)[r % Slots];
    read_.store(r + 1, std::memory_order_release);
    return true;
}

bool Ice::pop_local(Inbound &out) {
    if (local_.empty()) return false;
    out = local_.front();
    local_.pop_front();
    return true;
}

// Only libjuice's one poll thread pushes: a lock-free single-producer ring.
void Ice::push(ConnId id, const char *data, size_t size) {
    const uint64_t arrived = host_now_ns();
    const uint64_t w = written_.load(std::memory_order_relaxed);
    if (size > sizeof(Inbound::data) || w - read_.load(std::memory_order_acquire) >= Slots) return void(++dropped_);
    auto &slot = (*queue_)[w % Slots];
    slot.conn = id, slot.size = uint16_t(size), slot.host_ns = arrived;
    memcpy(slot.data, data, size);
    written_.store(w + 1, std::memory_order_release);
    wake_counts_[network].fetch_add(1, std::memory_order_relaxed);
    if (batch_media_.load(std::memory_order_acquire) && is_rtp_media(slot.data, int(size))) {
        // A busy receiver may shorten the window; never wait for a full queue.
        if (w + 1 - read_.load(std::memory_order_acquire) < Slots / 2) {
            deferred_media_.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        pressure_wakes_.fetch_add(1, std::memory_order_relaxed);
    }
    wake_.signal();
}

void Ice::wake(WakeReason reason) noexcept {
    wake_counts_[reason].fetch_add(1, std::memory_order_relaxed);
    wake_.signal();
}

json Ice::wake_counts() const {
    return {{"network", wake_counts_[network].load()}, {"capture", wake_counts_[capture].load()}, {"control", wake_counts_[control].load()}};
}

json Ice::queue_stats() const {
    return {{"batching", batch_media_.load()}, {"deferred_media", deferred_media_.load()},
            {"pressure_wakes", pressure_wakes_.load()}, {"dropped", dropped_.load()}};
}

void Ice::on_recv(juice_agent_t *, const char *data, size_t size, void *user) {
    auto *conn = static_cast<Conn *>(user);
    conn->ice->received_bytes_.fetch_add(size, std::memory_order_relaxed);
    conn->ice->push(conn->id, data, size);
}

void Ice::on_gathered(juice_agent_t *agent, void *user) {
    describe(agent, static_cast<Conn *>(user));
}

void Ice::on_candidate(juice_agent_t *agent, const char *, void *user) {
    describe(agent, static_cast<Conn *>(user));
}

void Ice::describe(juice_agent_t *agent, Conn *conn) {
    char description[JUICE_MAX_SDP_STRING_LEN];
    if (juice_get_local_description(agent, description, sizeof(description))) return;
    if (conn->local_description == description) return;
    conn->local_description = description;
    emit_context(conn->ice->context, {{"event", "ice_description"}, {"conn", conn->id}, {"description", description}});
}

// The chosen path, by candidate type: host (same network), srflx/prflx
// (through NATs), relay (through TURN).
void Ice::on_state(juice_agent_t *agent, juice_state_t state, void *user) {
    json event = {{"event", "ice_state"}, {"conn", static_cast<Conn *>(user)->id}, {"state", state_name(state)}};
    if (state == JUICE_STATE_CONNECTED || state == JUICE_STATE_COMPLETED) {
        char local[JUICE_MAX_CANDIDATE_SDP_STRING_LEN], remote[JUICE_MAX_CANDIDATE_SDP_STRING_LEN];
        if (!juice_get_selected_candidates(agent, local, sizeof(local), remote, sizeof(remote)))
            event["local"] = candidate_type(local), event["remote"] = candidate_type(remote);
        char local_address[JUICE_MAX_ADDRESS_STRING_LEN], remote_address[JUICE_MAX_ADDRESS_STRING_LEN];
        if (!juice_get_selected_addresses(agent, local_address, sizeof(local_address), remote_address, sizeof(remote_address)))
            event["remote_address"] = remote_address;
    }
    emit_context(static_cast<Conn *>(user)->ice->context, std::move(event));
}
}  // namespace ba
