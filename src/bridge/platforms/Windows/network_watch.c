/* Windows network path notifications only; OTP decides what a change means.
 *
 * Prints one line whenever the usable network path changes, whatever kind it
 * is (Wi-Fi, Ethernet, mobile data, VPN), like NetworkPathWatcher on Apple
 * platforms (PLAN Next 1). The first path is the starting point and is not
 * reported; an unusable path is not reported either, the next usable one is.
 * Exits when its parent closes stdin. */
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <stdio.h>
#include <stdlib.h>

static HANDLE changed;

static void WINAPI interface_changed(PVOID context, PMIB_IPINTERFACE_ROW row, MIB_NOTIFICATION_TYPE type) {
    (void)context; (void)row; (void)type;
    SetEvent(changed);
}

static void WINAPI address_changed(PVOID context, PMIB_UNICASTIPADDRESS_ROW row, MIB_NOTIFICATION_TYPE type) {
    (void)context; (void)row; (void)type;
    SetEvent(changed);
}

static DWORD WINAPI parent_gone(LPVOID unused) {
    char byte;
    DWORD count;
    (void)unused;
    while (ReadFile(GetStdHandle(STD_INPUT_HANDLE), &byte, 1, &count, NULL) && count) {}
    ExitProcess(0);
}

static unsigned long long fnv(unsigned long long hash, const void *data, size_t size) {
    const unsigned char *bytes = data;
    for (size_t i = 0; i < size; ++i) hash = (hash ^ bytes[i]) * 1099511628211ULL;
    return hash;
}

/* One value for every usable path: each up, non-loopback adapter with a
 * gateway, with its addresses and gateways. 0 when no path is usable. */
static unsigned long long path_digest(void) {
    ULONG size = 32768, result = ERROR_BUFFER_OVERFLOW;
    IP_ADAPTER_ADDRESSES *list = NULL;
    for (int attempt = 0; attempt < 4 && result == ERROR_BUFFER_OVERFLOW; ++attempt) {
        free(list);
        if (!(list = malloc(size))) return 0;
        result = GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_SKIP_ANYCAST |
                                      GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER, NULL, list, &size);
    }
    unsigned long long digest = 0;
    if (result == NO_ERROR) {
        for (IP_ADAPTER_ADDRESSES *a = list; a; a = a->Next) {
            if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK || !a->FirstGatewayAddress)
                continue;
            unsigned long long adapter = fnv(14695981039346656037ULL, &a->Luid, sizeof(a->Luid));
            /* Summed, so the order Windows lists them in does not matter. */
            for (IP_ADAPTER_UNICAST_ADDRESS *u = a->FirstUnicastAddress; u; u = u->Next)
                digest += fnv(adapter, u->Address.lpSockaddr, (size_t)u->Address.iSockaddrLength);
            for (IP_ADAPTER_GATEWAY_ADDRESS *g = a->FirstGatewayAddress; g; g = g->Next)
                digest += fnv(adapter ^ 1, g->Address.lpSockaddr, (size_t)g->Address.iSockaddrLength);
        }
    }
    free(list);
    return digest;
}

int main(void) {
    HANDLE interfaces = NULL, addresses = NULL;
    if (!(changed = CreateEventW(NULL, FALSE, FALSE, NULL))) return 1;
    if (NotifyIpInterfaceChange(AF_UNSPEC, interface_changed, NULL, FALSE, &interfaces) != NO_ERROR) return 1;
    if (NotifyUnicastIpAddressChange(AF_UNSPEC, address_changed, NULL, FALSE, &addresses) != NO_ERROR) return 1;
    HANDLE watcher = CreateThread(NULL, 0, parent_gone, NULL, 0, NULL);
    if (!watcher) return 1;
    CloseHandle(watcher);
    unsigned long long last = path_digest();
    for (;;) {
        WaitForSingleObject(changed, INFINITE);
        /* A change arrives as a burst of notifications; read the path once it settles. */
        while (WaitForSingleObject(changed, 500) == WAIT_OBJECT_0) {}
        unsigned long long now = path_digest();
        if (now && now != last && (fputs("changed\n", stdout) < 0 || fflush(stdout))) return 1;
        last = now;
    }
}
