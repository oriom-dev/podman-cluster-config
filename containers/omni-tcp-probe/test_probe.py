import asyncio
import os
import socket
import unittest
from unittest.mock import patch

import probe


class ProbeTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events = []
        self.connections = []
        self.tasks = set()
        self.logging = patch.object(probe, "log", lambda event, **fields: self.events.append({"event": event, **fields}))
        self.logging.start()
        self.server = await asyncio.start_server(self.handle, "127.0.0.1", 0)
        self.port = self.server.sockets[0].getsockname()[1]

    async def handle(self, reader, writer):
        task = asyncio.current_task()
        self.tasks.add(task)
        try:
            await probe.handle(reader, writer)
        finally:
            self.tasks.remove(task)

    async def connect(self):
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
        self.connections.append(writer)
        return reader, writer

    async def asyncTearDown(self):
        self.server.close()
        await self.server.wait_closed()
        for writer in self.connections:
            writer.close()
            await writer.wait_closed()
        if self.tasks:
            await asyncio.wait_for(asyncio.gather(*list(self.tasks)), timeout=3)
        self.logging.stop()
        self.assertEqual(probe.active, 0)

    async def test_capture_exact_bytes_without_reply(self):
        with patch.object(probe, "MAX_BYTES", 4):
            reader, writer = await self.connect()
            writer.write(b"\x00\xffABextra")
            await writer.drain()
            self.assertEqual(await asyncio.wait_for(reader.read(), 2), b"")
        data = [event for event in self.events if event["event"] == "data"]
        self.assertEqual(b"".join(bytes.fromhex(event["hex"]) for event in data), b"\x00\xffAB")
        self.assertEqual(self.events[-1]["reason"], "byte_limit")

    async def test_idle_connection_is_closed(self):
        with patch.object(probe, "IDLE_SECONDS", 0.05):
            reader, _ = await self.connect()
            self.assertEqual(await asyncio.wait_for(reader.read(), 2), b"")
        self.assertEqual(self.events[-1]["reason"], "idle_timeout")

    async def test_connection_limit_rejects_extra_client(self):
        with patch.object(probe, "MAX_CONNECTIONS", 1):
            await self.connect()
            reader, _ = await self.connect()
            self.assertEqual(await asyncio.wait_for(reader.read(), 2), b"")
        self.assertTrue(any(event["event"] == "reject" for event in self.events))

    async def test_lifetime_limit_is_enforced(self):
        with patch.object(probe, "MAX_SECONDS", 0.05):
            reader, _ = await self.connect()
            self.assertEqual(await asyncio.wait_for(reader.read(), 2), b"")
        self.assertEqual(self.events[-1]["reason"], "lifetime_limit")

    async def test_ipv4_peer_is_logged_as_host_and_port(self):
        _, writer = await self.connect()
        local_port = writer.get_extra_info("sockname")[1]
        writer.close()
        await writer.wait_closed()
        await asyncio.wait_for(self.wait_for_event("disconnect"), 2)
        self.assertEqual(self.events[0]["peer"], ["127.0.0.1", local_port])

    async def wait_for_event(self, name):
        while not any(event["event"] == name for event in self.events):
            await asyncio.sleep(0.01)


def ipv6_loopback_available():
    if not socket.has_ipv6:
        return False
    try:
        with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as sock:
            sock.bind(("::1", 0))
        return True
    except OSError:
        return False


class AddressTest(unittest.TestCase):
    def test_ipv6_peer_drops_flowinfo_and_scope(self):
        self.assertEqual(probe.address(("2001:db8::1", 40000, 0, 0)), ["2001:db8::1", 40000])

    def test_ipv4_mapped_peer_becomes_ipv4(self):
        self.assertEqual(probe.address(("::ffff:192.0.2.1", 40000, 0, 0)), ["192.0.2.1", 40000])

    def test_missing_peer(self):
        self.assertIsNone(probe.address(None))


class SocketActivationTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events = []
        self.logging = patch.object(probe, "log", lambda event, **fields: self.events.append({"event": event, **fields}))
        self.logging.start()

    async def asyncTearDown(self):
        self.logging.stop()

    def listening_socket(self, family, host):
        sock = socket.socket(family, socket.SOCK_STREAM)
        if family == socket.AF_INET6:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        sock.bind((host, 0))
        sock.listen()
        return sock

    def pass_as_listen_fds(self, sockets, start=200):
        """Place sockets at consecutive descriptors, as systemd does from fd 3."""
        for offset, sock in enumerate(sockets):
            os.dup2(sock.fileno(), start + offset)
            sock.close()
        environ = {"LISTEN_FDS": str(len(sockets)), "LISTEN_PID": "1"}
        inherited = probe.inherited_sockets(environ, start=start)
        self.assertEqual(environ, {})
        return inherited

    async def capture(self, host, port, payload):
        _, writer = await asyncio.open_connection(host, port)
        local = writer.get_extra_info("sockname")
        writer.write(payload)
        await writer.drain()
        writer.close()
        await writer.wait_closed()
        for _ in range(200):
            if any(e["event"] == "disconnect" and e["peer"] == [host, local[1]] for e in self.events):
                break
            await asyncio.sleep(0.01)
        connect = [e for e in self.events if e["event"] == "connect" and e["peer"] == [host, local[1]]]
        self.assertEqual(len(connect), 1, self.events)
        data = [e for e in self.events if e["event"] == "data" and e["connection"] == connect[0]["connection"]]
        self.assertEqual(bytes.fromhex(data[0]["hex"]), payload)

    async def serve(self, sockets):
        servers = await probe.start_servers(sockets)
        self.addAsyncCleanup(self.close_servers, servers)
        return {sock.getsockname()[0]: sock.getsockname()[1] for server in servers for sock in server.sockets}

    async def close_servers(self, servers):
        for server in servers:
            server.close()
            await server.wait_closed()

    @unittest.skipUnless(ipv6_loopback_available(), "IPv6 loopback is not available")
    async def test_inherited_ipv4_and_ipv6_listeners(self):
        sockets = self.pass_as_listen_fds([
            self.listening_socket(socket.AF_INET, "127.0.0.1"),
            self.listening_socket(socket.AF_INET6, "::1"),
        ])
        ports = await self.serve(sockets)
        await self.capture("127.0.0.1", ports["127.0.0.1"], b"V4")
        await self.capture("::1", ports["::1"], b"V6")

    async def test_required_activation_without_fds_fails(self):
        with patch.object(probe, "REQUIRE_SOCKET_ACTIVATION", True):
            with self.assertRaises(RuntimeError):
                await probe.start_servers([])

    def test_no_listen_fds(self):
        self.assertEqual(probe.inherited_sockets({}), [])


if __name__ == "__main__":
    unittest.main()
