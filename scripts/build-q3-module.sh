#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Use a prepared stock output tree; never relabel a different kernel as Q3.
set -euo pipefail
[[ $# == 2 ]] || { echo "Usage: $0 /prepared/q3-stock-output /external/new-module-output" >&2; exit 2; }
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
kdir=$(realpath -- "$1")
output=$(realpath -m -- "$2")
case "$output/" in
    "$root/"*) echo 'Module output must be outside the project' >&2; exit 2 ;;
esac
[[ ! -e $output ]] || { echo "Output already exists: $output" >&2; exit 2; }
profile="$root/device/q3-52433670017700520"
source "$profile/device-profile.sh"
[[ $(cat "$kdir/include/config/kernel.release") == "$STOCK_RELEASE" ]] || {
    echo "Expected $STOCK_RELEASE output tree" >&2; exit 1;
}
# Permit only version/debug and host compiler capability differences.
python3 - "$profile/stock.config" "$kdir/.config" <<'PY'
import re, sys
def config(path):
    result = {}
    for line in open(path):
        m = re.match(r'(CONFIG_\w+)=(.*)|# (CONFIG_\w+) is not set', line)
        if m:
            key = m[1] or m[3]
            if not re.fullmatch(r'CONFIG_(LOCALVERSION|LOCALVERSION_AUTO|DEBUG_INFO\w*|PAHOLE_HAS\w*|CC_CAN_LINK\w*)', key):
                result[key] = m[2] if m[1] else 'n'
    return result
a, b = map(config, sys.argv[1:])
diff = [k for k in a.keys() | b.keys() if a.get(k, 'n') != b.get(k, 'n')]
if diff:
    sys.exit('Stock config mismatch: ' + ', '.join(sorted(diff)))
PY
cp "$profile/stock.symvers" "$kdir/Module.symvers"
python3 - "$root" "$output" <<'PY'
from pathlib import Path
import shutil, sys
root, output = map(Path, sys.argv[1:])
for subdir in ('kernel', 'include'):
    shutil.copytree(root / subdir, output / subdir,
                    ignore=shutil.ignore_patterns('*.o', '*.ko', '*.mod', '*.mod.c',
                                                 '*.cmd', '*.o.d', '*.symversions',
                                                 'Module.symvers', 'modules.order',
                                                 '.tmp_versions', '.thinlto-cache'))
PY
LOCALVERSION= QUEST_EL1_MODULE_DIR="$output/kernel" \
    bash "$root/scripts/build-module.sh" "$kdir"
python3 "$root/scripts/check-module-abi.py" --symvers "$profile/stock.symvers" \
    --vermagic "$STOCK_RELEASE SMP preempt mod_unload modversions aarch64" \
    "$output/kernel/quest_el1_kexec.ko"
