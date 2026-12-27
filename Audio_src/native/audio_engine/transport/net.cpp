#include "net.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace ba {
bool prime_srtp(srtp_t session, uint32_t ssrc, uint64_t reference, uint16_t sequence) {
    const int64_t index = int64_t(reference) + int16_t(sequence - uint16_t(reference));
    return index >= 0 && srtp_set_stream_roc(session, ssrc, uint32_t(uint64_t(index) >> 16)) == srtp_err_status_ok;
}

srtp_t make_srtp(uint32_t ssrc, const std::string &key) {
    if (key.size() != SRTP_AES_ICM_128_KEY_LEN_WSALT) fail("SRTP key must be 30 bytes");
    srtp_policy_t policy;
    memset(&policy, 0, sizeof(policy));
    srtp_crypto_policy_set_aes_cm_128_hmac_sha1_80(&policy.rtp);
    srtp_crypto_policy_set_aes_cm_128_hmac_sha1_80(&policy.rtcp);
    policy.ssrc.type = ssrc_specific;
    policy.ssrc.value = ssrc;
    policy.key = reinterpret_cast<uint8_t *>(const_cast<char *>(key.data()));
    policy.window_size = 1024;
    policy.allow_repeat_tx = 1;  // retransmission resends identical packets
    srtp_t session = nullptr;
    if (srtp_create(&session, &policy) != srtp_err_status_ok) fail("srtp_create failed");
    return session;
}

bool parse_rtp(const uint8_t *packet, int size, Rtp &out) {
    if (!rtp_ssrc(packet, size, out.ssrc)) return false;
    int header = RtpHeader + 4 * (packet[0] & 0x0f);
    if (packet[0] & 0x10) {
        if (size < header + 4) return false;
        header += 4 + 4 * (int(packet[header + 2]) << 8 | packet[header + 3]);
    }
    if (packet[0] & 0x20) size -= packet[size - 1];
    if (size <= header) return false;
    out.timestamp = read32(packet + 4);
    out.seq = read16(packet + 2);
    out.payload = packet + header, out.payload_size = size_t(size - header);
    return true;
}

void write_rtp(uint8_t *packet, uint16_t seq, uint32_t timestamp, uint32_t ssrc) {
    packet[0] = 0x80, packet[1] = 96;
    packet[2] = uint8_t(seq >> 8), packet[3] = uint8_t(seq);
    for (int i = 0; i < 4; ++i) packet[4 + i] = uint8_t(timestamp >> (24 - 8 * i)), packet[8 + i] = uint8_t(ssrc >> (24 - 8 * i));
}

namespace {
constexpr uint64_t NtpUnix = 2208988800ull;  // seconds from 1900 to 1970
void put32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; ++i) p[i] = uint8_t(v >> (24 - 8 * i));
}
}  // namespace

void write_report(uint8_t *packet, const Report &r, uint32_t packets, uint32_t octets) {
    packet[0] = 0x80, packet[1] = 200, packet[2] = 0, packet[3] = SenderReport / 4 - 1;
    const uint64_t seconds = uint64_t(r.session_ns / 1000000000) + NtpUnix, nanos = uint64_t(r.session_ns % 1000000000);
    put32(packet + 4, r.ssrc), put32(packet + 8, uint32_t(seconds)), put32(packet + 12, uint32_t((nanos << 32) / 1000000000));
    put32(packet + 16, r.timestamp), put32(packet + 20, packets), put32(packet + 24, octets);
    put32(packet + 28, uint32_t(std::lround(std::clamp(r.volume, 0.0f, 1.0f) * 65535)));
}

namespace {
void put64(uint8_t *p, int64_t v) { put32(p, uint32_t(uint64_t(v) >> 32)), put32(p + 4, uint32_t(uint64_t(v))); }
int64_t read64(const uint8_t *p) { return int64_t(uint64_t(read32(p)) << 32 | read32(p + 4)); }
void put_stamp(uint8_t *p, Stamp t) { put64(p, t.host), put64(p + 8, t.session); }
Stamp read_stamp(const uint8_t *p) { return {read64(p), read64(p + 8)}; }
bool probe(const uint8_t *packet, int size, const char *magic, int expected) {
    return size == expected && !memcmp(packet, magic, 4);
}
}  // namespace

void write_probe_query(uint8_t *packet, uint32_t ssrc, Stamp t1) {
    memcpy(packet, "BATQ", 4), put32(packet + 4, ssrc), put_stamp(packet + 8, t1);
}

bool parse_probe_query(const uint8_t *packet, int size, uint32_t &ssrc, Stamp &t1) {
    if (!probe(packet, size, "BATQ", ProbeQuery)) return false;
    ssrc = read32(packet + 4), t1 = read_stamp(packet + 8);
    return true;
}

void write_probe_reply(uint8_t *packet, uint32_t ssrc, Stamp t1, Stamp t2, Stamp t3) {
    memcpy(packet, "BATR", 4), put32(packet + 4, ssrc);
    put_stamp(packet + 8, t1), put_stamp(packet + 24, t2), put_stamp(packet + 40, t3);
}

bool parse_probe_reply(const uint8_t *packet, int size, uint32_t &ssrc, Stamp &t1, Stamp &t2, Stamp &t3) {
    if (!probe(packet, size, "BATR", ProbeReply)) return false;
    ssrc = read32(packet + 4), t1 = read_stamp(packet + 8), t2 = read_stamp(packet + 24), t3 = read_stamp(packet + 40);
    return true;
}

bool parse_report(const uint8_t *packet, int size, Report &out) {
    if (size < PlainReport || packet[0] >> 6 != 2 || packet[1] != 200) return false;
    out.ssrc = read32(packet + 4), out.timestamp = read32(packet + 16);
    const uint64_t seconds = read32(packet + 8), fraction = read32(packet + 12);
    out.volume = size >= SenderReport ? float(std::min(read32(packet + 28), 65535u)) / 65535 : 1.0f;
    out.session_ns = int64_t(seconds - NtpUnix) * 1000000000 + int64_t((fraction * 1000000000 + (1ull << 31)) >> 32);
    return true;
}
}  // namespace ba
