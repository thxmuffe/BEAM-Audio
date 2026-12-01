"""A local SNTP server (RFC 4330) for Session tests.

Test Devices read UTC from it instead of a public time server, which must
not receive bursts from hundreds of test Devices. It answers from this host's
clock as a stratum 1 server and counts its replies.
"""
import socket
import struct
import threading
import time

NTP_UNIX = 2208988800  # seconds from 1900 to 1970


def stamp(seconds):
    whole = int(seconds)
    return struct.pack("!II", (whole + NTP_UNIX) & 0xFFFFFFFF, int((seconds - whole) * 2**32) & 0xFFFFFFFF)


class SntpServer:
    def __init__(self, host="127.0.0.1"):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind((host, 0))
        self.sock.settimeout(0.2)
        self.port = self.sock.getsockname()[1]
        self.replies = 0
        self.closed = False
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while not self.closed:
            try:
                data, client = self.sock.recvfrom(512)
            except socket.timeout:
                continue
            except OSError:
                return
            received = time.time()
            if len(data) < 48 or data[0] & 7 != 3:  # client mode only
                continue
            # LI 0, version 4, server mode; stratum 1; poll 6; precision 2^-20;
            # no root delay or dispersion; reference "LOCL".
            header = struct.pack("!BBbbII4s", 4 << 3 | 4, 1, 6, -20, 0, 0, b"LOCL")
            reply = header + stamp(received) + data[40:48] + stamp(received) + stamp(time.time())
            self.sock.sendto(reply, client)
            self.replies += 1

    def close(self):
        self.closed = True
        self.thread.join(timeout=2)
        self.sock.close()
