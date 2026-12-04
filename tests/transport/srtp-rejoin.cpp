// No audio devices or network: exercise the real SRTP construction,
// initial-index handoff and duplicate observations.
#include "net.h"
#include "receiver.h"

#include <array>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <vector>

// The receive path needs neither a running engine nor an ICE connection in this test.
namespace ba {
uint64_t host_now_ns() { return 0; }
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
    check(receiver.receive_report(report, report_size), "authenticated report rejected");
    check(!receiver.receive_report(report, report_size), "duplicate report accepted");
    srtp_dealloc(reporter);
}
}  // namespace

int main() {
    try {
        check(srtp_init() == srtp_err_status_ok, "SRTP init failed");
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
