#pragma once
#include <string>

namespace ba {
// Crash reporting (crash.cpp): fatal signals, std::terminate.
void install_crash_handlers(const char *crash_file);
void remember_command(const std::string &text);
}  // namespace ba
