// Native unit test: route ownership and restoration; no OS settings are changed.
#include "../../../src/Audio/native/audio_engine/adapters/Windows/output_route.h"
#include <iostream>
#include <stdexcept>

static void require(bool value, const char *why) { if (!value) throw std::runtime_error(why); }
int main() {
    try {
        require(ba::physical_output("cable", {"speakers"}) == "speakers", "installer default did not select the sole physical output");
        require(ba::physical_output("cable-16ch", {"speakers"}) == "speakers", "16-channel cable treated as physical output");
        require(ba::physical_output("hdmi", {"speakers", "hdmi"}) == "hdmi", "physical default was overridden");
        require(ba::physical_output("cable", {"speakers", "headphones"}, "headphones") == "headphones",
                "selected physical playback output was not used when the default was virtual");
        require(ba::physical_output("hdmi", {"speakers", "hdmi"}, "headphones") == "hdmi",
                "selected playback output overrode a physical Windows default");
        require(ba::physical_output("cable", {"speakers"}, "missing") == "speakers",
                "sole physical output was not used when the hint disappeared");
        for (const auto &choices : {std::vector<std::string>{}, std::vector<std::string>{"speakers", "hdmi"}}) {
            bool refused = false;
            try { ba::physical_output("cable", choices); } catch (const std::runtime_error &) { refused = true; }
            require(refused, "missing or ambiguous physical output was guessed");
        }
        const std::array<std::string, 3> original{"speakers", "hdmi", "headset"};
        auto current = original;
        auto get = [&](unsigned role) { return current.at(role); };
        auto set = [&](unsigned role, const std::string &id) { current.at(role) = id; };
        {
            ba::OutputRoute route("cable", get, set);
            require(current == std::array<std::string, 3>{"cable", "cable", "cable"}, "roles not routed");
        }
        require(current == original, "original role-specific outputs not restored");
        {
            ba::OutputRoute route("cable", get, set);
            current[1] = "user-selected-bluetooth";
        }
        require(current[0] == "speakers" && current[1] == "user-selected-bluetooth" && current[2] == "headset", "manual output change lost");
        current = original;
        try {
            ba::OutputRoute route("cable", get, [&](unsigned role, const std::string &id) {
                if (role == 1 && id == "cable") throw std::runtime_error("route failed");
                set(role, id);
            });
            throw std::logic_error("partial routing did not fail");
        } catch (const std::runtime_error &) {}
        require(current == original, "failed start left a role rerouted");
        bool fail_restore = true;
        {
            ba::OutputRoute route("cable", get, [&](unsigned role, const std::string &id) {
                if (role == 0 && id == "speakers" && fail_restore) throw std::runtime_error("temporary device failure");
                set(role, id);
            });
            require(!route.restore(), "restore failure not reported");
            fail_restore = false;
            require(route.restore(), "restore could not retry");
            require(route.restore(), "repeated restore failed");
        }
        require(current == original, "retry did not restore original outputs");
        std::cout << "PASS: route roles, rollback, manual changes, retry and cleanup\n";
    } catch (const std::exception &error) { std::cerr << error.what() << '\n'; return 1; }
}
