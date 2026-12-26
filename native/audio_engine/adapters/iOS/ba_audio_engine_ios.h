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
// Measurement helper: what ReplayKit delivered (kind 0 video, 1 app audio,
// 2 microphone), the converted samples, and buffers that could not be used.
void ba_measure_buffer(int kind, uint32_t frames);
void ba_measure_pcm(const float *samples, uint32_t count);
void ba_measure_dropped(void);
// Count into memory shared with another process (the ring's feed block).
void ba_measure_attach(void *shared, int reset);
// True while the system broadcast (the upload extension) is running.
bool ba_system_audio_running(void);
#ifdef __cplusplus
}
#endif
