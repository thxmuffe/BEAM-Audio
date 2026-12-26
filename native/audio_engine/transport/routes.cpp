#include "../engine/session.h"

namespace ba {
// ICE connections: Erlang names them, carries their descriptions, routes.
json Engine::connect(const json &c) {
    ice.connect(c.at("conn"), c);
    return json::object();
}

// The ICE connections (one per receiver) a capture is sent on.
json Engine::route(uint32_t ssrc, std::vector<ConnId> conns, std::vector<ConnId> standby) {
    on_packet_thread([&] {
        Sender *s = find_sender(ssrc);
        if (!s) fail("no such capture stream");
        s->set_routes(std::move(conns), std::move(standby));
    });
    return json::object();
}

// All recovery inputs, including held connections, and the selected primary.
json Engine::upstreams(uint32_t ssrc, std::vector<ConnId> conns, ConnId primary) {
    on_packet_thread([&] {
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) return s->set_upstreams(std::move(conns), primary);
        fail("no such receiver stream");
    });
    return json::object();
}

json Engine::forward_route(uint32_t ssrc, const std::string &owner, std::vector<ConnId> conns, std::vector<ConnId> standby) {
    if (!owner.empty() && !conns.empty()) {
        auto owners = speaker_owners.find(ssrc);
        if (owners == speaker_owners.end() || !owners->second.count(owner)) fail("no such speaker owner");
    }
    on_packet_thread([&] {
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                s->set_routes(owner, std::move(conns), std::move(standby));
                return;
            }
        fail("no such receiver stream");
    });
    return json::object();
}

json Engine::receiver_index(uint32_t ssrc) {
    json result;
    on_packet_thread([&] {
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                if (!s->fresh(host_now_ns())) fail("receiver has no fresh authenticated media");
                result = {{"packet_index", s->packet_index()}, {"position", s->position()}};
                return;
            }
        fail("no such receiver stream");
    });
    return result;
}
}  // namespace ba
