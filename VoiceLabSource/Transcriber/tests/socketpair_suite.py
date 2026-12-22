"""Opt-in HTTP transport for machines that prohibit loopback listeners.

Run the same unittest discovery with real HTTP framing, handlers and timeouts
on connected Unix sockets. This does not test TCP establishment. Normal builds
and CI use the standard loopback suite.
"""
import http.client
import http.server
import itertools
import socket
import threading
import unittest
from unittest.mock import patch


class FixtureServer:
    endpoints = {}
    ports = itertools.count(45100)

    def __init__(self, address, handler):
        if address != ("127.0.0.1", 0):
            raise ValueError("Only ephemeral loopback fixtures are supported")
        self.server_port = next(self.ports)
        self.handler = handler
        self.done = threading.Event()
        self.endpoints[self.server_port] = self

    def serve_forever(self):
        self.done.wait()

    def shutdown(self):
        self.done.set()

    def server_close(self):
        self.endpoints.pop(self.server_port)

    def handle(self, peer):
        with peer:
            try:
                self.handler(peer, ("127.0.0.1", 1), self)
            except (BrokenPipeError, ConnectionResetError):
                # Timeout tests deliberately close the client before headers arrive.
                pass


def connect(client):
    server = FixtureServer.endpoints.get(client.port)
    if client.host != "127.0.0.1" or server is None:
        raise ConnectionRefusedError("Only synthetic fixture endpoints are available")
    client.sock, peer = socket.socketpair()
    if client.timeout is not socket._GLOBAL_DEFAULT_TIMEOUT:
        client.sock.settimeout(client.timeout)
    threading.Thread(target=server.handle, args=(peer,), daemon=True).start()


if __name__ == "__main__":
    print("HTTP fixtures use Unix socket pairs. TCP listener coverage is disabled.", flush=True)
    with (patch.object(http.server, "HTTPServer", FixtureServer),
          patch.object(http.server, "ThreadingHTTPServer", FixtureServer),
          patch.object(http.client.HTTPConnection, "connect", connect)):
        suite = unittest.defaultTestLoader.discover("tests")
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        raise SystemExit(0 if result.wasSuccessful() and result.testsRun else 1)
