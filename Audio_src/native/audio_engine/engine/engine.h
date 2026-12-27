#pragma once
#include "../adapters/adapter.h"

namespace ba {
// Port program (macOS, Windows, Linux): serves Erlang on stdin/stdout as OTP
// {packet,4} term frames until the port closes. Returns the exit status.
int run(Adapter &adapter, int argc, const char **argv);
// In-process engine (iOS, where apps cannot start programs): serves one Erlang
// owner at a time on a 127.0.0.1 TCP port, returned here; the same frames.
// A closed connection releases every stream; the engine waits for the next.
// Not built on Windows, where the engine is a port program.
uint16_t serve_loopback(Adapter &adapter, const char *crash_file, const std::string &token = {});
// The same on a socket file (Android, where every app can reach 127.0.0.1); the
// folder it is in must be the app's own.
void serve_local(Adapter &adapter, const char *crash_file, const std::string &path);

}  // namespace ba
