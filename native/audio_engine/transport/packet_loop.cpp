#include "../engine/session.h"
#include "net.h"
#include <future>

namespace ba {
// Runs fn on the packet thread and waits: packet-thread state is never shared.
void Engine::on_packet_thread(std::function<void()> fn) {
    auto done = std::make_shared<std::promise<void>>();
    auto result = done->get_future();
    {
        std::lock_guard<std::mutex> lock(task_mutex);
        tasks.push_back([fn = std::move(fn), done] {
            try {
                fn();
                done->set_value();
            } catch (...) {
                done->set_exception(std::current_exception());
            }
        });
    }
    ice.wake(Ice::control);
    result.get();
}

json Engine::packet_worker_stats() const {
    return {{"experiment", packet_wait_experiment.load()}, {"host_ns", host_now_ns()}, {"turns", packet_turns},
            {"timeouts", packet_timeouts}, {"signalled", packet_signals},
            {"wait_ms", double(packet_wait_ns) / 1e6}, {"work_ms", double(packet_work_ns) / 1e6},
            {"max_wait_ms", double(packet_max_wait_ns) / 1e6},
            {"max_overshoot_ms", double(packet_max_overshoot_ns) / 1e6},
            {"wait_limit_ms", double(packet_wait_limit_ns) / 1e6}, {"notifications", ice.wake_counts()},
            {"batch_ms", packet_batch_ms}, {"media_packets", media_packets}, {"media_batches", media_batches},
            {"max_batch_packets", media_max_batch},
            {"media_queue_ms", double(media_queue_ns) / 1e6},
            {"mean_media_queue_ms", media_packets ? double(media_queue_ns) / media_packets / 1e6 : 0},
            {"max_media_queue_ms", double(media_max_queue_ns) / 1e6}, {"network_queue", ice.queue_stats()}};
}

void Engine::packet_loop() {
    uint64_t turn_at = host_now_ns();
    uint64_t intentional_wait = 0;
    for (;;) {
        const uint64_t turn = host_now_ns();
        // Expected idle time is not a stall; processing and timeout
        // overshoot still count, including an OS/debugger suspension.
        packet_gap_ns.store(std::max(packet_gap_ns.load(std::memory_order_relaxed), turn - turn_at - intentional_wait), std::memory_order_relaxed);
        turn_at = turn;
        ++packet_turns;
        std::deque<std::function<void()>> run;
        {
            std::lock_guard<std::mutex> lock(task_mutex);
            run.swap(tasks);
        }
        for (auto &task : run) task();
        const auto now = std::chrono::steady_clock::now();
        while (!retired.empty() && retired.front().first <= now) retired.front().second(), retired.pop_front();
        if (stopping.load()) return;
        uint64_t batch = 0;
        for (Ice::Inbound in; ice.pop(in);) {
            if (is_rtp_media(in.data, in.size)) {
                const uint64_t queued = host_now_ns() - in.host_ns;
                ++batch, ++media_packets, media_queue_ns += queued;
                media_max_queue_ns = std::max(media_max_queue_ns, queued);
            }
            receive(in.data, in.size, in.conn, in.host_ns);
        }
        if (batch) ++media_batches, media_max_batch = std::max(media_max_batch, batch);
        for (auto &slot : receivers)
            if (Receiver *s = slot.load()) {
                s->send_nacks(ice), s->send_probe(ice);
                if (const ConnId stalled = s->stalled_input(host_now_ns())) {
                    DuplicateObservation event;
                    event.reason = DuplicateObservation::Reason::stalled;
                    event.ssrc = s->ssrc(), event.conn = stalled;
                    event.arrival_ns = s->primary_progress_ns();
                    duplicates.push(event);
                }
            }
        for (int i = 0; i < MaxCaptures; ++i)
            if (Sender *s = senders[i].load()) s->drain(capture_rings[i], clock);
        for (Ice::Inbound in; ice.pop_local(in);) receive(in.data, in.size, in.conn, in.host_ns);
        const uint64_t before_wait = host_now_ns();
        uint64_t limit = 2000000;
        bool batching = false;
        if (packet_wait_experiment.load(std::memory_order_relaxed)) {
            limit = 1000000000;  // no streams: the reporter/commands still wake us
            for (auto &slot : receivers)
                if (Receiver *s = slot.load()) {
                    limit = std::min(limit, s->packet_wait_ns(before_wait));
                    batching = packet_batch_ms > 0;
                }
            if (batching) limit = std::min(limit, uint64_t(packet_batch_ms) * 1000000);
        }
        // Pending repairs already cap the wait at 2 ms: RTP repairs then
        // wake immediately, just like NACKs, clock probes and commands.
        ice.batch_media(batching && limit > 2000000);
        if (!retired.empty()) {
            const auto remaining = std::chrono::duration_cast<std::chrono::nanoseconds>(retired.front().first - std::chrono::steady_clock::now()).count();
            limit = std::min(limit, uint64_t(std::max<int64_t>(0, remaining)));
        }
        packet_wait_limit_ns = limit;
        packet_work_ns += before_wait - turn;
        const bool signalled = ice.wait(std::chrono::nanoseconds(limit));
        const uint64_t waited = host_now_ns() - before_wait;
        intentional_wait = std::min(waited, limit);
        packet_wait_ns += waited;
        packet_max_wait_ns = std::max(packet_max_wait_ns, waited);
        packet_max_overshoot_ns = std::max(packet_max_overshoot_ns, waited - intentional_wait);
        if (signalled) ++packet_signals;
        else ++packet_timeouts;
    }
}

// A packet from an ICE connection: a NACK or clock query for one of our
// captures, or media, a sender report or a clock answer for one of our
// receivers (by SSRC: streams from many senders mix here). arrived: host ns.
void Engine::receive(uint8_t *packet, int size, ConnId from, uint64_t arrived) {
    uint32_t ssrc = 0;
    const uint8_t *seqs = nullptr;
    int count = 0;
    if (parse_nack(packet, size, ssrc, seqs, count)) {
        if (Sender *s = find_sender(ssrc)) s->retransmit(seqs, count, from);
        else for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                s->retransmit(ice, seqs, count, from);
                break;
            }
        return;
    }
    if (Stamp t1, t2, t3; parse_probe_query(packet, size, ssrc, t1)) {
        // Answer at once, to this stream's receivers only.
        Sender *s = find_sender(ssrc);
        if (!s) {
            for (auto &slot : receivers)
                if (Receiver *r = slot.load(); r && r->ssrc() == ssrc) {
                    r->forward_probe_query(ice, packet, size, from, t1);
                    return;
                }
            return;
        }
        t2.host = int64_t(arrived), t3.host = int64_t(host_now_ns());
        if (!s || !s->serves(from) || !clock.map(uint64_t(t2.host), t2.session) || !clock.map(uint64_t(t3.host), t3.session)) return;
        uint8_t reply[ProbeReply];
        write_probe_reply(reply, ssrc, t1, t2, t3);
        ice.send(from, reply, sizeof(reply));
        return;
    }
    if (Stamp t1, t2, t3, t4{int64_t(arrived), 0}; parse_probe_reply(packet, size, ssrc, t1, t2, t3)) {
        if (!clock.map(arrived, t4.session)) return;
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                if (!s->forward_probe_reply(ice, packet, size, from, t1)) s->receive_probe(t1, t2, t3, t4);
                return;
            }
        return;
    }
    if (is_rtcp(packet, size)) {
        ssrc = read32(packet + 4);
        for (auto &slot : receivers)
            if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
                if (s->receive_report(packet, size, from)) {
                    s->follow_volume(session_volume);
                    s->forward(ice, packet, size, from, false);
                }
                return;
            }
        return;
    }
    if (!rtp_ssrc(packet, size, ssrc)) return;
    for (auto &slot : receivers)
        if (Receiver *s = slot.load(); s && s->ssrc() == ssrc) {
            DuplicateObservation observation;
            const ConnId previous = s->source_conn();
            if (s->receive(packet, size, from, arrived, observation)) {
                s->forward(ice, packet, size, from, true);
                if (previous != s->source_conn()) {
                    DuplicateObservation event;
                    event.reason = DuplicateObservation::Reason::source;
                    event.ssrc = s->ssrc(), event.conn = s->source_conn();
                    duplicates.push(event);
                }
            }
            if (observation.reason != DuplicateObservation::Reason::none) duplicates.push(observation);
            return;
        }
}

// Packet thread or control thread: senders only change on the packet thread.
Sender *Engine::find_sender(uint32_t ssrc) {
    for (auto &slot : senders)
        if (Sender *s = slot.load(); s && s->ssrc() == ssrc) return s;
    return nullptr;
}
}  // namespace ba
