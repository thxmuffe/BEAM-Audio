// Packet formats on the wire: SRTP sessions and RTP headers. Connectivity
// (ICE, STUN, TURN) is in ice.h; lost-packet recovery in recovery.h.
#pragma once
#include <srtp2/srtp.h>

#include <cstdint>
#include <string>

#include "common.h"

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
constexpr int SenderReport = 28;
struct Report {
    uint32_t ssrc = 0, timestamp = 0;
    int64_t session_ns = 0;
};
// An RTCP packet on a muxed connection: version 2, packet type 192-223.
inline bool is_rtcp(const uint8_t *packet, int size) { return size >= 8 && (packet[0] >> 6) == 2 && packet[1] >= 192 && packet[1] <= 223; }
void write_report(uint8_t *packet, const Report &report, uint32_t packets, uint32_t octets);
// Parses a decrypted sender report.
bool parse_report(const uint8_t *packet, int size, Report &out);
}  // namespace ba
