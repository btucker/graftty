import subprocess
import tempfile
import unittest
from pathlib import Path

from release_appcast import item_fields, preserve_history, verify_feed, verify_signature


SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
HEADER = f'<rss xmlns:sparkle="{SPARKLE}"><channel>\n'.encode()
FOOTER = b"</channel></rss>\n"


def item(version, build, channel=b"", notes=b"Notes"):
    return (
        b"    <item>\n"
        b"        <title>Version " + version + b"</title>\n"
        + channel
        + b"        <sparkle:version>" + build + b"</sparkle:version>\n"
        b"        <sparkle:shortVersionString>" + version + b"</sparkle:shortVersionString>\n"
        b"        <pubDate>Mon, 07 Dec 2026 23:10:22 +0000</pubDate>\n"
        b"        <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>\n"
        b"        <description><![CDATA[" + notes + b"]]></description>\n"
        b'        <enclosure length="123" type="application/octet-stream" sparkle:edSignature="'
        + b"A" * 86 + b"==" + b'" url="https://github.com/btucker/graftty/releases/download/v'
        + version + b"/Graftty-" + version + b'.zip"/>\n'
        b"    </item>\n"
    )


OLD = item(b"0.9.0", b"100.92.00", notes=b"\n<item>Embedded markup</item>\n")
NEW = item(b"0.9.1", b"100.93.00")
BASE = HEADER + b"<!-- <item>not an entry</item> -->\n" + OLD + FOOTER
UPDATE = BASE.replace(OLD, NEW + OLD)


class AppcastTests(unittest.TestCase):
    def test_prepend_keeps_original_cdata_whitespace_and_comments(self):
        generated = HEADER + NEW + OLD.replace(b"Embedded markup", b"Re-encoded") + FOOTER
        self.assertEqual(preserve_history(BASE, generated), UPDATE)

    def test_idempotent_generation_returns_original_bytes(self):
        self.assertEqual(preserve_history(BASE, HEADER + OLD + FOOTER), BASE)

    def test_feed_only_adds_one_item_and_keeps_history_exact(self):
        self.assertEqual(verify_feed(BASE, UPDATE).findtext("title"), "Version 0.9.1")
        for invalid in (
            UPDATE.replace(b"Embedded markup", b"Re-encoded"),
            UPDATE.replace(b"not an entry", b"changed"),
            UPDATE.replace(NEW, NEW + NEW),
            UPDATE.replace(b"100.93.00", b"100.91.00"),
            UPDATE.replace(NEW + OLD, OLD + NEW),
            UPDATE.replace(NEW, b""),
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                verify_feed(BASE, invalid)

    def test_release_fields_bind_version_channel_and_url(self):
        self.assertEqual(item_fields(verify_feed(BASE, UPDATE)).tag, "v0.9.1")
        channel = b"<sparkle:channel>prerelease</sparkle:channel>"
        beta = item(b"0.9.1-beta.1", b"100.93.00", channel)
        self.assertTrue(item_fields(verify_feed(BASE, UPDATE.replace(NEW, beta))).prerelease)
        for invalid in (
            NEW.replace(b"        <pubDate>", channel + b"        <pubDate>"),
            NEW.replace(b"https://github.com", b"https://example.com"),
            NEW.replace(b"length=\"123\"", b"length=\"0\""),
            NEW.replace(b"A" * 86, b"A" * 82),
            NEW.replace(b"<enclosure ", b'<enclosure sparkle:version="9999.99.99" '),
            NEW.replace(b"<enclosure ", b'<enclosure sparkle:shortVersionString="42.0.0" '),
            NEW.replace(b"<enclosure ", b'<enclosure sparkle:installationType="package" '),
            NEW.replace(b"</item>", b"<sparkle:deltas/></item>"),
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                item_fields(verify_feed(BASE, UPDATE.replace(NEW, invalid)))

    def test_signed_zip_rejects_changed_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key, public, signature, zip_path = [
                root / name for name in ("key.pem", "public.der", "sig", "asset.zip")
            ]
            zip_path.write_bytes(b"release asset")
            subprocess.run(["openssl", "genpkey", "-algorithm", "Ed25519", "-out", key], check=True)
            subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER",
                            "-out", public], check=True)
            subprocess.run(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key,
                            "-in", zip_path, "-out", signature], check=True)
            verify_signature(zip_path, signature.read_bytes(), public.read_bytes()[-32:])
            zip_path.write_bytes(b"modified asset")
            with self.assertRaises(subprocess.CalledProcessError):
                verify_signature(zip_path, signature.read_bytes(), public.read_bytes()[-32:])


if __name__ == "__main__":
    unittest.main()
