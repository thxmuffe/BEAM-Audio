// Linux adapter for the audio engine: no sound device. Output is rendered on a
// timer and discarded; there is no capture source of its own (test signals
// come from the synth through the engine's local input). The engine still runs
// ICE, SRTP, the clock and the level meters, which is what lab VMs (no sound
// card, no audio) need. A real Linux backend would replace this file.
#include <stdexcept>

#include "../../engine/engine.h"
#include "../shared/host_clock.h"
#include "../../speaker/null_output.h"

namespace {
class LinuxAdapter final : public ba::NullOutput {
   public:
    uint32_t start_capture(int, ba::CaptureSource source) override {
        throw std::runtime_error(source == ba::CaptureSource::mic ? "unsupported capture source mic (no sound device)"
            : "unsupported capture source system (no sound device)");
    }

    void stop_capture(int) override {}
};
}  // namespace

uint64_t ba::host_now_ns() { return platform_now_ns(); }

int main(int argc, const char **argv) {
    LinuxAdapter adapter;
    return ba::run(adapter, argc, argv);
}
