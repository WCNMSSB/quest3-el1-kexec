#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Extract selected partitions from a full Android OTA ZIP (no dependencies).

Verifies operation and partition SHA-256 hashes. Delta operations are rejected;
this tool never flashes a device. See Android update_engine/update_metadata.proto
for the protobuf field numbers used below.
"""
import argparse
import bz2
import hashlib
import json
import lzma
from pathlib import Path
import struct
import zipfile


def varint(data, pos):
    value = 0
    for shift in range(0, 70, 7):
        if pos >= len(data):
            raise ValueError("truncated protobuf varint")
        byte = data[pos]
        pos += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, pos
    raise ValueError("oversized protobuf varint")


def fields(data):
    result = {}
    pos = 0
    while pos < len(data):
        tag, pos = varint(data, pos)
        number, wire = tag >> 3, tag & 7
        if wire == 0:
            value, pos = varint(data, pos)
        elif wire in (1, 2, 5):
            if wire == 2:
                size, pos = varint(data, pos)
            else:
                size = 8 if wire == 1 else 4
            value = data[pos:pos + size]
            if len(value) != size:
                raise ValueError("truncated protobuf field")
            pos += size
        else:
            raise ValueError("unsupported protobuf wire type %d" % wire)
        result.setdefault(number, []).append(value)
    return result


def one(message, key, default=None):
    return message.get(key, [default])[0]


def extract(ota, out, partitions):
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    report = {}
    with zipfile.ZipFile(ota) as archive, archive.open("payload.bin") as payload:
        metadata = archive.read("META-INF/com/android/metadata").decode()
        (out / "ota-metadata.txt").write_text(metadata, encoding="utf-8")
        magic, version, manifest_size, signature_size = struct.unpack(">4sQQI", payload.read(24))
        if magic != b"CrAU" or version != 2:
            raise ValueError("only payload version 2 is supported")
        manifest = fields(payload.read(manifest_size))
        if one(manifest, 12, 0):
            raise ValueError("delta OTA requires old images; use a full OTA")
        blob_start = 24 + manifest_size + signature_size
        block = one(manifest, 3, 4096)
        available = {one(p, 1).decode(): p for p in map(fields, manifest.get(13, []))}
        missing = set(partitions) - available.keys()
        if missing:
            raise ValueError("missing partitions: " + ", ".join(sorted(missing)))
        for name in partitions:
            if not name.replace("_", "").isalnum():
                raise ValueError("invalid partition name")
            part = available[name]
            info = fields(one(part, 7))
            size, expected = one(info, 1), one(info, 2)
            path = out / (name + ".img")
            partial = out / (name + ".img.partial")
            if path.exists() or partial.exists():
                raise ValueError("output already exists: %s" % path)
            print("Extracting %s (%d bytes)" % (name, size), flush=True)
            with partial.open("w+b") as image:
                image.truncate(size)
                for op in map(fields, part.get(8, [])):
                    kind = one(op, 1)
                    if kind not in (0, 1, 6, 8):
                        raise ValueError("unsupported OTA operation %d" % kind)
                    extents = [fields(e) for e in op.get(6, [])]
                    length = sum(one(e, 2) for e in extents) * block
                    if kind == 6:
                        data = bytes(length)
                    else:
                        payload.seek(blob_start + one(op, 2, 0))
                        blob = payload.read(one(op, 3, 0))
                        if len(blob) != one(op, 3, 0):
                            raise ValueError("truncated operation")
                        digest = one(op, 8)
                        if digest and hashlib.sha256(blob).digest() != digest:
                            raise ValueError("operation hash mismatch")
                        data = {0: lambda b: b, 1: bz2.decompress, 8: lzma.decompress}[kind](blob)
                    if len(data) > length:
                        raise ValueError("operation exceeds destination extents")
                    data = data.ljust(length, b"\0")
                    pos = 0
                    for extent in extents:
                        start, count = one(extent, 1) * block, one(extent, 2) * block
                        if start + count > size:
                            raise ValueError("extent exceeds partition")
                        image.seek(start)
                        image.write(data[pos:pos + count])
                        pos += count
                image.seek(0)
                hasher = hashlib.sha256()
                for chunk in iter(lambda: image.read(1 << 20), b""):
                    hasher.update(chunk)
                digest = hasher.hexdigest()
            if not expected or digest != expected.hex():
                partial.unlink()
                raise ValueError("partition hash mismatch: " + name)
            partial.rename(path)
            report[name] = {"size": size, "sha256": digest}
    (out / "partitions.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ota")
    parser.add_argument("--out", required=True)
    parser.add_argument("--partitions", nargs="+", default=["boot", "vendor_boot", "dtbo"])
    args = parser.parse_args()
    extract(args.ota, args.out, args.partitions)
