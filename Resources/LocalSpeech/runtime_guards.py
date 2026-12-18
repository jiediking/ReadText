"""Process-local safeguards for Read Text's Python 3.12 services and model helper."""
import http.client
import re
import socket
import tarfile


class CheckedResponse(http.client.HTTPResponse):
    """Reject ambiguous framing before any consumer reads a response body."""

    def begin(self):
        super().begin()
        lengths = self.headers.get_all("Content-Length", [])
        if lengths and (len(lengths) != 1 or self.chunked or
                        not re.fullmatch(r"[0-9]+", lengths[0].strip(" \t"))):
            self.close()
            raise http.client.HTTPException("Invalid HTTP response length")

    def _read_next_chunk_size(self):
        # Keep the stdlib line limit, chunk extensions and IncompleteRead handling.
        line = self.fp.readline(http.client._MAXLINE + 1)
        if len(line) > http.client._MAXLINE:
            self.close()
            raise http.client.LineTooLong("chunk size")
        size = line[:-2].partition(b";")[0]
        if not line.endswith(b"\r\n") or not re.fullmatch(rb"[0-9a-fA-F]+", size):
            self.close()
            raise ValueError("Invalid HTTP chunk length")
        return int(size, 16)


def checked_member(member, dest):
    if ".." in member.name.split("/"):
        raise tarfile.FilterError("Unexpected parent directory in archive")
    return tarfile.data_filter(member, dest)


def dictionary_unavailable():
    raise RuntimeError("Automatic Open JTalk dictionary downloads are disabled")


def install(service):
    # Only invoked at child entry, before importing networking or backend packages.
    # No shared interpreter, site-packages or existing V2 data is modified.
    original = socket.getaddrinfo

    def resolve(host, port, *args, **kwargs):
        for value in (host, port):
            if ((isinstance(value, str) and "\0" in value) or
                    (isinstance(value, bytes) and b"\0" in value)):
                raise ValueError("Invalid address or port")
        return original(host, port, *args, **kwargs)

    socket.getaddrinfo = resolve
    http.client.HTTPConnection.response_class = CheckedResponse
    tarfile.TarFile.extraction_filter = staticmethod(checked_member)

    if service in ("voicebox", "worker"):
        # Misaki's normal Japanese path uses Cutlet. Keep local dictionaries usable
        # but never fetch and extract an unpinned archive when one is absent.
        try:
            import pyopenjtalk
        except ModuleNotFoundError as error:
            if error.name == "pyopenjtalk":
                return
            raise
        if not callable(getattr(pyopenjtalk, "_extract_dic", None)):
            raise RuntimeError("Review Open JTalk dictionary initialization")
        pyopenjtalk._extract_dic = dictionary_unavailable
