"""Offline checks. Keep all process-level changes inside this test process."""
from email.message import Message
import http.client
import io
from pathlib import Path
import runpy
import socket
import sys
import tarfile
import tempfile
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
GUARDS = ROOT / "Resources/LocalSpeech/runtime_guards.py"


class RuntimeChecks(unittest.TestCase):
    def test_response_headers(self):
        def begin(*lengths):
            headers = Message()
            for length in lengths:
                headers["Content-Length"] = length
            with patch.object(http.client, "parse_headers", return_value=headers):
                response = http.client.HTTPSConnection.response_class(
                    types.SimpleNamespace(makefile=lambda _: io.BytesIO(b"HTTP/1.1 200 OK\r\n")))
                response.begin()
                return response.length

        self.assertEqual(begin(" 12\t"), 12)
        self.assertIsNone(begin())
        for values in [("2", "3"), ("1_2",), ("",)]:
            with self.subTest(values=values), self.assertRaises(http.client.HTTPException):
                begin(*values)

    def test_chunk_sizes(self):
        def parse(line):
            response = http.client.HTTPConnection.response_class(
                types.SimpleNamespace(makefile=lambda _: io.BytesIO(line)))
            return response._read_next_chunk_size()

        self.assertEqual(parse(b"aB;name=ok\r\n"), 171)
        self.assertEqual(parse(b"0\r\n"), 0)
        for invalid in (b"1_0\r\n", b" 1\r\n", b"10", b""):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                parse(invalid)

    def test_local_resolution(self):
        with patch.object(socket._socket, "getaddrinfo", return_value=[]) as native:
            for host, port in (("localhost\x00", 443), (b"localhost", b"80\x00"), ("127.0.0.1", "1\x00")):
                with self.assertRaises(ValueError):
                    socket.getaddrinfo(host, port)
            native.assert_not_called()
        self.assertTrue(socket.getaddrinfo("127.0.0.1", 443, flags=socket.AI_NUMERICHOST))

    def test_optional_dictionary(self):
        self.assertEqual(dictionary._lazy_init(True), "local")
        with self.assertRaisesRegex(RuntimeError, "dictionary"):
            dictionary._lazy_init(False)
        self.assertFalse(downloads)

    def test_normal_chunked_response(self):
        body = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n"
        response = http.client.HTTPSConnection.response_class(
            types.SimpleNamespace(makefile=lambda _: io.BytesIO(body)))
        response.begin()
        self.assertEqual(response.read(), b"ok")

    def test_archive_default(self):
        # Exercise the filter alone without extracting any bytes.
        with tarfile.open(fileobj=io.BytesIO(), mode="w") as archive:
            check = archive._get_filter_function(None)
            self.assertEqual(check(tarfile.TarInfo("docs/file"), ".").name, "docs/file")
            with self.assertRaises(tarfile.FilterError):
                check(tarfile.TarInfo("docs/../file"), ".")


def check_installed_dictionary(guards):
    import pyopenjtalk
    runpy.run_path(str(guards))["install"]("voicebox")
    with (tempfile.TemporaryDirectory() as tmp,
          patch.object(pyopenjtalk, "OPEN_JTALK_DICT_DIR", str(Path(tmp)/"absent")),
          patch.object(pyopenjtalk, "urlopen", side_effect=AssertionError("Unexpected network")) as fetch):
        with unittest.TestCase().assertRaisesRegex(RuntimeError, "dictionary"):
            pyopenjtalk._lazy_init()
        fetch.assert_not_called()
        assert not list(Path(tmp).iterdir())
    print("PASS installed Open JTalk stopped before network and extraction")


def check_japanese(guards):
    with patch.object(socket.socket, "connect", side_effect=AssertionError("Unexpected network")):
        runpy.run_path(str(guards.with_name("runtime-check.py")))["check_japanese"]()
    print("PASS Voicebox offline Japanese phonemes")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--japanese"]:
        check_japanese(Path(sys.argv[2]) / GUARDS.name if len(sys.argv) == 3 else GUARDS)
        sys.exit(0)
    if sys.argv[1:2] == ["--installed-dictionary"]:
        check_installed_dictionary(Path(sys.argv[2]) / GUARDS.name if len(sys.argv) == 3 else GUARDS)
        sys.exit(0)
    downloads = []
    dictionary = types.ModuleType("pyopenjtalk")
    dictionary._extract_dic = lambda: downloads.append("attempt")
    dictionary._lazy_init = lambda exists: "local" if exists else dictionary._extract_dic()
    sys.modules["pyopenjtalk"] = dictionary
    runpy.run_path(str(GUARDS))["install"]("voicebox")
    unittest.main()
