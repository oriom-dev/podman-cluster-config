"""Temporary TCP capture endpoint: log incoming bytes, never send device commands."""
import asyncio
import contextlib
import itertools
import json
import os
import socket
from datetime import datetime, timezone

PORT = int(os.environ.get("PORT", "9682"))
MAX_CONNECTIONS = int(os.environ.get("MAX_CONNECTIONS", "8"))
MAX_BYTES = int(os.environ.get("MAX_BYTES", "65536"))
IDLE_SECONDS = float(os.environ.get("IDLE_SECONDS", "30"))
MAX_SECONDS = float(os.environ.get("MAX_SECONDS", "120"))
# Set in production: the listeners must come from systemd, never from a fallback
# bind inside the container's empty network namespace.
REQUIRE_SOCKET_ACTIVATION = os.environ.get("REQUIRE_SOCKET_ACTIVATION") == "1"
SD_LISTEN_FDS_START = 3
active = 0
connection_ids = itertools.count(1)


def log(event, **fields):
    print(json.dumps({
        "time": datetime.now(timezone.utc).isoformat(),
        "event": event,
        **fields,
    }), flush=True)


def address(sockaddr):
    """[host, port] for IPv4 and IPv6 alike; IPv4-mapped IPv6 becomes plain IPv4."""
    if not sockaddr:
        return None
    host, port = sockaddr[0], sockaddr[1]
    if host.startswith("::ffff:") and "." in host:
        host = host[len("::ffff:"):]
    return [host, port]


def inherited_sockets(environ=os.environ, start=SD_LISTEN_FDS_START):
    """Listening sockets passed by systemd socket activation (through podman).

    LISTEN_PID is not checked: podman forwards the descriptors into the container,
    where the PID systemd saw no longer applies.
    """
    count = int(environ.pop("LISTEN_FDS", "0") or "0")
    environ.pop("LISTEN_PID", None)
    environ.pop("LISTEN_FDNAMES", None)
    return [socket.socket(fileno=fd) for fd in range(start, start + count)]


async def handle(reader, writer):
    global active
    connection = next(connection_ids)
    peer = address(writer.get_extra_info("peername"))
    admitted = active < MAX_CONNECTIONS
    total = 0
    reason = "eof"
    try:
        if not admitted:
            log("reject", connection=connection, peer=peer, reason="connection_limit")
            return
        active += 1
        log("connect", connection=connection, peer=peer)
        deadline = asyncio.get_running_loop().time() + MAX_SECONDS
        while total < MAX_BYTES:
            remaining = deadline - asyncio.get_running_loop().time()
            if remaining <= 0:
                reason = "lifetime_limit"
                break
            try:
                data = await asyncio.wait_for(
                    reader.read(min(4096, MAX_BYTES - total)),
                    timeout=min(IDLE_SECONDS, remaining),
                )
            except asyncio.TimeoutError:
                reason = "lifetime_limit" if remaining <= IDLE_SECONDS else "idle_timeout"
                break
            if not data:
                break
            total += len(data)
            log("data", connection=connection, bytes=len(data), total_bytes=total, hex=data.hex())
        else:
            reason = "byte_limit"
    except ConnectionError as error:
        reason = type(error).__name__
    finally:
        if admitted:
            active -= 1
            log("disconnect", connection=connection, peer=peer, total_bytes=total, reason=reason)
        writer.close()
        with contextlib.suppress(ConnectionError, asyncio.TimeoutError):
            await asyncio.wait_for(writer.wait_closed(), timeout=2)


async def start_servers(sockets):
    if sockets:
        return [await asyncio.start_server(handle, sock=sock, limit=8192) for sock in sockets]
    if REQUIRE_SOCKET_ACTIVATION:
        raise RuntimeError("REQUIRE_SOCKET_ACTIVATION=1 but no LISTEN_FDS were passed")
    # Local runs: host=None binds every address family separately (IPv6 v6-only).
    return [await asyncio.start_server(handle, None, PORT, limit=8192)]


async def main():
    if min(PORT, MAX_CONNECTIONS, MAX_BYTES, IDLE_SECONDS, MAX_SECONDS) <= 0:
        raise ValueError("Port and capture limits must be positive")
    sockets = inherited_sockets()
    servers = await start_servers(sockets)
    log("listen",
        addresses=[address(sock.getsockname()) for server in servers for sock in server.sockets],
        socket_activated=bool(sockets), max_connections=MAX_CONNECTIONS, max_bytes=MAX_BYTES,
        idle_seconds=IDLE_SECONDS, max_seconds=MAX_SECONDS)
    await asyncio.gather(*(server.serve_forever() for server in servers))


if __name__ == "__main__":
    asyncio.run(main())
