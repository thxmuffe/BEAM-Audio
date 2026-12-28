// Packet formats on the wire: SRTP sessions and RTP headers. Connectivity
// (ICE, STUN, TURN) is in ice.h; lost-packet recovery in recovery.h.
#pragma once
#include <srtp2/srtp.h>

#include <cstdint>
#include <string>

#include "../engine/common.h"
#include "../clock/clock_probe.h"

namespace ba {
// AES-CM-128 / HMAC-SHA1-80 for one SSRC; key is the 30-byte master key+salt.
srtp_t make_srtp(uint32_t ssrc, const std::string &key);
// Before the first authenticated packet only: seed libsrtp from the sender's
// signed packet-index reference, including a wrap during connection setup.
bool prime_srtp(srtp_t session, uint32_t ssrc, uint64_t reference, uint16_t sequence);

constexpr int RtpHeader = 12;
struct Rtp {
    uint32_t ssrc = 0, timestamp = 0;
    uint16_t seq = 0;
    const uint8_t *payload = nullptr;
    size_t payload_size = 0;
};
inline uint16_t read16(const uint8_t *p) { return uint16_t(p[0] << 8 | p[1]); }
inline uint32_t read32(const uint8_t *p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }
// SSRC of an RTP packet before decryption (the header is not encrypted).
inline bool rtp_ssrc(const uint8_t *packet, int size, uint32_t &ssrc) {
    if (size < RtpHeader || (packet[0] >> 6) != 2) return false;
    ssrc = read32(packet + 8);
    return true;
}
// Parses a decrypted RTP packet: CSRCs, extension and padding are skipped.
bool parse_rtp(const uint8_t *packet, int size, Rtp &out);
// Writes a 12-byte header (version 2, payload type 96).
void write_rtp(uint8_t *packet, uint16_t seq, uint32_t timestamp, uint32_t ssrc);

// RTCP sender report (RFC 3550 6.4.1), the stream's timing: stream position
// `timestamp` is at Session time `session_ns` (UTC, carried as an NTP
// timestamp). Sent over SRTCP on the media connection (RFC 5761 muxing).
// A profile extension adds the stream's volume: the broadcaster's volume knob,
// 0 to 1. Every listener applies it when playing; the audio itself is sent
// unchanged. An older sender leaves it out (1), an older listener ignores it.
constexpr int SenderReport = 32, PlainReport = 28;
struct Report {
    uint32_t ssrc = 0, timestamp = 0;
    int64_t session_ns = 0;
    float volume = 1;
};
// An RTCP packet on a muxed connection: version 2, packet type 192-223.
inline bool is_rtcp(const uint8_t *packet, int size) { return size >= 8 && (packet[0] >> 6) == 2 && packet[1] >= 192 && packet[1] <= 223; }
// Scheduling hint only. Authentication and complete parsing still happen on
// the packet thread; control/timing packets must never wait for an audio batch.
inline bool is_rtp_media(const uint8_t *packet, int size) {
    uint32_t ssrc;
    return rtp_ssrc(packet, size, ssrc) && !is_rtcp(packet, size);
}
void write_report(uint8_t *packet, const Report &report, uint32_t packets, uint32_t octets);
// Parses a decrypted sender report.
bool parse_report(const uint8_t *packet, int size, Report &out);

// Two-way timing probe (PLAN "Playback clock", measurement step): a listener
// asks the stream's sender for its clocks on the media connection, as an NTP
// exchange. t1: the listener sends; t2: the sender receives; t3: the sender
// replies; t4: the listener receives. Each time is on the engine's host clock
// and on its Session clock (Erlang's UTC mapping), in nanoseconds.
//   Query: "BATQ" + SSRC(32) + t1 host(64) + t1 Session(64)
//   Reply: "BATR" + SSRC(32) + t1, t2 and t3, host and Session (64 each)
// Unauthenticated, like NACK: a forged packet only distorts this measurement.
constexpr int ProbeQuery = 24, ProbeReply = 56;
void write_probe_query(uint8_t *packet, uint32_t ssrc, Stamp t1);
bool parse_probe_query(const uint8_t *packet, int size, uint32_t &ssrc, Stamp &t1);
void write_probe_reply(uint8_t *packet, uint32_t ssrc, Stamp t1, Stamp t2, Stamp t3);
bool parse_probe_reply(const uint8_t *packet, int size, uint32_t &ssrc, Stamp &t1, Stamp &t2, Stamp &t3);
}  // namespace ba
