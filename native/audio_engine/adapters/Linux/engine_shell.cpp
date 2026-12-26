// Linux shell for the audio engine: no sound device. Output is rendered on a
// timer and discarded; there is no capture source of its own (test signals
// come from the synth through the engine's local input). The engine still runs
// ICE, SRTP, the clock and the level meters, which is what lab VMs (no sound
// card, no audio) need. A real Linux backend would replace this file.
#include <stdexcept>
#include <string>
#include <time.h>

#include "../../engine/engine.h"
#include "../../speaker/null_output.h"

namespace {
class LinuxShell : public ba::Shell {
    ba::NullOutput output_;

   public:
    ~LinuxShell() override { stop_output(); }

    const char *output_backend() const override { return "null"; }
    uint32_t start_output() override { return output_.start(); }

    void stop_output() override { output_.stop(); }

    uint32_t start_capture(int, ba::CaptureSource source) override {
        throw std::runtime_error(source == ba::CaptureSource::mic ? "unsupported capture source mic (no sound device)"
            : "unsupported capture source system (no sound device)");
    }

    void stop_capture(int) override {}
};
}  // namespace

uint64_t ba::host_now_ns() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
}

int main(int argc, const char **argv) {
    LinuxShell shell;
    return ba::run(shell, argc, argv);
}
