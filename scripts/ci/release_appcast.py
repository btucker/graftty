"""Preserve published feed history and verify the next signed Sparkle update."""

import argparse
import base64
import hashlib
import json
import plistlib
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import xml.parsers.expat
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from zipfile import ZipFile


REPO = "btucker/graftty"
FEED_URL = f"https://raw.githubusercontent.com/{REPO}/main/appcast.xml"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ED_SIGNATURE = f"{{{SPARKLE}}}edSignature"
TEXT_FIELDS = {
    "title", "pubDate", "description", f"{{{SPARKLE}}}version",
    f"{{{SPARKLE}}}shortVersionString", f"{{{SPARKLE}}}minimumSystemVersion",
}
# SUPublicEDKey from the Developer ID-signed Graftty bundle.
PUBLIC_KEY = base64.b64decode("CE9gods92d0ACzxxj85iTEaMxeF/kdJNjKRBdoLaOFY=")
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")
SEMVER = re.compile(
    r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-(?P<prerelease>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
)


def read_feed(data):
    """Return direct channel items and their byte spans in the original feed."""
    parser = xml.parsers.expat.ParserCreate(namespace_separator=" ")
    path = []
    spans = []

    def start(name, _attributes):
        path.append(name)
        if path == ["rss", "channel", "item"]:
            spans.append((parser.CurrentByteIndex, None))

    def end(_name):
        if path == ["rss", "channel", "item"]:
            close = parser.CurrentByteIndex
            if not data.startswith(b"</item", close):
                raise ValueError("Expected an explicit closing item tag")
            spans[-1] = (spans[-1][0], data.index(b">", close) + 1)
        path.pop()

    def reject_doctype(*_args):
        raise ValueError("Appcasts must not contain a DOCTYPE")

    parser.StartElementHandler = start
    parser.EndElementHandler = end
    parser.StartDoctypeDeclHandler = reject_doctype
    parser.Parse(data, True)
    root = ET.fromstring(data)
    channels = root.findall("channel")
    if root.tag != "rss" or len(channels) != 1:
        raise ValueError("Expected a single RSS channel")
    return channels[0].findall("item"), spans


def one(element, tag):
    matches = element.findall(tag)
    if len(matches) != 1:
        raise ValueError(f"Expected one {tag} element")
    return matches[0]


def build_number(item):
    build = one(item, f"{{{SPARKLE}}}version").text
    if not build or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", build):
        raise ValueError("Expected a three-component Sparkle build number")
    return tuple(map(int, build.split(".")))


def verify_feed(base, candidate):
    old_items, _ = read_feed(base)
    new_items, spans = read_feed(candidate)
    if not old_items or len(new_items) != len(old_items) + 1:
        raise ValueError("Expected exactly one new feed entry")
    start, end = spans[0]
    next_start, _ = spans[1]
    if candidate[end:next_start].strip() or candidate[:start] + candidate[next_start:] != base:
        raise ValueError("Only prepend the new item; preserve the published feed bytes")
    if build_number(new_items[0]) <= max(map(build_number, old_items)):
        raise ValueError("The new build must be newer than all published builds")
    return new_items[0]


def preserve_history(base, generated):
    old_items, old_spans = read_feed(base)
    new_items, new_spans = read_feed(generated)
    old_builds = list(map(build_number, old_items))
    new_builds = list(map(build_number, new_items))
    if new_builds == old_builds:
        return base
    if not old_spans or new_builds[1:] != old_builds:
        raise ValueError("The updater did not prepend exactly one new build")
    start, end = new_spans[0]
    offset, _ = old_spans[0]
    indentation = base[base.rfind(b"\n", 0, offset) + 1:offset]
    if indentation.strip():
        indentation = b""
    candidate = base[:offset] + generated[start:end] + b"\n" + indentation + base[offset:]
    verify_feed(base, candidate)
    return candidate


@dataclass(frozen=True)
class Release:
    version: str
    build: str
    minimum_system_version: str
    prerelease: bool
    length: int
    signature: bytes

    @property
    def tag(self):
        return f"v{self.version}"

    @property
    def filename(self):
        return f"Graftty-{self.version}.zip"


def item_fields(item):
    version = one(item, f"{{{SPARKLE}}}shortVersionString").text or ""
    match = SEMVER.fullmatch(version)
    if not match:
        raise ValueError("Invalid release version")
    prerelease = match["prerelease"]
    if prerelease and any(
        part.isdigit() and len(part) > 1 and part.startswith("0")
        for part in prerelease.split(".")
    ):
        raise ValueError("Numeric prerelease identifiers cannot start with zero")
    channel_tag = f"{{{SPARKLE}}}channel"
    text_fields = TEXT_FIELDS | ({channel_tag} if prerelease else set())
    if item.attrib or Counter(child.tag for child in item) != Counter(text_fields | {"enclosure"}):
        raise ValueError("Unexpected release item fields")
    fields = {child.tag: child for child in item}
    if any(fields[tag].attrib or len(fields[tag]) for tag in text_fields):
        raise ValueError("Release item fields must contain text only")
    if prerelease and fields[channel_tag].text != "prerelease":
        raise ValueError("Sparkle channel does not match the release version")
    enclosure = fields["enclosure"]
    # Sparkle gives some enclosure attributes precedence over item fields.
    if set(enclosure.attrib) != {"url", "length", "type", ED_SIGNATURE} or len(enclosure) or enclosure.text:
        raise ValueError("Unexpected release enclosure fields")
    length = enclosure.get("length", "")
    signature = base64.b64decode(enclosure.get(ED_SIGNATURE, ""), validate=True)
    url = f"https://github.com/{REPO}/releases/download/v{version}/Graftty-{version}.zip"
    if enclosure.get("url") != url or enclosure.get("type") != "application/octet-stream":
        raise ValueError("Enclosure must point to the matching Graftty release ZIP")
    if not re.fullmatch(r"[1-9][0-9]*", length) or len(signature) != 64:
        raise ValueError("Invalid enclosure length or Ed25519 signature")
    return Release(version, fields[f"{{{SPARKLE}}}version"].text,
                   fields[f"{{{SPARKLE}}}minimumSystemVersion"].text,
                   bool(prerelease), int(length), signature)


def verify_signature(archive, signature, public_key):
    with tempfile.TemporaryDirectory() as directory:
        key = Path(directory) / "sparkle.der"
        signature_file = Path(directory) / "sparkle.sig"
        key.write_bytes(ED25519_SPKI_PREFIX + public_key)
        signature_file.write_bytes(signature)
        subprocess.run(
            ["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER",
             "-inkey", key, "-sigfile", signature_file, "-in", archive],
            check=True,
        )


def verify_release(release):
    metadata = json.loads(subprocess.check_output(
        ["gh", "api", f"repos/{REPO}/releases/tags/{release.tag}"],
    ))
    if metadata["draft"] or metadata["prerelease"] != release.prerelease:
        raise ValueError("GitHub release and appcast channel disagree")
    assets = [asset for asset in metadata["assets"] if asset["name"] == release.filename]
    if len(assets) != 1 or assets[0]["size"] != release.length:
        raise ValueError("The GitHub release ZIP is missing or has a different length")

    with tempfile.TemporaryDirectory() as directory:
        archive = Path(directory) / release.filename
        subprocess.run(["gh", "release", "download", release.tag, "--repo", REPO,
                        "--pattern", release.filename, "--output", archive], check=True)
        with archive.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if archive.stat().st_size != release.length or assets[0]["digest"] != f"sha256:{digest}":
            raise ValueError("Downloaded ZIP differs from the published release asset")
        verify_signature(archive, release.signature, PUBLIC_KEY)
        with ZipFile(archive) as bundle:
            info = plistlib.loads(bundle.read("Graftty.app/Contents/Info.plist"))
        expected = {
            "CFBundleIdentifier": "com.graftty.app",
            "CFBundleShortVersionString": release.version,
            "CFBundleVersion": release.build,
            "LSMinimumSystemVersion": release.minimum_system_version,
            "SUFeedURL": FEED_URL,
            "SUPublicEDKey": base64.b64encode(PUBLIC_KEY).decode(),
        }
        if any(info.get(key) != value for key, value in expected.items()):
            raise ValueError("The signed bundle metadata does not match the appcast")
    print(f"Verified {release.tag} build {release.build} and preserved appcast history.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["preserve", "verify"])
    parser.add_argument("base", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    base, candidate = args.base.read_bytes(), args.candidate.read_bytes()
    if args.command == "preserve":
        args.candidate.write_bytes(preserve_history(base, candidate))
    else:
        verify_release(item_fields(verify_feed(base, candidate)))


if __name__ == "__main__":
    main()
