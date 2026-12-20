// A temporary default-output route. Restore only settings we still own.
#pragma once
#include <array>
#include <functional>
#include <string>
#include <utility>

namespace ba {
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
