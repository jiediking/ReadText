"""Read-only checks for public Read Text releases. Never run downloaded code."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
REPO = "https://github.com/jiediking/ReadText"
API = "https://api.github.com/repos/jiediking/ReadText"


def fetch(url, accept="*/*"):
    return subprocess.check_output([
        "/usr/bin/curl", "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
        "-H", f"Accept: {accept}", "--retry", "2", "--max-time", "90", "--max-filesize", "134217728", url,
    ])


def public_commit(ref):
    return fetch(f"{API}/commits/{ref}", "application/vnd.github.sha").decode("ascii").strip()


def source(commit, path):
    # An independent installer revision may exist locally but not on GitHub.
    if path == "install.sh" and public_commit(commit) != commit:
        raise ValueError("Cannot verify the public installer commit")
    return subprocess.check_output(["git", "--no-replace-objects", "cat-file", "blob", f"{commit}:{path}"], cwd=ROOT)


def verify(tag, release, app, read_asset, read_source, expected_dmg=None):
    version = tag[1:]
    dmg = f"Read-Text-{version}-macOS-arm64.dmg"
    names = (dmg, "install.sh", "SHA256SUMS.txt")
    assets = {item["name"]: item["digest"] for item in release["assets"]}
    if release["tag_name"] != tag or len(release["assets"]) != 3 or set(assets) != set(names):
        raise ValueError("Unexpected tag or release attachments")

    def link(label):
        urls = re.findall(rf"\[{label}\]\(([^)]*)\)", release["body"] or "", re.IGNORECASE)
        pattern = rf"{re.escape(REPO)}/commit/([0-9a-f]{{40}})"
        match = re.fullmatch(pattern, urls[0], re.IGNORECASE | re.ASCII) if len(urls) == 1 else None
        if not match:
            raise ValueError(f"Expected one {label} link to a full commit")
        return match[1].lower()

    if link("Source commit") != app:
        raise ValueError("Source commit differs from the release tag")
    installer = link("installer revision")
    info = plistlib.loads(read_source(app, "Info.plist"))
    build = info["CFBundleVersion"]
    if info["CFBundleShortVersionString"] != version or not re.fullmatch("[1-9][0-9]{0,8}", build):
        raise ValueError("Unexpected version or build in tagged Info.plist")

    files = {name: read_asset(name) for name in names}
    hashes = {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}
    for name in names:
        if assets[name] != "sha256:" + hashes[name]:
            raise ValueError(f"GitHub digest mismatch for {name}")
    if expected_dmg is not None and hashes[dmg] != expected_dmg:
        raise ValueError("DMG differs from the supplied baseline")
    lines = files["SHA256SUMS.txt"].decode("ascii").removesuffix("\n").split("\n")
    if sorted(lines) != sorted(f"{hashes[name]}  {name}" for name in (dmg, "install.sh")):
        raise ValueError("Incorrect SHA256SUMS.txt")

    template = read_source(installer, "install.sh")
    for key, value in (("version", version), ("build", build), ("digest", hashes[dmg])):
        # Match the column-zero assignments replaced by Scripts/package.sh.
        field = re.compile(f"^{key}=.*".encode(), re.M)
        if field.findall(template) != [f"{key}=''".encode()]:
            raise ValueError(f"Missing or ambiguous installer field: {key}")
        template = field.sub(f"{key}='{value}'".encode(), template)
    if files["install.sh"] != template:
        raise ValueError("Installer differs from the linked template with release pins")
    return f"{tag} build {build}, app {app}, installer {installer}, DMG SHA-256 {hashes[dmg]}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("--expected-dmg", help="Trusted pre-update SHA-256")
    args = parser.parse_args()
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", args.tag):
        parser.error("Expected a tag such as v0.1.8")
    try:
        metadata = json.loads(fetch(f"{API}/releases/tags/{args.tag}"))
        commit = public_commit(f"refs/tags/{args.tag}")
        result = verify(args.tag, metadata, commit,
                        lambda name: fetch(f"{REPO}/releases/download/{args.tag}/{name}"),
                        source, args.expected_dmg)
    except (ValueError, TypeError, KeyError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"FAIL {error}")
    print("PASS", result)
