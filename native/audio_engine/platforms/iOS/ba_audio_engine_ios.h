// The iPhone app starts the audio engine inside its own process (iOS apps
// cannot start programs). Erlang connects to the returned 127.0.0.1 port.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
// Starts the engine once; returns its control port, or 0 on failure. A crash
// report is written to crash_file and posted to chat on the next launch.
uint16_t ba_audio_engine_start(const char *crash_file, const char *token);
// ReplayKit host only: deliver converted audio directly to the complete engine.
void ba_system_audio_push(const float *samples, uint32_t frames, uint64_t host_ns);
// True while the system broadcast (the upload extension) is running.
bool ba_system_audio_running(void);
#ifdef __cplusplus
}
#endif
