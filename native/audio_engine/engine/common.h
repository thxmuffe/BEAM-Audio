// Engine-internal constants and helpers shared by every module.
#pragma once
#include <cstdint>
#include <initializer_list>
#include <stdexcept>
#include <string>

#include "../adapters/adapter.h"

namespace ba {
constexpr uint32_t Block = 192;  // frames per packet (4 ms at 48 kHz)
constexpr uint32_t Channels = 2;  // interleaved stereo everywhere
constexpr uint32_t Bits = 24;     // FLAC sample depth on the wire

// Sample rates a stream may have: the capture device's own rate, never
// converted. The standard rates a FLAC frame header names.
inline bool stream_rate(uint32_t rate) {
    for (uint32_t r : {8000u, 16000u, 22050u, 24000u, 32000u, 44100u, 48000u, 88200u, 96000u, 176400u, 192000u})
        if (rate == r) return true;
    return false;
}

// A command Erlang sent cannot be carried out: replied as {error, Text}.
struct CommandError : std::runtime_error {
    using std::runtime_error::runtime_error;
};
[[noreturn]] inline void fail(const std::string &text) { throw CommandError(text); }

// Unsolicited event to Erlang (thread-safe, not real-time safe).
void emit(const json &event);
inline void emit_context(uint64_t context, json event) {
    if (context) event["context"] = context;
    emit(event);
}
}  // namespace ba
