#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# Quest 3 / Quest 3S 通用一键加载与热重载 (kexec) 脚本
# 所有硬件路径（SDAM、qseecom、mem_dump）、ZIP 产物、内存保留区（rmem + secure）
# 与 2 MiB 对齐目标物理地址均在运行时自动探测，尽量适配不同固件版本。
#
# 用法：
#   sh load_and_kexec.sh --dry-run   # 推荐首次：解压+加载+自动探测+装载+演练，不跳转
#   sh load_and_kexec.sh             # 默认：完成后倒计时 5 秒热重载（Ctrl+C 可取消）
#   sh load_and_kexec.sh --yes       # 直接热重载不等待

set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DIR=${DIR:-/data/local/tmp/q3}
LOG="$DIR/handoff.log"

# 自动定位 Download 目录
if [ -z "${DOWNLOAD_DIR:-}" ]; then
    for cand in /sdcard/Download /storage/emulated/0/Download "$SCRIPT_DIR" "$PWD"; do
        if [ -d "$cand" ]; then
            DOWNLOAD_DIR="$cand"
            break
        fi
    done
fi
DOWNLOAD_DIR=${DOWNLOAD_DIR:-/sdcard/Download}

MODULE=${MODULE:-$DIR/quest_el1_kexec.ko}
TOOL=${TOOL:-$DIR/quest-el1}
IMAGE=${IMAGE:-$DIR/Image.el1}
INITRD=${INITRD:-$DIR/initramfs.cpio.gz}
DTB=${DTB:-$DIR/runtime.dtb}
REPORT=${REPORT:-$DIR/report.txt}
DEV=${DEV:-/dev/quest_el1}

ALLOW_TEE=${ALLOW_TEE:-1}
REMOTE_PROCS=${REMOTE_PROCS:-pas}
SKIP_REHEARSE=${SKIP_REHEARSE:-0}
SDAM_NODE=${SDAM_NODE:-}
SDAM_DEV=${SDAM_DEV:-}
SDAM_OFFSET=${SDAM_OFFSET:-0x6d}
LOOKUP_ADDR=${LOOKUP_ADDR:-}

AUTO_YES=0
DRY_RUN=0

for arg in "$@"; do
    case "$arg" in
        --yes|-y) AUTO_YES=1 ;;
        --dry-run|--no-exec) DRY_RUN=1 ;;
        --help|-h)
            echo "用法: sh $0 [--yes] [--dry-run]"
            echo "  --yes      跳过倒计时直接热重载跳转"
            echo "  --dry-run  只执行解压、加载、自动探测、装载和 copy 演练，不跳转"
            exit 0
            ;;
        *)
            echo "未知参数: $arg (支持 --yes / --dry-run / --help)" >&2
            exit 2
            ;;
    esac
done

mkdir -p "$DIR" || { echo "无法创建工作目录: $DIR" >&2; exit 1; }
: > "$LOG"

say() {
    printf '%s\n' "$*" | tee -a "$LOG"
}

die() {
    say "FAILED: $*"
    exit 1
}

run() {
    say "+ $*"
    "$@" >>"$LOG" 2>&1 || die "命令执行失败: $*"
}

say "=== Quest EL1 kexec 通用一键脚本 ($(date 2>/dev/null || echo 'no-date')) ==="
say "设备:   $(getprop ro.product.device 2>/dev/null || echo unknown) ($(getprop ro.product.model 2>/dev/null || echo unknown))"
say "固件:   $(getprop ro.build.version.incremental 2>/dev/null || echo unknown)"
say "内核:   $(uname -r)"
say "目录:   Download=$DOWNLOAD_DIR | Work=$DIR"

if [ "$(id -u)" != "0" ]; then
    die "需要 root 权限运行，请先执行 su 再运行本脚本"
fi

# 自动在 Download 中寻找最新匹配的 zip（支持任意版本号/run_id）
find_latest_zip() {
    for pat in "$@"; do
        match=$(ls -t "$DOWNLOAD_DIR"/$pat 2>/dev/null | head -n 1 || true)
        if [ -n "$match" ] && [ -f "$match" ]; then
            printf '%s\n' "$match"
            return 0
        fi
    done
    return 1
}

extract_zip_file() {
    zip_path="$1"; wanted_name="$2"; dest_path="$3"
    tmp_dir="$DIR/.unzip_tmp"
    rm -rf "$tmp_dir"; mkdir -p "$tmp_dir"
    command -v unzip >/dev/null 2>&1 || die "系统缺少 unzip 命令"
    run unzip -q -o "$zip_path" -d "$tmp_dir"
    found=$(find "$tmp_dir" -type f -name "$wanted_name" | head -n 1 || true)
    [ -n "$found" ] && [ -f "$found" ] || die "在 $zip_path 中未找到 $wanted_name"
    cp "$found" "$dest_path" || die "复制 $found 到 $dest_path 失败"
    rm -rf "$tmp_dir"
    say "已从 $(basename "$zip_path") 提取: $dest_path"
}

# 0. 自动解压 ZIP 产物（支持自定义 TARGET_ZIP / LOADER_ZIP / CLI_ZIP）
say "[0/4] 自动检测并解压 ZIP 产物..."
if [ -n "${TARGET_ZIP:-}" ] && [ -f "$TARGET_ZIP" ]; then
    extract_zip_file "$TARGET_ZIP" "Image.el1" "$IMAGE"
elif tz=$(find_latest_zip "*-va48-target-*.zip" "*-target-*.zip"); then
    extract_zip_file "$tz" "Image.el1" "$IMAGE"
fi

if [ -n "${LOADER_ZIP:-}" ] && [ -f "$LOADER_ZIP" ]; then
    extract_zip_file "$LOADER_ZIP" "quest_el1_kexec.ko" "$MODULE"
elif lz=$(find_latest_zip "quest-el1-q3-*.zip" "quest-el1-q3s-*.zip" "quest_el1_kexec*.zip"); then
    extract_zip_file "$lz" "quest_el1_kexec.ko" "$MODULE"
fi

if [ -n "${CLI_ZIP:-}" ] && [ -f "$CLI_ZIP" ]; then
    extract_zip_file "$CLI_ZIP" "quest-el1-aarch64" "$TOOL"
    extract_zip_file "$CLI_ZIP" "handoff-initramfs.cpio.gz" "$INITRD"
elif cz=$(find_latest_zip "quest-el1-aarch64*.zip"); then
    extract_zip_file "$cz" "quest-el1-aarch64" "$TOOL"
    extract_zip_file "$cz" "handoff-initramfs.cpio.gz" "$INITRD"
fi

# 兼容散文件
[ -f "$TOOL" ]   || { [ -f "$DOWNLOAD_DIR/quest-el1" ] && cp "$DOWNLOAD_DIR/quest-el1" "$TOOL"; }
[ -f "$TOOL" ]   || { [ -f "$DOWNLOAD_DIR/quest-el1-aarch64" ] && cp "$DOWNLOAD_DIR/quest-el1-aarch64" "$TOOL"; }
[ -f "$INITRD" ] || { [ -f "$DOWNLOAD_DIR/initramfs.cpio.gz" ] && cp "$DOWNLOAD_DIR/initramfs.cpio.gz" "$INITRD"; }
[ -f "$INITRD" ] || { [ -f "$DOWNLOAD_DIR/handoff-initramfs.cpio.gz" ] && cp "$DOWNLOAD_DIR/handoff-initramfs.cpio.gz" "$INITRD"; }

[ -f "$MODULE" ] || die "缺少内核模块: $MODULE"
[ -f "$IMAGE" ]  || die "缺少目标内核镜像: $IMAGE"
[ -f "$TOOL" ]   || die "缺少用户态工具 quest-el1（请将 quest-el1-aarch64.zip 放入 $DOWNLOAD_DIR）"
[ -f "$INITRD" ] || die "缺少 initramfs.cpio.gz（请将 quest-el1-aarch64.zip 放入 $DOWNLOAD_DIR）"
chmod 0755 "$TOOL" 2>/dev/null || true

# 自动探测 SDAM 面包屑节点（优先 sdam@7100，否则取第一个可读且容量够用的 spmi_sdam*）
auto_detect_sdam() {
    [ -n "$SDAM_NODE" ] && return 0
    cand_7100=""
    cand_first=""
    for d in /sys/bus/nvmem/devices/spmi_sdam*; do
        [ -e "$d/of_node" ] || continue
        [ -e "$d/nvmem" ] || continue
        nv_size=$(wc -c < "$d/nvmem" 2>/dev/null | tr -d ' ' || echo 0)
        # 需要覆盖 sdam_offset (0x6d=109) + 8 字节记录 = 至少 117 字节
        [ "${nv_size:-0}" -ge 117 ] 2>/dev/null || continue
        of_path=$(readlink -f "$d/of_node" 2>/dev/null || true)
        dt_path=$(printf '%s\n' "$of_path" | sed 's|^/sys/firmware/devicetree/base||')
        [ -n "$dt_path" ] || continue
        if printf '%s' "$dt_path" | grep -q 'sdam@7100$'; then
            cand_7100="$dt_path"
            SDAM_DEV="$d/nvmem"
            break
        fi
        if [ -z "$cand_first" ]; then
            cand_first="$dt_path"
            SDAM_DEV="$d/nvmem"
        fi
    done
    SDAM_NODE="${cand_7100:-$cand_first}"
}

auto_detect_sdam
if [ -n "$SDAM_NODE" ]; then
    say "自动探测 SDAM 节点: $SDAM_NODE (offset=$SDAM_OFFSET)"
else
    say "提示: 未探测到可用 SDAM 节点，跳过面包屑记录"
fi

# 1. 加载内核模块并采集实时报告与运行时设备树
say "[1/4] 加载模块并采集运行时报告/设备树..."
if [ -e "$DEV" ]; then
    say "模块已加载 ($DEV 已存在)"
else
    set --
    [ "$ALLOW_TEE" = "1" ] && set -- "$@" "allow_tee=1"
    [ "$REMOTE_PROCS" != "none" ] && set -- "$@" "stop_remoteprocs=$REMOTE_PROCS"
    [ -n "$SDAM_NODE" ] && set -- "$@" "sdam_node=$SDAM_NODE"
    [ -n "$SDAM_NODE" ] && [ -n "$SDAM_OFFSET" ] && set -- "$@" "sdam_offset=$SDAM_OFFSET"
    [ -n "$LOOKUP_ADDR" ] && set -- "$@" "lookup_addr=$LOOKUP_ADDR"
    # shellcheck disable=SC2068
    run insmod "$MODULE" "$@"
fi

cat "$DEV" > "$REPORT" || die "无法读取 $DEV"
[ -s "$REPORT" ] || die "report.txt 为空"
tail -n 1 "$REPORT" | grep -qx 'end' || die "report.txt 被截断（末尾缺少 end 行）"
run "$TOOL" dump-dt "$DTB"
say "报告已生成: $REPORT | 运行时 DTB: $DTB"

# 自动探测需要 --disable 的节点（动态扫描 /proc/device-tree/soc）
DISABLE_ARGS=""
if [ "${DISABLE_AUTO:-1}" = "1" ]; then
    for n in /proc/device-tree/soc/qseecom@* /proc/device-tree/soc/mem_dump; do
        if [ -d "$n" ]; then
            rel=$(printf '%s\n' "$n" | sed 's|^/proc/device-tree||')
            DISABLE_ARGS="$DISABLE_ARGS --disable $rel"
        fi
    done
    [ -n "$DISABLE_ARGS" ] && say "自动探测禁用节点:$DISABLE_ARGS"
fi

# 读取 ARM64 Image 头中的 image_size（offset 16, uint64 LE）
get_image_memsz() {
    img="$1"
    fsize=$(wc -c < "$img" | tr -d ' ')
    hdr_hex=""
    if command -v od >/dev/null 2>&1; then
        hdr_hex=$(od -An -tx1 -j16 -N8 "$img" 2>/dev/null | tr -d ' \n')
    fi
    if [ "${#hdr_hex}" -eq 16 ]; then
        awk -v h="$hdr_hex" -v fs="$fsize" 'BEGIN {
            val = 0; mul = 1
            for (i = 1; i <= 16; i += 2) {
                b = substr(h, i, 2)
                d1 = index("0123456789abcdef", substr(tolower(b), 1, 1)) - 1
                d2 = index("0123456789abcdef", substr(tolower(b), 2, 1)) - 1
                val += (d1 * 16 + d2) * mul
                mul *= 256
            }
            if (val < fs) val = fs
            a = 2097152
            printf "%.0f\n", int((val + a - 1) / a) * a
        }'
    else
        awk -v fs="$fsize" 'BEGIN {
            val = fs + 33554432
            a = 2097152
            printf "%.0f\n", int((val + a - 1) / a) * a
        }'
    fi
}

# 生成 --ram / --reserve / --nomap 参数（含 rmem + secure + reserved），并探测安全 2 MiB 对齐地址
MEM_ARGS_FILE="$DIR/.mem_args"
build_mem_plan() {
    img_memsz="$1"
    initrd_fsize=$(wc -c < "$INITRD" | tr -d ' ')
    dtb_fsize=$(wc -c < "$DTB" | tr -d ' ')

    awk -v img_sz="$img_memsz" -v rd_fs="$initrd_fsize" -v dtb_fs="$dtb_fsize" \
        -v args_out="$MEM_ARGS_FILE" '
    function hex2dec(s,   i, c, v, pos) {
        s = tolower(s); sub(/^0x/, "", s)
        v = 0
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            pos = index("0123456789abcdef", c)
            if (pos == 0) return -1
            v = v * 16 + (pos - 1)
        }
        return v
    }
    function align_up(x, a)   { return int((x + a - 1) / a) * a }
    function align_down(x, a) { return int(x / a) * a }
    function dec2hex(x,   hex, d, out) {
        if (x <= 0) return "0x0"
        hex = "0123456789abcdef"; out = ""
        while (x > 0) {
            d = x - int(x / 16) * 16
            out = substr(hex, d + 1, 1) out
            x = int(x / 16)
        }
        return "0x" out
    }
    function add_avoid(s, e) {
        if (e <= s) return
        na++; as[na] = s; ae[na] = e
    }
    function add_reserve_arg(s, sz,   key) {
        if (s < 0 || sz <= 0) return
        key = dec2hex(s) ":" dec2hex(sz)
        if (!(key in seen_res)) {
            seen_res[key] = 1
            nres++; res_arg[nres] = key
        }
    }
    FILENAME ~ /iomem$/ {
        line = $0
        if (match(line, /^[[:space:]]*[0-9a-fA-F]+-[0-9a-fA-F]+[[:space:]]*:/)) {
            indent = 0
            while (substr(line, indent + 1, 1) == " ") indent++
            split(line, p, ":")
            range = p[1]; label = p[2]
            gsub(/[[:space:]]/, "", range)
            gsub(/^[[:space:]]+/, "", label)
            split(range, r, "-")
            s = hex2dec(r[1]); e = hex2dec(r[2]) + 1
            if (indent == 0 && label == "System RAM" && e > s) {
                nram++; ram_s[nram] = s; ram_e[nram] = e
            } else if (indent > 0 && e > s) {
                add_avoid(s, e)
                if (tolower(label) == "reserved") {
                    add_reserve_arg(s, e - s)
                }
            }
        }
        next
    }
    {
        if ($1 == "rmem" && NF >= 4 && $3 ~ /^0x[0-9a-fA-F]+$/ && $4 ~ /^0x[0-9a-fA-F]+$/) {
            s = hex2dec($3); sz = hex2dec($4)
            if (s >= 0 && sz > 0) {
                add_avoid(s, s + sz)
                add_reserve_arg(s, sz)
                nrmem++
            }
        } else if ($1 == "secure" && NF >= 3 && $2 ~ /^0x[0-9a-fA-F]+$/ && $3 ~ /^0x[0-9a-fA-F]+$/) {
            s = hex2dec($2); sz = hex2dec($3)
            if (s >= 0 && sz > 0) {
                add_avoid(s, s + sz)
                add_reserve_arg(s, sz)
                nsec++
            }
        }
    }
    END {
        if (nram == 0) {
            print "ERROR: no System RAM found in /proc/iomem" > "/dev/stderr"
            exit 1
        }
        close(args_out)
        for (i = 1; i <= nram; i++) {
            printf "--ram %s:%s\n", dec2hex(ram_s[i]), dec2hex(ram_e[i] - ram_s[i]) > args_out
        }
        for (i = 1; i <= nres; i++) {
            printf "--reserve %s\n", res_arg[i] > args_out
            printf "--nomap %s\n", res_arg[i] > args_out
        }
        close(args_out)

        ALIGN = 2097152 # 2 MiB
        rd_sz = align_up(rd_fs + 1048576, ALIGN)
        dtb_sz = align_up(dtb_fs + 1048576, ALIGN)
        if (dtb_sz < ALIGN) dtb_sz = ALIGN
        need = img_sz + rd_sz + dtb_sz + 8 * ALIGN

        for (i = 1; i <= na; i++) {
            for (j = i + 1; j <= na; j++) {
                if (as[j] < as[i]) {
                    t = as[i]; as[i] = as[j]; as[j] = t
                    t = ae[i]; ae[i] = ae[j]; ae[j] = t
                }
            }
        }

        LIMIT = 34359738368 # 32 GiB
        found = 0; best_s = 0; best_e = 0
        for (k = 1; k <= nram; k++) {
            cur = align_up(ram_s[k], ALIGN)
            end = ram_e[k]
            if (end > LIMIT) end = LIMIT
            if (cur >= end) continue

            for (i = 1; i <= na; i++) {
                if (ae[i] <= cur) continue
                if (as[i] >= end) break
                gap_e = align_down(as[i], ALIGN)
                if (gap_e - cur >= need && (gap_e - cur > best_e - best_s)) {
                    best_s = cur; best_e = gap_e; found = 1
                }
                next_cur = align_up(ae[i], ALIGN)
                if (next_cur > cur) cur = next_cur
            }
            if (end - cur >= need) {
                gap_e = align_down(end, ALIGN)
                if (gap_e - cur >= need && (gap_e - cur > best_e - best_s)) {
                    best_s = cur; best_e = gap_e; found = 1
                }
            }
        }

        if (!found) exit 1
        kbase = align_up(best_s + 2 * ALIGN, ALIGN)
        if (kbase + img_sz + rd_sz + dtb_sz > best_e) kbase = best_s
        rd_addr = kbase + img_sz
        dtb_addr = rd_addr + rd_sz
        printf "%s %s %s %d %d %d %d\n", dec2hex(kbase), dec2hex(rd_addr), dec2hex(dtb_addr), nram, nres, nrmem, nsec
    }' /proc/iomem "$REPORT"
}

# 2. 自动生成参数并规划、装载
say "[2/4] 规划内存布局并装载 Image.el1..."
img_memsz=$(get_image_memsz "$IMAGE")
probed=$(build_mem_plan "$img_memsz") || die "自动探测连续空闲物理内存失败，请检查 $REPORT 和 /proc/iomem"
# shellcheck disable=SC2086
set -- $probed
AUTO_KB="$1"; AUTO_RD="$2"; AUTO_DTB="$3"
NRAM="$4"; NRES="$5"; NRMEM="$6"; NSEC="$7"

KERNEL_BASE=${KERNEL_BASE:-$AUTO_KB}
INITRD_ADDR=${INITRD_ADDR:-$AUTO_RD}
DTB_ADDR=${DTB_ADDR:-$AUTO_DTB}

say "内存统计: --ram x${NRAM}, --reserve/--nomap x${NRES} (rmem=${NRMEM}, secure=${NSEC})"
say "选用地址: KERNEL_BASE=$KERNEL_BASE  INITRD_ADDR=$INITRD_ADDR  DTB_ADDR=$DTB_ADDR"

# shellcheck disable=SC2046
MEM_ARGS=$(cat "$MEM_ARGS_FILE")

plan_and_load() {
    set -- \
        --image "$IMAGE" \
        --dtb "$DTB" \
        --initrd "$INITRD" \
        --report "$REPORT" \
        --iomem /proc/iomem \
        --kernel-base "$KERNEL_BASE" \
        --initrd-addr "$INITRD_ADDR" \
        --dtb-addr "$DTB_ADDR"
    # shellcheck disable=SC2086
    set -- "$@" $DISABLE_ARGS $MEM_ARGS
    run "$TOOL" plan "$@"
    run "$TOOL" load "$@"
    run "$TOOL" status
}
plan_and_load

# 3. 可逆重定位复制演练
if [ "$SKIP_REHEARSE" = "1" ]; then
    say "[3/4] 已跳过 copy 演练 (SKIP_REHEARSE=1)"
else
    say "[3/4] 执行可逆 copy 重定位演练..."
    run "$TOOL" rehearse --steps copy
    say "copy 演练通过（当前原厂系统未受影响）"
fi

# 4. 触发热重载跳转
if [ "$DRY_RUN" = "1" ]; then
    say "[4/4] --dry-run 模式：已完成解压、加载、自动探测、装载与演练，不执行跳转。"
    exit 0
fi

if [ -n "$SDAM_DEV" ]; then
    dec_off=$(awk -v h="$SDAM_OFFSET" 'BEGIN { s=tolower(h); sub(/^0x/,"",s); v=0; for(i=1;i<=length(s);i++) v=v*16+index("0123456789abcdef",substr(s,i,1))-1; print v }')
    say "重启后可用此命令查看 SDAM 面包屑 (第5字节 21=已跳出原厂, 10=卡在收尾):"
    say "  od -An -tx1 -j${dec_off} -N8 $SDAM_DEV"
fi

if [ "$AUTO_YES" != "1" ]; then
    say "[4/4] 即将热重载到新内核: $IMAGE"
    say "      5 秒后执行跳转，按 Ctrl+C 可取消（长按电源键重启回原厂系统）..."
    i=5
    while [ "$i" -gt 0 ]; do
        say "      $i..."
        sleep 1
        i=$((i - 1))
    done
fi

say "[4/4] 正在触发热重载: $TOOL exec --yes"
run "$TOOL" exec --yes
die "exec 已返回，未成功跳转到新内核（请查看 $LOG）"