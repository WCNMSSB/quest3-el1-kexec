#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Recover stock config/export CRCs from boot.img and recovered kallsyms.

The kallsyms input can come from the running device or an offline decoder.
No absolute runtime addresses are included in the resulting profile.
"""
import argparse
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
import re


def prepare(boot, kallsyms, out):
    spec = importlib.util.spec_from_file_location(
        "stock_symvers", Path(__file__).with_name("stock-symvers.py"))
    stock = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(stock)
    boot_data = Path(boot).read_bytes()
    image = stock.kernel_from_boot(boot_data)
    syms = stock.load_kallsyms(kallsyms)
    # An offline decoder can guess the wrong base. Check an independently
    # recognizable string before trusting recovered symbol addresses.
    banner_offset = syms["linux_banner"] - syms["_text"]
    if not 0 <= banner_offset < len(image):
        raise ValueError("linux_banner lies outside Image")
    banner = stock.cstr(image, banner_offset)
    match = re.match(r"Linux version (\S+) ", banner)
    if not match:
        raise ValueError("kallsyms addresses do not locate Linux banner")
    start = image.index(b"IKCFG_ST") + 8
    end = image.index(b"IKCFG_ED", start)
    config = gzip.decompress(image[start:end])
    rows = stock.extract(image, syms)
    if not rows or len({r[0] for r in rows}) != len(rows):
        raise ValueError("empty or duplicate exports")
    exports = "".join("0x%08x\t%s\tvmlinux\t%s\t%s\n" % (crc, name, kind, ns)
                      for name, crc, kind, ns in rows).encode()
    out = Path(out)
    for name in ("stock.config", "stock.symvers", "abi.json"):
        if (out / name).exists():
            raise ValueError("output already exists: %s" % (out / name))
    out.mkdir(parents=True, exist_ok=True)
    (out / "stock.config").write_bytes(config)
    (out / "stock.symvers").write_bytes(exports)
    result = {
        "kernel_release": match[1], "linux_banner": banner,
        "exports": len(rows),
        "sha256": {"boot.img": hashlib.sha256(boot_data).hexdigest(),
                   "Image": hashlib.sha256(image).hexdigest(),
                   "stock.config": hashlib.sha256(config).hexdigest(),
                   "stock.symvers": hashlib.sha256(exports).hexdigest()},
    }
    (out / "abi.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print("%s: %d exports" % (match[1], len(rows)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--boot", required=True)
    parser.add_argument("--kallsyms", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    prepare(args.boot, args.kallsyms, args.out)
