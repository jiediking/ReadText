"""Run with the managed interpreter and -ISB. Never import Read Text's guards."""
import _socket
import http.client
import io
from pathlib import Path
import socket
import sys
import types
import unittest


class PythonSecurity(unittest.TestCase):
    def test_clean_interpreter(self):
        self.assertTrue(sys.flags.isolated and sys.flags.no_site)
        self.assertIs(http.client.HTTPConnection.response_class, http.client.HTTPResponse)
        for module in (_socket, http.client):
            self.assertTrue(Path(module.__file__).resolve().is_relative_to(Path(sys.base_prefix).resolve()))

    def test_http_length(self):
        for value, expected in [(b" 12\t", 12), (b"1_2", None)]:
            data = b"HTTP/1.1 200 OK\r\nContent-Length: " + value + b"\r\n\r\n"
            response = http.client.HTTPResponse(types.SimpleNamespace(makefile=lambda _: io.BytesIO(data)))
            response.begin()
            self.assertEqual(response.length, expected)

    def test_http_chunk(self):
        def parse(data):
            r = http.client.HTTPResponse(types.SimpleNamespace(makefile=lambda _: io.BytesIO(data)))
            return r._read_next_chunk_size()
        self.assertEqual(parse(b"ab;test=ok\r\n"), 171)
        with self.assertRaises(ValueError):
            parse(b"1_0\r\n")

    def test_native_numeric_resolution(self):
        flags = socket.AI_NUMERICHOST | socket.AI_NUMERICSERV
        def numeric(host, port):
            return _socket.getaddrinfo(host, port, socket.AF_INET, 0, 0, flags)
        self.assertTrue(numeric("127.0.0.1", 443))
        for host, port in (("127.0.0.1\0", 443), (b"127.0.0.1", b"443\0")):
            with self.subTest(port=port), self.assertRaises(ValueError):
                numeric(host, port)


if __name__ == "__main__":
    unittest.main()
