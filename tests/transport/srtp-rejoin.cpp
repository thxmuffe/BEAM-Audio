#include <cmath>
// No audio devices or network: exercise the real SRTP construction,
// initial-index handoff and duplicate observations.
#include "transport/net.h"
#include "transport/receiver.h"

#include <array>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <vector>

// The receive path needs neither a running engine nor an ICE connection in this test.
namespace ba {
uint64_t test_now = 0;
uint64_t host_now_ns() { return test_now; }
void emit(const json &) {}
}

namespace {
constexpr uint32_t Ssrc = 12345;
const std::string Key(30, 'x');  // test material only
struct Packet {
    uint64_t index;
    std::array<uint8_t, 128> bytes;
    int size;
};
void check(bool condition, const char *message) {
    if (!condition) throw std::runtime_error(message);
}
srtp_err_status_t receive(srtp_t receiver, const Packet &p) {
    auto bytes = p.bytes;
    int size = p.size;
    return srtp_unprotect(receiver, bytes.data(), &size);
}
void rejoin(const Packet &p, uint64_t reference) {
    auto receiver = ba::make_srtp(Ssrc, Key);
    check(ba::prime_srtp(receiver, Ssrc, reference, ba::read16(p.bytes.data() + 2)), "could not prime SRTP");
    check(receive(receiver, p) == srtp_err_status_ok, "rejoined packet did not authenticate");
    const auto replay = receive(receiver, p);
    check(replay == srtp_err_status_replay_fail || replay == srtp_err_status_replay_old, "replay was accepted");
    srtp_dealloc(receiver);
}

void check_replay_reasons(const Packet &recent, const Packet &old) {
    auto receiver = ba::make_srtp(Ssrc, Key);
    check(ba::prime_srtp(receiver, Ssrc, recent.index, ba::read16(recent.bytes.data() + 2)),
          "could not prime SRTP for the replay check");
    check(receive(receiver, recent) == srtp_err_status_ok, "first copy did not authenticate");
    // SRTP sees only the packet and the stream context. A repeat on the
    // same connection and a copy on another connection look identical here.
    check(receive(receiver, recent) == srtp_err_status_replay_fail,
          "repeat inside the replay window should be classified as a replay");
    check(receive(receiver, old) == srtp_err_status_replay_old,
          "unseen packet outside the replay window should be classified as old");
    srtp_dealloc(receiver);
}

void check_duplicate_observations(const Packet &recent, const Packet &old) {
    using Reason = ba::DuplicateObservation::Reason;
    ba::Clock clock;
    clock.update(0, 0, 0);
    ba::Receiver receiver({{"ssrc", Ssrc}, {"key", Key}, {"packet_index", recent.index},
                         {"rate", 48000}, {"position", 0}, {"delay_ms", 100}}, clock);
    auto arrive = [&](const Packet &p, ba::ConnId conn, uint64_t time, bool expected_accepted) {
        ba::DuplicateObservation result;
        check(receiver.receive(p.bytes.data(), p.size, conn, time, result) == expected_accepted,
              "incorrect packet acceptance result");
        return result;
    };
    check(arrive(recent, 3, 10, true).reason == Reason::none, "first copy reported as a duplicate");
    check(receiver.packet_index() == recent.index && receiver.position() == recent.index * 192,
          "forwarder did not retain the current stream position");
    const auto same = arrive(recent, 3, 11, false);
    check(same.reason == Reason::replay && same.matched && same.first_conn == same.conn,
          "same-connection retransmission lost its origin");
    const auto other = arrive(recent, 7, 12, false);
    check(other.reason == Reason::replay && other.matched && other.ssrc == Ssrc &&
          other.conn == 7 && other.first_conn == 3 && other.first_arrival_ns == 10 && other.arrival_ns == 12 &&
          other.sequence == uint16_t(recent.index) && other.timestamp == recent.index * 192 && other.size == recent.size,
          "duplicate from a second connection lost its metadata");
    const auto late = arrive(old, 7, 13, false);
    check(late.reason == Reason::too_old && !late.matched, "an unseen old packet was reported as a confirmed copy");

    auto reporter = ba::make_srtp(Ssrc, Key);
    uint8_t report[ba::SenderReport + SRTP_MAX_TRAILER_LEN];
    ba::write_report(report, {Ssrc, 123, 1700000000000000000ll}, 1, 4);
    int report_size = ba::SenderReport;
    check(srtp_protect_rtcp(reporter, report, &report_size) == srtp_err_status_ok, "protect report failed");
    check(receiver.receive_report(report, report_size, 1), "authenticated report rejected");
    check(!receiver.receive_report(report, report_size, 1), "duplicate report accepted");
    srtp_dealloc(reporter);
}
}  // namespace

void check_packet_wake() {
    using namespace std::chrono;
    ba::PacketWake wake;
    check(!wake.wait(milliseconds(1)), "empty wait did not time out");
    for (int i = 0; i < 1000; ++i) wake.signal();
    check(wake.wait(milliseconds(100)), "notification before wait was lost");
    check(!wake.wait(milliseconds(1)), "notifications did not coalesce");
    std::thread producer([&] { std::this_thread::sleep_for(milliseconds(10)); wake.signal(); });
    const bool signalled = wake.wait(milliseconds(500));
    producer.join();
    check(signalled, "notification did not interrupt a sleeping worker");
}

void check_report_volume() {
    uint8_t packet[ba::SenderReport]{};
    ba::Report out;
    ba::write_report(packet, {Ssrc, 192, 1000000000, 0.25f}, 1, 4);
    check(ba::parse_report(packet, ba::SenderReport, out) && std::fabs(out.volume - 0.25f) < 1e-4f && out.timestamp == 192,
          "the report lost the stream's volume");
    check(ba::parse_report(packet, ba::PlainReport, out) && out.volume == 1.0f, "an older sender's report is not at full volume");
}

void check_media_batching() {
    using namespace std::chrono;
    ba::Ice ice;
    uint8_t packet[ba::SenderReport]{};
    ba::write_rtp(packet, 1, 192, Ssrc);
    ice.batch_media(true);
    ice.push(3, reinterpret_cast<const char *>(packet), sizeof(packet));
    check(!ice.wait(milliseconds(1)), "ordinary RTP interrupted a media batch");
    ba::Ice::Inbound in;
    check(ice.pop(in) && in.conn == 3 && in.host_ns == 0 && in.data[1] == 96,
          "batching lost packet bytes, origin or arrival time");
    ba::write_report(packet, {Ssrc, 192, 1000000000}, 1, 4);
    ice.push(3, reinterpret_cast<const char *>(packet), sizeof(packet));
    check(ice.wait(milliseconds(100)) && ice.pop(in), "timing report waited for a batch");
    memcpy(packet, "BANK", 4);
    ice.push(3, reinterpret_cast<const char *>(packet), sizeof(packet));
    check(ice.wait(milliseconds(100)) && ice.pop(in), "recovery request waited for a batch");
    ice.wake(ba::Ice::control);
    check(ice.wait(milliseconds(100)), "control command waited for a batch");
    ice.wake(ba::Ice::capture);
    check(ice.wait(milliseconds(100)), "capture waited for a receive batch");
    ba::write_rtp(packet, 2, 384, Ssrc);
    ice.batch_media(false);  // pending recovery / a short Response time
    ice.push(3, reinterpret_cast<const char *>(packet), sizeof(packet));
    check(ice.wait(milliseconds(100)) && ice.pop(in), "urgent RTP repair did not wake immediately");
    ice.batch_media(true);
    for (int i = 0; i < 512; ++i) ice.push(3, reinterpret_cast<const char *>(packet), sizeof(packet));
    check(ice.wait(milliseconds(100)), "queue pressure did not interrupt batching");
    for (int i = 0; i < 512; ++i) check(ice.pop(in), "pressure wake lost queued media");
    check(ice.queue_stats().at("deferred_media") > 0 && ice.queue_stats().at("pressure_wakes") > 0 &&
          ice.queue_stats().at("dropped") == 0, "batching queue accounting");
}

void check_arrival_recovery() {
    ba::Arrival arrival(48000);
    for (unsigned i = 0; i <= 100; ++i) arrival.received(uint16_t(65500 + i), 1000000000ull + i * 4000000ull, 1);
    const auto stats = arrival.status(1400000000, 200);
    check(stats.at("samples") == 100 && stats.at("mean_interval_ms") == 4.0, "arrival cadence measurement");
    check(arrival.wait_ns(1400000000, 200, 1e30) == 20000000, "wait must be half the 40 ms threshold");
    check(arrival.wait_ns(1400000000, 20, 1e30) == 2000000, "batching must not impose a 20 ms Response-time floor");
    check(arrival.wait_ns(1435000000, 200, 1e30) == 5000000, "wait crossed the recovery deadline");
    check(arrival.wait_ns(1440000000, 200, 1e30) == 2000000, "overdue stream lost its recovery polling");
    check(arrival.wait_ns(1400000000, 5000, 1e30) == 500000000, "long response did not permit a longer wait");
    check(arrival.wait_ns(1400000000, 200, 10000000) == 10000000, "playback budget did not shorten wait");
    check(arrival.overdue(1415000000, 200) == 0, "ordinary packet jitter triggered recovery");
    check(!arrival.stalled(1450000000, 200) && arrival.stalled(1480000000, 200), "primary stall threshold");
    check(arrival.overdue(1403000000, 200, 0) == 0 && arrival.overdue(1404000000, 200, 0) == 1,
          "exhausted deadline caused requests for not-yet-produced packets");
    check(arrival.overdue(1440000000, 200) == 1, "silence did not predict missing tail");
    check(arrival.overdue(6400000000ull, 200) > 1200, "prediction stopped during a five-second interruption");
    check(arrival.overdue(2399000000ull, 5000) == 0 && arrival.overdue(2400000000ull, 5000) == 1,
          "five-second response did not wait one second");
    ba::Arrival configured(48000, 0.1);
    for (unsigned i = 0; i <= 32; ++i) configured.received(uint16_t(i), 1000000000ull + i * 4000000ull, 1);
    check(configured.overdue(1147000000, 200) == 0 && configured.overdue(1148000000, 200) == 1,
          "configured fraction not used");
    ba::Arrival zero(48000, 0.0), one(48000, 1.0);
    for (unsigned i = 0; i <= 32; ++i) {
        zero.received(uint16_t(i), 1000000000ull + i * 4000000ull, 1);
        one.received(uint16_t(i), 1000000000ull + i * 4000000ull, 1);
    }
    check(zero.overdue(1131000000, 200) == 0 && zero.overdue(1132000000, 200) == 1,
          "zero fraction must still wait for an expected packet");
    check(zero.wait_ns(1128000000, 200, 1e30) == 2000000, "zero fraction must retain normal polling");
    check(one.overdue(1327000000, 200) == 0 && one.overdue(1328000000, 200) == 1,
          "one fraction must apply the whole response time");
    ba::LossTracker loss;
    check(loss.received(65535), "first packet");
    check(loss.expect(65535, 2) == 2, "missing tail was not registered across wrap");
    check(loss.expect(65535, 2) == 0, "tail registered twice");
    uint8_t nack[ba::NackHeader + 2 * ba::MaxNack];
    check(loss.due(Ssrc, nack, 0, 2) == ba::NackHeader + 4, "predicted packets did not trigger NACK");
    check(loss.received(0) && loss.recovered() == 1, "predicted packet not counted as recovered");
    check(loss.received(1) && loss.recovered() == 2, "second predicted packet not recovered");
    check(loss.expect(65535, 2) == 0, "already received tail requested again");
    check(loss.received(4), "newest packet");
    check(loss.due(Ssrc, nack, 0, 2) == ba::NackHeader + 4, "normal gap recovery regressed");
    check(!loss.received(2) && loss.recovered() == 3, "out-of-order gap not recovered");
    auto later = std::chrono::steady_clock::now() + std::chrono::milliseconds(31);
    check(loss.due(Ssrc, nack, 1, 2, 30, 200, {}, later) > 0, "backup not asked");
    later += std::chrono::milliseconds(31);
    check(loss.due(Ssrc, nack, 0, 2, 30, 200, {}, later) > 0, "missing packet not retried on next round");
    check(loss.due(Ssrc, nack, 1, 2, 30, 200, [](uint16_t) { return 0; }, later) == 0,
          "expired playback packet requested");
    check(loss.diagnostics.snapshot().at("recovery_deadline").at("count") > 0, "recovery expiry not diagnosed");
    check(loss.diagnostics.snapshot().at("recovery_requested").at("count") > 0, "recovery requests not diagnosed");

    ba::LossTracker tail;
    tail.received(65534);
    check(tail.expect(65534, 2) == 2, "expected two predicted packets");
    tail.due(Ssrc, nack, 0, 1, 30, 200, [](uint16_t) { return 0; });
    for (int i = 0; i < 100; ++i)
        check(tail.expect(65534, 2) == 0, "expired tail was scheduled again");
    check(tail.expect(65534, 3) == 1, "new prediction suppressed after wrap");
    check(tail.received(2) && tail.due(Ssrc, nack, 0, 1) == ba::NackHeader + 2,
          "real gap resurrected expired predictions");
    check(tail.diagnostics.snapshot().at("packet_gap").at("count") == 3, "gap count includes repeats");
    check(!tail.received(1) && tail.recovered() == 1, "live recovery failed after expiry");
}

// A single delay step, followed by uninterrupted 4 ms packets. Before
// the fix every later primary packet was misclassified as a repair.
void check_primary_progress() {
    ba::Clock clock;
    clock.update(0, 0, 0);
    ba::Ice ice;
    ba::Receiver r({{"ssrc", Ssrc}, {"key", Key}, {"packet_index", 0},
                    {"rate", 48000}, {"position", 0}, {"delay_ms", 200}}, clock);
    r.set_upstreams({1, 2}, 1);
    check(!r.stalled_input(ba::test_now + 1000000000), "primary given no startup grace");
    r.set_upstreams({1, 2}, 1);
    check(r.stalled_input(ba::test_now + 2100000000) == 1, "silent initial primary went unnoticed");
    ba::test_now += 2200000000;
    auto sender = ba::make_srtp(Ssrc, Key);
    unsigned i = 0;
    auto deliver = [&](ba::ConnId conn) {
        ba::test_now += 4000000;
        r.send_nacks(ice);
        Packet p{i, {}, 16};
        ba::write_rtp(p.bytes.data(), uint16_t(i), i * 192, Ssrc);
        check(srtp_protect(sender, p.bytes.data(), &p.size) == srtp_err_status_ok, "protect failed");
        ba::DuplicateObservation observation;
        check(r.receive(p.bytes.data(), p.size, conn, ba::test_now, observation), "packet rejected");
        ++i;
    };
    for (int j = 0; j < 50; ++j) deliver(1);
    ba::test_now += 60000000;
    for (int j = 0; j < 1000; ++j) deliver(1);
    auto status = r.stream_status();
    check(status["arrival"]["gap_ms"] == 0 && !r.stalled_input(ba::test_now), "false primary stall");
    check(status["retry_requests"] > 0 && status["retry_requests"] < 20, "repeated tail requests");
    ba::test_now += 100000000;
    deliver(2);
    check(r.source_conn() == 1 && r.stalled_input(ba::test_now), "standby masked a real stall");
    r.set_upstreams({1, 2}, 2);
    ba::test_now += 300000000;
    check(!r.stalled_input(ba::test_now), "old stall attributed to a newly selected backup");
    ba::test_now += 1800000000;
    check(r.stalled_input(ba::test_now) == 2, "silent backup did not report its own connection");
    deliver(2);
    check(r.source_conn() == 2 && r.stream_status()["arrival"]["gap_ms"] == 0, "promotion lost progress");
    check(r.stalled_input(ba::test_now + 2100000000) == 2, "stall before jitter training was missed");
    srtp_dealloc(sender);
    ba::test_now = 0;
}

int main() {
    try {
        check_packet_wake();
        check_report_volume();
    check_media_batching();
        check_arrival_recovery();
        check(srtp_init() == srtp_err_status_ok, "SRTP init failed");
        check_primary_progress();
        auto sender = ba::make_srtp(Ssrc, Key);
        std::vector<Packet> saved;
        for (uint32_t i = 0; i <= 196615; ++i) {
            Packet p{i, {}, 16};
            ba::write_rtp(p.bytes.data(), uint16_t(i), i * 192, Ssrc);
            std::memcpy(p.bytes.data() + 12, "test", 4);
            check(srtp_protect(sender, p.bytes.data(), &p.size) == srtp_err_status_ok, "protect failed");
            if (i == 0 || i == 60000 || i == 65535 || i == 65536 || i == 131072 || i == 196615) saved.push_back(p);
        }
        auto unseeded = ba::make_srtp(Ssrc, Key);
        check(receive(unseeded, saved.back()) == srtp_err_status_auth_fail, "baseline did not reproduce the bug");
        srtp_dealloc(unseeded);
        for (const auto &p : saved) rejoin(p, p.index);
        rejoin(saved[3], 65535);   // wrap after the signed setup reference
        rejoin(saved[2], 65536);   // first arrival is from just before that wrap
        rejoin(saved[4], 131071);  // another wrap during setup

        check_replay_reasons(saved[2], saved[1]);  // same rollover counter; older packet never received
        check_duplicate_observations(saved[2], saved[1]);
        auto receiver = ba::make_srtp(Ssrc, Key);
        Packet forged = saved.back();
        forged.bytes[12] ^= 1;
        check(ba::prime_srtp(receiver, Ssrc, forged.index, ba::read16(forged.bytes.data() + 2)), "prime forged packet");
        check(receive(receiver, forged) == srtp_err_status_auth_fail, "forged packet was accepted");
        check(ba::prime_srtp(receiver, Ssrc, saved.back().index, ba::read16(saved.back().bytes.data() + 2)), "re-prime failed");
        check(receive(receiver, saved.back()) == srtp_err_status_ok, "forged first packet poisoned the receiver");
        srtp_dealloc(receiver);
        srtp_dealloc(sender);
        srtp_shutdown();
        std::cout << "PASS: SRTP late join, wrap, authentication, and duplicate observations on one or two connections\n";
        return 0;
    } catch (const std::exception &e) {
        std::cerr << "FAIL: " << e.what() << '\n';
        return 1;
    }
}
