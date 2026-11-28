"""Check the unsigned Lite preview's archive and provenance after download."""

import argparse
import hashlib
import plistlib
from pathlib import Path
from zipfile import ZipFile


def sha256_stream(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


parser = argparse.ArgumentParser()
parser.add_argument("ipa", type=Path)
parser.add_argument("--commit", required=True, help="full Git commit from the build run")
parser.add_argument("--build", required=True)
parser.add_argument("--sha256", help="optional SHA-256 from the build run")
parser.add_argument("--with-torrent", action="store_true",
                    help="require native torrent link evidence and bundled notices")
parser.add_argument("--display-name", default="iLampa Lite")
args = parser.parse_args()

root = "Payload/NativeLite.app/"
notices = root + "ThirdPartyNotices/"
torrent_keys = ("ILAMPA_LITE_NATIVE_TORRENT", "ILAMPA_LITE_LIBTORRENT_COMMIT", "ILAMPA_LITE_TORRENT_LINK_SHA256")
# Names and SHA-256 for the unmodified upstream notices from the pinned sources.
torrent_notices = {
    "libtorrent-COPYING.txt": "f4b492afbde73d2f4e051050a619622876a13b77e7b8b6ea3ec2868a6929b31b",
    "libtorrent-LICENSE.txt": "77d319baf9b855d3f41e7a8a05ce90d407be1396b16a362bea2351bff7e3ce46",
    "libtorrent-ed25519-LICENSE.txt": "74390004d59f722f396bbc961e509a31f2aca8e01942c7b2f9fce14aab4e3803",
    "libtorrent-puff.hpp": "7a8be3114e2ebd39c83fe8a95ef2b97f4abe1ea85a56d3a75a0b9e54852424e5",
    "libtorrent-apple-route.h": "3a32fc91cdb7ea12d0acc468072ae4e9de163939872ff277391032d8d4fc8929",
    "Apple-APSL-2.0.txt": "e5881019d8766c1e88a5fe1dbca4ba40c78011d41fcb18f6e9f50df60182685b",
    "try_signal-LICENSE.txt": "18a7c1435a7a7ebc120a181c7309d0d7dfcbec76be4950ff23c9aa37f9c93725",
    "Boost-LICENSE_1_0.txt": "c9bff75738922193e67fa726fa225535870d2aa1059f91452c411736284ad566",
}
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
        "CFBundleDisplayName": args.display_name,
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
    if args.display_name == "iLampa UX 1.3":
        orientations = info.get("UISupportedInterfaceOrientations~iphone", info.get("UISupportedInterfaceOrientations", []))
        if not {"UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight"} <= set(orientations):
            raise SystemExit("Missing supported scene orientations for the UX player")
        if "audio" not in info.get("UIBackgroundModes", []):
            raise SystemExit("Missing background playback declaration for PiP")
        if any("ux_prototype" in name.lower() for name in names):
            raise SystemExit("Prototype assets must not be in the native IPA")

    if args.with_torrent:
        enabled, dependency, link_digest = (info.get(key) for key in torrent_keys)
        if enabled is not True or dependency != "87b77c039e98200e0e7625ddc5bdc55b44c7f2c1":
            raise SystemExit("Missing native torrent build marker or unexpected libtorrent pin")
        # The packager records this digest only after checking the device link
        # map. Bind that build evidence to the executable inside this archive.
        with ipa.open(root + "NativeLite") as executable:
            if link_digest != sha256_stream(executable):
                raise SystemExit("Native torrent link evidence does not match the executable")
        for name, digest in torrent_notices.items():
            entry = notices + name
            if entry not in names or hashlib.sha256(ipa.read(entry)).hexdigest() != digest:
                raise SystemExit(f"Missing or changed torrent redistribution notice: {name}")
    elif any(key in info for key in torrent_keys) or any(name.startswith(notices) for name in names):
        raise SystemExit("Unexpected native torrent metadata or notices; use --with-torrent for that variant")

with args.ipa.open("rb") as file:
    sha256 = sha256_stream(file)
if args.sha256 and args.sha256.lower() != sha256:
    raise SystemExit("IPA SHA-256 does not match")
print(f"Verified {args.display_name} {version} ({args.build}), commit {args.commit}")
if args.with_torrent:
    print("Verified native torrent compile/link evidence and notices (not on-device runtime or playback)")
print(f"SHA-256: {sha256}")
