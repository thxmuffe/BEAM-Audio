// Fixture for process-lifetime.py: exercise the real guard and launcher.
#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "../../native/audio_engine/platforms/Windows/process_lifetime.h"

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "--child")) Sleep(INFINITE);
    if (argc > 1 && !strcmp(argv[1], "--guard")) {
        ba::ProcessLifetime lifetime(strtoul(argv[2], nullptr, 10));
        FILE *ready = nullptr;
        if (fopen_s(&ready, getenv("BA_LIFETIME_READY"), "w")) return 2;
        fprintf(ready, "%lu\n", GetCurrentProcessId());
        fclose(ready);
        if (!strcmp(argv[3], "normal")) { lifetime.disconnect(); return 0; }
        if (!strcmp(argv[3], "disconnect")) lifetime.disconnect();
        Sleep(INFINITE);  // stand in for a stuck OS operation or cleanup
        return 2;
    }
    // Installed as runtime/bin/erl.exe, with a deliberately abandoned child.
    char executable[32768], command[32768];
    GetModuleFileNameA(nullptr, executable, sizeof(executable));
    sprintf_s(command, "\"%s\" --child", executable);
    STARTUPINFOA startup = {sizeof(startup)};
    PROCESS_INFORMATION child = {};
    if (!CreateProcessA(executable, command, nullptr, nullptr, FALSE, CREATE_NO_WINDOW,
                        nullptr, nullptr, &startup, &child)) return 2;
    CloseHandle(child.hThread);
    CloseHandle(child.hProcess);
    HANDLE stop = OpenEventA(SYNCHRONIZE, FALSE, getenv("BA_LIFETIME_STOP"));
    FILE *ready = nullptr;
    if (!stop || fopen_s(&ready, getenv("BA_LIFETIME_READY"), "w")) return 2;
    fprintf(ready, "%lu %lu\n", GetCurrentProcessId(), child.dwProcessId);
    fclose(ready);
    WaitForSingleObject(stop, INFINITE);
    CloseHandle(stop);
    return 0;
}
