# Quest 3：52433670017700520

适配输入是工作目录中的 `q3_52433670017700520.zip`，不是最新固件。

| 项目 | 固件中提取的值 |
| --- | --- |
| 产品 | `oculus/eureka/eureka`（Quest 3） |
| incremental | `52433670017700520` |
| 安全补丁 | `2026-06-01` |
| 内核 | `5.10.246-g6a992f155fc1` |
| clang | Android `r450784e` / 14.0.7 |
| DTS 目录 | `eureka` |
| 地址空间 | VA39、4 KiB 页、三级页表 |

## 提取

```sh
python scripts/extract-stock-ota.py ../q3_52433670017700520.zip \
    --out ../q3-adaptation-work/firmware --partitions boot vendor_boot dtbo
```

脚本校验每个操作的数据 SHA-256 和最终分区 SHA-256；不支持增量 OTA，
不刷写分区。原始分区、恢复的 kallsyms、下载工具和缓存统一放在项目外的
`../q3-adaptation-work/`；项目内仅保留源码和必要的设备 ABI 资料。
`device/q3-52433670017700520/stock.config` 来自 boot 内核内嵌 IKCONFIG。
`stock.symvers` 从该 Image 的 kallsyms 和导出表恢复，包含 14,059 个导出；
通过 `linux_banner - _text` 定位核对了符号地址。与原 3S 表共有的 14,049 个导出
CRC 均相同，但这不等于整个内核结构布局和设备驱动兼容。
启动、冻结进程和阻断 probe 所需的内核辅助函数均在该 Image 的 kallsyms 中。
`abi.json` 记录启动镜像、Image、配置和符号表的 SHA-256，可复核输入来源。
vendor_boot 中的 DTB 根节点为 `Eureka`，兼容串为 `qcom,anorak` / `oculus,eureka`，
并确认存在默认禁用参数所用的 `/soc/qseecom@c1700000`。静态 DTB 不替代运行时 DTB。

从已有 `boot.img` 和离线恢复或真机采集的 kallsyms 重现 ABI 资料：

```sh
python -B scripts/prepare-stock-profile.py \
    --boot ../q3-adaptation-work/firmware/boot.img \
    --kallsyms ../q3-adaptation-work/firmware/kernel.kallsyms \
    --out ../q3-adaptation-work/profile-check
```

输出目录不能已有同名 ABI 文件。脚本用 `linux_banner` 的实际内容核对地址基准，
避免把离线解码器错误推断的地址用于提取 CRC。

有准确的原厂内核准备输出树后，在 Linux 中运行：

```sh
bash scripts/build-q3-module.sh /path/to/q3-stock-output \
    ../q3-adaptation-work/module-build
```

此入口检查 release 和配置、安装本固件符号表，再编译并校验模块 ABI。
模块源码会复制到指定的全新外部目录，所有 `.o`、`.ko` 和链接中间文件都在那里生成。
用户态交叉编译也可以指定外部输出：

```sh
QUEST_EL1_OUTPUT=../q3-adaptation-work/bin/quest-el1-aarch64 \
    bash scripts/build-user-arm64.sh /path/to/dtc-1.7.2
```

本机没有可用的 Linux 构建环境，因此尚未生成 `.ko`。

公开 Quest 3 源码分支目前没有标为 `5243367.1770.520` 的快照。
`5243367.3220.520` 等同系列快照也不能直接视为本版本对应源码。
构建必须校验源码配置差异、所有导入 CRC 和完整 vermagic；只改 release 字符串不能证明结构布局兼容。

## 固件识别（Q3 / Q3S）

`inspect-firmware.py` 接受 HTTPS OTA 链接或本地 full OTA，显式选择 `q3` / `q3s`，
校验 OTA、读取设备代号和内核 release，并比对仓库已有配置与 ABI 文件。所有下载、解包和
JSON 报告写到项目外的**新目录**；可选 `--sha256` 固定下载内容：

```sh
python -B scripts/inspect-firmware.py --device q3 \
    --firmware "https://example.invalid/full-ota.zip" \
    --sha256 <64位SHA256> --workdir ../q3-adaptation-work/inspect-run
```

把 `q3` 换为 `q3s` 可检查 Quest 3S。也可以在 GitHub Actions 页面手动运行
**Inspect Quest firmware ABI**，选择机型并填写 OTA URL；Action 会自动计算并显示固件 SHA-256，
只上传识别报告和 OTA 元数据，不上传固件本体。脚本只报告是否匹配已知 ABI 档案，
**不构建或打包 `.ko`**；未知固件版本会 fail closed。支持 Android full OTA，不支持增量 OTA。

## GitHub Actions 构建

`.github/workflows/q3-52433670017700520.yml` 是手动触发的实验构建：
在 GitHub Actions 页面选择 **Quest 3 stock-ABI module build**，默认源码提交
`e4fa3d36...` 来自公开 Quest 3 5.10.246 分支。这个提交已确认内核大版本，但不宣称它就是 Meta 私有固件的精确源码。构建输出放在 runner 临时目录，并显式传 `LOCALVERSION=`，避免未打 tag 的源码提交给 release 自动加 `+`。

工作流只有在 `olddefconfig` 后的设备配置差异符合白名单、生成 release 精确等于
`5.10.246-g6a992f155fc1` 后才构建。随后在项目外复制模块源码，按 Q3 符号表构建，
核对每个导入 CRC / vermagic 并上传 `.ko`、构建日志、配置差异和源码提交记录。
即使构建失败，也会上传已有诊断材料。可在运行时把 `stock_sha` 输入改为另一个
**明确对应 5.10.246 的公开提交**；不符合检查会失败关闭，不会靠改版本字符串硬凑。
CI 成功仅表示源码配置和模块 ABI 检查通过，第一次在 Quest 3 上加载仍需从只读报告开始，
热切换仍未验证。

## 设备包

打包时给原命令增加：

```sh
--profile device/q3-52433670017700520
```

`--out` 使用 `../q3-adaptation-work/device`。带 profile 打包会先校验设备 ABI 文件
的 SHA-256，再核对加载器模块的每个导入 CRC 和 vermagic；失败不生成设备包。

`bringup.sh` 默认使用自身所在目录，可推到 `/data/local/tmp/q3/`；
`QUEST_DIR` 可以覆盖路径，旧的 `Q3S_DIR` 仍兼容。附带 profile 时，
执行各级前均核对产品、固件 incremental 和原厂内核 release。
stage1 每次重新采集报告，报告截断会终止。

目标设备树仍须来自这台 Q3 的运行时设备树。内存地址须按实时报告重新规划；
原 README 的地址和 SDAM 偏移只是 Quest 3S 实测值。
`lab/r73` 的 `fstab.panther`、模块列表和 Android 启动配方尚未移植到 eureka，不能直接用于 Q3。

当前完成固件提取和 ABI 资料准备，尚未完成 Q3 模块编译、设备加载和热切换验证。
原仓库 Quest 3S 的成功记录不代表该固件已通过。

主机验证已通过：OTA 多种压缩操作与非顺序区间重建、操作及分区哈希失败拒绝、
增量包拒绝、设备包 CRC/vermagic 校验、脚本的机型/内核/固件号检查和语法检查。
这些检查不验证 ARM64 指令执行和硬件交接。
