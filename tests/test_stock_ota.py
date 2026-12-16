#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Check reconstruction and integrity failures without a proprietary OTA."""
import bz2
import hashlib
import importlib.util
import lzma
from pathlib import Path
import struct
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location(
    "stock_ota", Path(__file__).resolve().parents[1] / "scripts/extract-stock-ota.py")
ota = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ota)


def varint(value):
    result = bytearray()
    while value > 127:
        result.append((value & 127) | 128)
        value >>= 7
    return bytes(result + bytes([value]))


def field(number, value):
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint(number << 3 | 2) + varint(len(value)) + value


def fixture(path, *, bad_operation=False, bad_partition=False, delta=False):
    # Extents are deliberately out of order: success must reconstruct the
    # partition, rather than concatenate decompressed operation blobs.
    block = 4096
    expected = b'A' * block + b'B' * block + bytes(block) + b'C' * block + b'D' * block
    blobs, ops = b'', b''
    for kind, data, extents in [(0, b'D' * block + b'A' * block, [4, 0]),
                                (1, b'B' * block, [1]), (8, b'C' * block, [3]),
                                (6, b'', [2])]:
        blob = {0: lambda d: d, 1: bz2.compress, 8: lzma.compress, 6: lambda d: d}[kind](data)
        op = field(1, kind)
        if kind != 6:
            digest = hashlib.sha256(blob).digest()
            op += field(2, len(blobs)) + field(3, len(blob))
            op += field(8, bytes(32) if bad_operation else digest)
        for extent in extents:
            op += field(6, field(1, extent) + field(2, 1))
        ops += field(8, op)
        blobs += blob
    digest = bytes(32) if bad_partition else hashlib.sha256(expected).digest()
    info = field(1, len(expected)) + field(2, digest)
    part = field(1, b'boot') + field(7, info) + ops
    manifest = field(3, block) + field(12, int(delta)) + field(13, part)
    header = struct.pack('>4sQQI', b'CrAU', 2, len(manifest), 0)
    with zipfile.ZipFile(path, 'w') as archive:
        archive.writestr('META-INF/com/android/metadata', 'pre-device=eureka\n')
        archive.writestr('payload.bin', header + manifest + blobs)
    return expected


class StockOTATest(unittest.TestCase):
    def test_reconstruct_and_verify(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            expected = fixture(root / 'ota.zip')
            report = ota.extract(root / 'ota.zip', root / 'out', ['boot'])
            self.assertEqual((root / 'out/boot.img').read_bytes(), expected)
            self.assertEqual(report['boot']['sha256'], hashlib.sha256(expected).hexdigest())
            with self.assertRaisesRegex(ValueError, 'already exists'):
                ota.extract(root / 'ota.zip', root / 'out', ['boot'])

    def test_integrity_and_delta_fail_closed(self):
        for option, error in [('bad_operation', 'operation hash'),
                              ('bad_partition', 'partition hash'), ('delta', 'delta OTA')]:
            with self.subTest(option=option), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                fixture(root / 'ota.zip', **{option: True})
                with self.assertRaisesRegex(ValueError, error):
                    ota.extract(root / 'ota.zip', root / 'out', ['boot'])
                self.assertFalse((root / 'out/boot.img').exists())


if __name__ == '__main__':
    unittest.main()
