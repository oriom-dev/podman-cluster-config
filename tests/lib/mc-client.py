"""Minimal Minecraft Java client for the mc-proxy VM test (no Mojang login).

  mc-client.py status HOST PORT                 -> prints the status JSON
  mc-client.py login HOST PORT VHOST NAME PROTO [--hold SECONDS]
      -> prints one line: "disconnect <reason>", "success <uuid>" (then holds the
         connection, printing later disconnects), or "closed".

Only the login phase is spoken: handshake, Login Start, Set Compression, Login
Success / Disconnect, Login Plugin Request (answered "not understood", as a client
without a proxy would), Login Acknowledged. After that the connection is only read.
"""

import json
import socket
import struct
import sys
import time
import uuid
import zlib


def varint(n: int) -> bytes:
    n &= 0xFFFFFFFF
    out = b""
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


def read_varint(buf: bytes, i: int):
    n, shift = 0, 0
    while True:
        b = buf[i]
        i += 1
        n |= (b & 0x7F) << shift
        if not b & 0x80:
            break
        shift += 7
    if n & 0x80000000:
        n -= 1 << 32
    return n, i


def string(s: str) -> bytes:
    b = s.encode()
    return varint(len(b)) + b


class Conn:
    def __init__(self, host: str, port: int, timeout: float = 20):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.buf = b""
        self.threshold = -1

    def _recv_exact(self, n: int) -> bytes:
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _read_varint_stream(self) -> int:
        n, shift = 0, 0
        while True:
            b = self._recv_exact(1)[0]
            n |= (b & 0x7F) << shift
            if not b & 0x80:
                return n
            shift += 7

    def send(self, packet_id: int, payload: bytes = b"") -> None:
        data = varint(packet_id) + payload
        if self.threshold >= 0:
            if len(data) >= self.threshold:
                body = varint(len(data)) + zlib.compress(data)
            else:
                body = varint(0) + data
        else:
            body = data
        self.sock.sendall(varint(len(body)) + body)

    def recv(self):
        length = self._read_varint_stream()
        body = self._recv_exact(length)
        if self.threshold >= 0:
            size, i = read_varint(body, 0)
            body = zlib.decompress(body[i:]) if size else body[i:]
        pid, i = read_varint(body, 0)
        return pid, body[i:]


def handshake(c: Conn, vhost: str, port: int, proto: int, state: int) -> None:
    c.send(0x00, varint(proto) + string(vhost) + struct.pack(">H", port) + varint(state))


def status(host: str, port: int) -> dict:
    c = Conn(host, port)
    handshake(c, host, port, 0, 1)
    c.send(0x00)
    pid, data = c.recv()
    assert pid == 0x00, pid
    n, i = read_varint(data, 0)
    return json.loads(data[i:i + n])


def text_of(data: bytes) -> str:
    """Disconnect reason: a JSON string in the login phase, NBT later (best effort)."""
    try:
        n, i = read_varint(data, 0)
        return json.dumps(json.loads(data[i:i + n]), ensure_ascii=False)
    except Exception:
        return data.decode("utf-8", "replace")


def login(host: str, port: int, vhost: str, name: str, proto: int, hold: float) -> None:
    c = Conn(host, port)
    handshake(c, vhost, port, proto, 2)
    offline = uuid.uuid3(uuid.NAMESPACE_DNS, "x")  # replaced by the proxy in offline mode
    c.send(0x00, string(name) + offline.bytes)
    try:
        while True:
            pid, data = c.recv()
            if pid == 0x00:
                print("disconnect " + text_of(data), flush=True)
                return
            if pid == 0x03:
                c.threshold, _ = read_varint(data, 0)
            elif pid == 0x04:
                msg_id, _ = read_varint(data, 0)
                c.send(0x02, varint(msg_id) + b"\x00")
            elif pid == 0x02:
                print("success " + str(uuid.UUID(bytes=data[:16])), flush=True)
                c.send(0x03)  # Login Acknowledged: on to configuration
                break
            elif pid == 0x01:
                print("disconnect encryption requested (online mode)", flush=True)
                return
    except (EOFError, ConnectionError, socket.timeout):
        print("closed", flush=True)
        return
    # Configuration and beyond: only watch for the connection to end.
    end = time.time() + hold
    c.sock.settimeout(1)
    while time.time() < end:
        try:
            pid, data = c.recv()
        except socket.timeout:
            continue
        except (EOFError, ConnectionError):
            print("closed", flush=True)
            return
        del pid, data


def main() -> None:
    args = sys.argv[1:]
    if args[0] == "status":
        print(json.dumps(status(args[1], int(args[2]))))
    elif args[0] == "login":
        hold = float(args[args.index("--hold") + 1]) if "--hold" in args else 0
        login(args[1], int(args[2]), args[3], args[4], int(args[5]), hold)


if __name__ == "__main__":
    main()
