// BEAM Audio engine: executes Erlang's instructions on audio and packets.
// Erlang decides (ports, peers, keys, clock, stream anchors); this code never
// does. Platform shells own the OS devices and call the two C functions below
// from their real-time callbacks. See docs/AUDIO_ENGINE.md.
#pragma once
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

#include <nlohmann/json.hpp>

// Real-time entry points for platform shells. Interleaved stereo float32.
// host_time_ns: when the first frame reaches the speaker (render) or was
// captured (capture), on the host clock that ba::host_now_ns() reads.
// Never allocate, lock or throw in these.
extern "C" {
void ba_engine_render(float *out, uint32_t frames, uint64_t host_time_ns);
// slot: the capture the engine named in Shell::start_capture (several at once).
void ba_engine_capture(int slot, const float *in, uint32_t frames, uint64_t host_time_ns);
// The volume knob of the output a system capture replaces, 0 to 1 (muted: 0);
// listeners apply it to the stream. Any thread. A capture starts
// unknown (sent as 1); invalid observations leave its last known value unchanged.
void ba_engine_capture_volume(int slot, float volume);
// group: an extra output a measurement opened (Shell::start_extra_output).
void ba_engine_render_output(unsigned group, float *out, uint32_t frames, uint64_t host_time_ns);
}

namespace ba {
using json = nlohmann::json;
constexpr int MeasurementSlot = -2;  // private calibration input, never a Sender

// Implemented by each platform shell.
uint64_t host_now_ns();
struct Shell {
    virtual ~Shell() = default;
    virtual const char *host() const { return "program"; }
    virtual const char *output_backend() const { return "device"; }
    // Number of independently addressable inputs and outputs for local measurement.
    virtual uint32_t device_channels(bool /*input*/) const { return 0; }
    // Starts the selected output adapter; returns its sample rate.
    virtual uint32_t start_output() = 0;
    virtual void stop_output() = 0;
    // source: "system" (OS output tap) or "mic". The engine itself serves
    // "local" (local_input.h: the synth) without the shell. Several
    // captures run at once, each in its own slot. Returns the capture sample
    // rate; frames arrive through ba_engine_capture(slot, ...).
    virtual uint32_t start_capture(int slot, const std::string &source) = 0;
    virtual void stop_capture(int slot) = 0;
    // Session measurements may record several physical microphones. Extra
    // captures use MeasurementSlot - index; each keeps its own hardware clock.
    // Check routes without opening a microphone, including for speaker-only rounds.
    virtual bool calibration_hardware() { return device_channels(true) && device_channels(false); }
    virtual std::vector<std::string> inputs() { return {}; }
    virtual uint32_t start_extra_capture(size_t /*index*/, int /*slot*/) { return 0; }
    virtual uint32_t capture_channels(int /*slot*/) const { return device_channels(true); }
    virtual json measurement_issues() const { return json::array(); }
    // Every output a Session calibration may play through, the one
    // start_output plays first. onboard: the Device's own speaker, next to
    // its microphone. bluetooth: a Bluetooth speaker or headset. volume: its
    // system volume knob, 0 to 1; negative when it cannot be read. Empty: only
    // the running output, taken as onboard.
    struct Output {
        std::string name;
        uint32_t channels;
        bool onboard;
        bool bluetooth = false;
        float volume = -1;
        std::string id = {};  // the OS's own, the same after a restart
        bool hdmi = false;
    };
    virtual std::vector<Output> outputs() { return {}; }
    // The speaker start_output opens: outputs()[i].id, or empty for the OS
    // default. One that is not connected gives way to the default. The shell
    // emits outputs_changed when outputs come, go or the default moves; Erlang
    // answers by choosing again, on the control thread.
    virtual void choose_output(const std::string & /*id*/) {}
    // The OS default speaker's ID, or empty when unknown (iOS). Not one this
    // Device set itself for its capture (Windows).
    virtual std::string default_output() { return {}; }
    // The running output stopped, or start_output would now open another one.
    virtual bool output_moved() { return false; }
    // Moves the current output's system volume knob, 0 to 1, and returns where
    // it is now; negative: it has none. iOS moves it a moment later, and only
    // while the app is in front, so ask again until it matches.
    virtual float set_output_volume(float) { return -1; }
    // The system volume knob of the output playing now. volume: 0 to 1, negative
    // when there is none. gain_db: what the OS says it does to the signal, NaN
    // when it does not say (iOS). Control thread.
    struct OutputKnob {
        float volume = -1;
        bool muted = false;
        float gain_db = NAN;
    };
    virtual OutputKnob output_knob() { return {}; }
    // Whose knob turns down what this Device plays (slot -1), or what a system
    // capture taps: the same text in every process of this computer for the
    // same output, and nowhere else. Empty: unknown. Control thread.
    virtual std::string knob_id(int /*slot*/) { return {}; }
    // Which output plays now, for diagnosis: name, kind ("virtual", "bluetooth",
    // "hdmi", "speakers" or "other") and, where the OS tells, effects (the names of
    // those on) and enhancements (whether they are allowed). A key left out is
    // unknown. Null when nothing plays. Control thread.
    virtual json output_details() { return nullptr; }
    // The peak of everything all programs play on that output, 0 to 1, before
    // its volume knob; negative when the OS does not tell. Control thread.
    virtual float endpoint_peak() { return -1; }
    // Opens outputs()[index] (index >= 1) for a measurement; its callback
    // calls ba_engine_render_output(group, ...). Returns its sample rate, or
    // 0 when the device cannot be opened for measurement.
    virtual uint32_t start_extra_output(size_t /*index*/, unsigned /*group*/) { return 0; }
    // Stops every extra output; returns after their last callback.
    virtual void stop_extra_outputs() {}
    // A shell that plays one output at a time (iOS: one route): an extra
    // output opens nothing; switch_output moves the running output to it.
    virtual bool switches_outputs() const { return false; }
    // How far this Device's own speakers are from its microphone, at most,
    // in millimetres: a phone's sit closer than a laptop's.
    virtual uint32_t onboard_reach_mm() { return 150; }
    virtual void switch_output(unsigned /*group*/) {}
    // direction: "previous", "next" or "playpause".
    virtual json playback_step(const std::string &) { return {{"status", "unsupported"}}; }
};

// Port program (macOS, Windows, Linux): serves Erlang on stdin/stdout as OTP
// {packet,4} term frames until the port closes. Returns the exit status.
int run(Shell &shell, int argc, const char **argv);
// In-process engine (iOS, where apps cannot start programs): serves one Erlang
// owner at a time on a 127.0.0.1 TCP port, returned here; the same frames.
// A closed connection releases every stream; the engine waits for the next.
// Not built on Windows, where the engine is a port program.
uint16_t serve_loopback(Shell &shell, const char *crash_file, const std::string &token = {});

// Crash reporting (crash.cpp): fatal signals, std::terminate.
void install_crash_handlers(const char *crash_file);
void remember_command(const std::string &text);
}  // namespace ba
