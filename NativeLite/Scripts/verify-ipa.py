"""Check the unsigned Lite preview's archive and provenance after download."""

import argparse
import hashlib
import plistlib
from pathlib import Path
from zipfile import ZipFile

parser = argparse.ArgumentParser()
parser.add_argument("ipa", type=Path)
parser.add_argument("--commit", required=True, help="full Git commit from the build run")
parser.add_argument("--build", required=True)
parser.add_argument("--sha256", help="optional SHA-256 from the build run")
args = parser.parse_args()

root = "Payload/NativeLite.app/"
with ZipFile(args.ipa) as ipa:
    names = ipa.namelist()
    if len(names) != len(set(names)) or ipa.testzip() is not None:
        raise SystemExit("Invalid ZIP members")
    if any(name != "Payload/" and (
        not name.startswith(root) or ".." in name.split("/") or "\\" in name
    ) for name in names):
        raise SystemExit("Unexpected IPA layout")
    if root + "NativeLite" not in names or root + "Info.plist" not in names:
        raise SystemExit("Missing Lite executable or Info.plist")
    if any(name.startswith(root + "_CodeSignature/") or name in (
        root + "embedded.mobileprovision", root + "lampa_bridge.js", root + "www/index.html"
    ) for name in names):
        raise SystemExit("Unexpected signing or old Lampa resources")

    info = plistlib.loads(ipa.read(root + "Info.plist"))
    expected = {
        "CFBundleIdentifier": "com.steelsnake.ilampa.lite",
        "CFBundleDisplayName": "iLampa Lite",
        "CFBundleExecutable": "NativeLite",
        "CFBundleVersion": args.build,
        "MinimumOSVersion": "18.0",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "ILAMPA_LITE_GIT_COMMIT": args.commit,
    }
    for key, value in expected.items():
        if info.get(key) != value:
            raise SystemExit(f"Unexpected value for {key}: {info.get(key)!r}")
    version = info.get("CFBundleShortVersionString")
    if not isinstance(version, str) or not version:
        raise SystemExit("Missing marketing version")

with args.ipa.open("rb") as file:
    sha256 = hashlib.file_digest(file, "sha256").hexdigest()
if args.sha256 and args.sha256.lower() != sha256:
    raise SystemExit("IPA SHA-256 does not match")
print(f"Verified iLampa Lite {version} ({args.build}), commit {args.commit}")
print(f"SHA-256: {sha256}")
