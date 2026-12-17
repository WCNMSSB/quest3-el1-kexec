#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Inspect an Android full OTA and compare its stock kernel with known profiles.

This is read-only with respect to the device: it never flashes, builds, or
packages a kernel module. All downloads and extracted files go to --workdir.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import struct
import sys
import urllib.parse
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PROFILES = {
    "q3": {
        "device": "eureka",
        "release": "5.10.246-g6a992f155fc1",
        "profile": ROOT / "device/q3-52433670017700520",
    },
    "q3s": {
        "device": "panther",
        "release": "5.10.240-g9cb2f620a9a8",
        "profile": ROOT / "device",
        "config": ROOT / "device/stock-5.10.240-g9cb2f620a9a8.config",
        "symvers": ROOT / "device/stock-5.10.240-g9cb2f620a9a8.symvers",
        "hashes": {
            "config": "faf2707db94c3be93888f7b48385ad25594c94441287c58e59a4ce75d812279c",
            "symvers": "30f17326a9119f87d06fcfcec66915e165f736040af924c502cba4f1e8c13275",
        },
    },
}
MAX_OTA_SIZE = 4 * 1024**3


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def normalized_sha256(path):
    """Hash text profile data consistently across Windows/Linux line endings."""
    data = Path(path).read_bytes().replace(b"\r\n", b"\n")
    return hashlib.sha256(data).hexdigest()


def ota_extractor():
    source = ROOT / "scripts/extract-stock-ota.py"
    spec = importlib.util.spec_from_file_location("stock_ota", source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def get_input(value, destination, expected_sha256=None):
    is_url = "://" in value
    parsed = urllib.parse.urlparse(value) if is_url else None
    if is_url:
        if parsed.scheme != "https" or not parsed.netloc:
            raise ValueError("firmware URL must use HTTPS")
        request = urllib.request.Request(value, headers={"User-Agent": "QuestFirmwareInspector/1.0"})
        total = 0
        digest = hashlib.sha256()
        with urllib.request.urlopen(request, timeout=60) as response, destination.open("xb") as output:
            if not response.geturl().startswith("https://"):
                raise ValueError("firmware download redirected away from HTTPS")
            length = response.headers.get("Content-Length")
            if length and int(length) > MAX_OTA_SIZE:
                raise ValueError("OTA exceeds the 4 GiB download limit")
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_OTA_SIZE:
                    raise ValueError("OTA exceeds the 4 GiB download limit")
                output.write(chunk)
                digest.update(chunk)
        actual = digest.hexdigest()
    else:
        source = Path(value).expanduser().resolve()
        if not source.is_file():
            raise ValueError("firmware file does not exist: " + str(source))
        if source.stat().st_size > MAX_OTA_SIZE:
            raise ValueError("OTA exceeds the 4 GiB size limit")
        shutil.copyfile(source, destination)
        actual = sha256(destination)
    if expected_sha256 and actual.lower() != expected_sha256.lower():
        raise ValueError("firmware SHA-256 mismatch")
    return actual


def inspect(device, firmware_source, workdir, expected_sha256=None):
    if device not in PROFILES:
        raise ValueError("device must be q3 or q3s")
    workdir = Path(workdir).expanduser().resolve()
    if workdir == ROOT or ROOT in workdir.parents:
        raise ValueError("--workdir must be outside the project")
    workdir.mkdir(parents=True, exist_ok=False)

    report = {"selected_device": device, "workdir": str(workdir), "supported": False}
    try:
        if "://" not in firmware_source and Path(firmware_source).expanduser().resolve() == (workdir / "firmware.zip").resolve():
            raise ValueError("input OTA and output path must differ")
        firmware = workdir / "firmware.zip"
        report["firmware_sha256"] = get_input(firmware_source, firmware, expected_sha256)
        with zipfile.ZipFile(firmware) as archive:
            metadata = archive.read("META-INF/com/android/metadata").decode("utf-8")
        (workdir / "ota-metadata.txt").write_text(metadata, encoding="utf-8")
        values = dict(line.split("=", 1) for line in metadata.splitlines() if "=" in line)
        expected_device = PROFILES[device]["device"]
        actual_device = values.get("pre-device", "")
        report["ota_device"] = actual_device
        report["ota_build"] = values.get("post-build-incremental", "")
        if actual_device != expected_device:
            raise ValueError("selected %s, but OTA pre-device is %r (expected %s)" %
                             (device, actual_device, expected_device))

        ota_extractor().extract(firmware, workdir / "extracted", ["boot"])
        boot = (workdir / "extracted/boot.img").read_bytes()
        if boot[:8] != b"ANDROID!":
            raise ValueError("extracted boot partition has no Android boot image header")
        kernel_size = struct.unpack_from("<I", boot, 8)[0]
        header_version = struct.unpack_from("<I", boot, 40)[0]
        if header_version < 3 or kernel_size <= 0 or 4096 + kernel_size > len(boot):
            raise ValueError("unsupported or malformed Android boot image")
        kernel = boot[4096:4096 + kernel_size]
        matches = {m.decode("ascii") for m in re.findall(rb"Linux version ([0-9][^\x00 ]{0,127}) ", kernel)}
        if len(matches) != 1:
            raise ValueError("could not uniquely identify kernel release in boot image")
        release = matches.pop()
        report["kernel_release"] = release
        report["kernel_sha256"] = hashlib.sha256(kernel).hexdigest()
        known = PROFILES[device]["release"]
        report["known_profile_release"] = known
        if release != known:
            raise ValueError("kernel %s has no checked-in ABI profile for %s (known: %s)" %
                             (release, device, known))

        profile = PROFILES[device]
        files = {
            "config": profile.get("config", profile["profile"] / "stock.config"),
            "symvers": profile.get("symvers", profile["profile"] / "stock.symvers"),
        }
        missing = [str(path) for path in files.values() if not path.is_file()]
        if missing:
            raise ValueError("known profile is incomplete: " + ", ".join(missing))
        report["abi_profile"] = {key: {"path": str(path.relative_to(ROOT)),
                                      "sha256": normalized_sha256(path)}
                                 for key, path in files.items()}
        if device == "q3s":
            for key, path in files.items():
                if normalized_sha256(path) != profile["hashes"][key]:
                    raise ValueError("Q3S ABI profile checksum mismatch: " + key)
        if device == "q3":
            abi_path = profile["profile"] / "abi.json"
            abi = json.loads(abi_path.read_text(encoding="utf-8"))
            for key, path in files.items():
                if sha256(path) != abi["sha256"]["stock." + key]:
                    raise ValueError("Q3 ABI profile checksum mismatch: " + key)
            report["abi_manifest_sha256"] = sha256(abi_path)
        report["supported"] = True
        report["result"] = "matches an existing ABI profile; this script does not build a module"
    except Exception as error:
        report["error"] = str(error)
        report["result"] = "no verified build profile selected"
        (workdir / "firmware-report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        raise
    (workdir / "firmware-report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, choices=sorted(PROFILES), help="q3 or q3s")
    parser.add_argument("--firmware", required=True, help="HTTPS full-OTA URL or local OTA ZIP")
    parser.add_argument("--sha256", help="expected OTA SHA-256 (recommended for URLs)")
    parser.add_argument("--workdir", required=True, help="new output directory outside this project")
    args = parser.parse_args()
    try:
        result = inspect(args.device, args.firmware, args.workdir, args.sha256)
    except Exception as error:
        print("unsupported: " + str(error), file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
