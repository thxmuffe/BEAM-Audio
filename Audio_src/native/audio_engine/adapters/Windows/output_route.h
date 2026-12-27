// A temporary default-output route. Restore only settings we still own.
#pragma once
#include <array>
#include <algorithm>
#include <functional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace ba {
inline std::string physical_output(const std::string &current, const std::vector<std::string> &physical,
                                   const std::string &preferred = {}) {
    if (std::find(physical.begin(), physical.end(), current) != physical.end()) return current;
    if (std::find(physical.begin(), physical.end(), preferred) != physical.end()) return preferred;
    if (physical.size() == 1) return physical.front();
    throw std::runtime_error(physical.empty() ? "No physical speakers or headphones are available." :
        "Choose your physical speakers or headphones as the Windows default output before going ON AIR.");
}
class OutputRoute {
    std::function<std::string(unsigned)> get_;
    std::function<void(unsigned, const std::string &)> set_;
    std::string target_;
    std::array<std::string, 3> original_;
    std::array<bool, 3> changed_{};

  public:
    OutputRoute(std::string target, std::function<std::string(unsigned)> get,
                std::function<void(unsigned, const std::string &)> set)
        : get_(std::move(get)), set_(std::move(set)), target_(std::move(target)) {
        for (unsigned i = 0; i < 3; ++i) original_[i] = get_(i);
        try {
            for (unsigned i = 0; i < 3; ++i) {
                if (original_[i] == target_) continue;
                changed_[i] = true;
                set_(i, target_);
            }
        } catch (...) {
            restore();
            throw;
        }
    }
    OutputRoute(const OutputRoute &) = delete;
    OutputRoute &operator=(const OutputRoute &) = delete;
    ~OutputRoute() { restore(); }
    bool restore() noexcept {
        bool done = true;
        for (unsigned i = 0; i < 3; ++i) {
            if (!changed_[i]) continue;
            try {
                if (get_(i) == target_) set_(i, original_[i]);
                changed_[i] = false;
            } catch (...) { done = false; }
        }
        return done;
    }
};
} // namespace ba
