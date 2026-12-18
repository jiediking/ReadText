"""Test public release verification without GitHub, local tags or a real DMG."""
from hashlib import sha256
from pathlib import Path
import plistlib
import runpy
import unittest

checker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Scripts/check-release.py"))
app, installer = "a" * 40, "b" * 40
repo = checker["REPO"]
dmg = "Read-Text-1.2.3-macOS-arm64.dmg"
digest = sha256(b"image").hexdigest()


class ReleaseChecks(unittest.TestCase):
    def setUp(self):
        self.body = (f"[Source commit]({repo}/commit/{app})\n"
                     f"[Installer revision]({repo}/commit/{installer})")
        self.info = dict(CFBundleVersion="12", CFBundleShortVersionString="1.2.3")
        self.script = f"version='1.2.3'\nbuild='12'\ndigest='{digest}'\n".encode()
        self.template = b"version=''\nbuild=''\ndigest=''\n"

    def check(self, baseline=digest, extra=b"", damaged=False):
        files = {dmg: b"image", "install.sh": self.script}
        files["SHA256SUMS.txt"] = b"".join(
            f"{sha256(data).hexdigest()}  {name}\n".encode() for name, data in files.items()
        ) + extra
        assets = [dict(name=name, digest="sha256:" + sha256(data).hexdigest())
                  for name, data in files.items()]
        if damaged:
            files[dmg] += b"!"
        sources = {(app, "Info.plist"): plistlib.dumps(self.info),
                   (installer, "install.sh"): self.template, (app, "install.sh"): self.template + b"# old"}
        checker["verify"]("v1.2.3", dict(tag_name="v1.2.3", body=self.body, assets=assets),
                          app, files.__getitem__, lambda rev, path: sources[rev, path], baseline)

    def test_assets(self):
        self.check()
        with self.assertRaisesRegex(ValueError, "baseline"):
            self.check("0" * 64)
        with self.assertRaisesRegex(ValueError, "GitHub digest"):
            self.check(damaged=True)
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            self.check(extra=b"unexpected\n")

    def test_links(self):
        original = self.body
        self.body = original.replace(app, installer)
        with self.assertRaisesRegex(ValueError, "Source commit"):
            self.check()
        self.body = original.replace(installer, app)
        with self.assertRaisesRegex(ValueError, "Installer differs"):
            self.check()

    def test_ambiguous_pins(self):
        self.template += b"build='99'\n"
        self.script += b"build='99'\n"
        with self.assertRaisesRegex(ValueError, "installer field"):
            self.check()

    def test_unpinned_template(self):
        self.template = self.template.replace(b"\n", b"\r\n")
        self.script = self.template
        with self.assertRaisesRegex(ValueError, "installer field"):
            self.check()

    def test_ambiguous_link(self):
        self.body += "\n[installer revision](https://example.org/wrong)"
        with self.assertRaisesRegex(ValueError, "installer revision"):
            self.check()

    def test_pins(self):
        original = self.script
        for pin in (b"1.2.3", b"'12'", digest.encode()):
            self.script = original.replace(pin, b"wrong")
            with self.assertRaisesRegex(ValueError, "Installer differs"):
                self.check()
        self.info["CFBundleShortVersionString"] = "9.9.9"
        with self.assertRaisesRegex(ValueError, "version"):
            self.check()


if __name__ == "__main__":
    unittest.main()
