# WCNMSSB Quest 3 — R73 warm-kexec handoff port

This is the full H2Omeow **R73 handoff** work rebased onto the **WCNMSSB
Quest 3 kernel** (`WCNMSSB/oculus-linux-kernel`, branch `WCNMSSBKernel-Quest3`,
Linux 5.10.252). It replaces the earlier "copy `quest_handoff.c` only" port.

Applied by `.github/workflows/port-handoff-to-wcnmssb.yml` with `git am --3way`
on top of a pinned WCNMSSB commit, then built with
`device/q3-52433670017700520/handoff-target.fragment`.

## Validated bases

The series was generated from `6252af3` ("…5314533.3710.520", SUBLEVEL 252) and
`git am --3way` applies cleanly, with **zero conflicts**, on both:

- `bcbad93099abe941ec56a53d2bd6e1a66e951981` — "…5243367.4880.520", SUBLEVEL 246, the build the device actually runs (**workflow default**).
- `6252af3fa99bb3f7f2a73aaf96a68b0c4e2f0f1c` — tip, SUBLEVEL 252.

## Series (11 commits)

| # | Commit | What |
|---|--------|------|
| 0001 | arm64 VA48/VA39 hybrid | user VA48, but all kernel mappings pinned at VA39 via `#define KERNEL_VA_BITS 39` (PAGE_OFFSET / _PAGE_END / VMEMMAP / KASAN / modules / mmap base / kaslr). There is **no** `CONFIG_ARM64_KERNEL_VA_BITS` symbol — it is hardcoded. |
| 0002 | diagnostic SDAM checkpoints + module loader bypass | r71/r73 checkpoint writers to the PMIC SDAM, `finit_module` checkpoint plumbing, and `check_version`/`same_magic` forced to accept stock vendor modules built against a different build (CRC + vermagic bypass). |
| 0003 | quest_handoff deadman/banner driver | `early_initcall` banner (EL/sctlr/tcr T0SZ/T1SZ/VA_BITS) + `deadman=<s>` param → `emergency_restart()`. |
| 0004 | rpmh warm-handoff | bounded polling, stale-TCS cleanup, skip re-votes after a warm kexec (`rpmh-rsc.c` / `rpmh.c` / `rpmh-internal.h`). |
| 0005 | adopt live providers | clocks / regulators / interconnect / SMMU / UFS / USB-dwc3 / QMP / reboot-reason — take over hardware already left running by the previous kernel instead of re-initialising it. |
| 0006 | secure-world handoff | shmbridge / qcom_scm / smcinvoke / tmecom / hwkm / ICE crypto. |
| 0007 | display / GPU / EVA / video / Wi-Fi | KGSL IOMMU VA48, gen7 GMU/hwsched, SDE/DSI RSC, EVA, vidc, cnss2. |
| 0008 | clang build fixes | warnings as carried by R73, qcacld in-tree Kbuild path, trace-hook headers, misc drivers. |
| 0009 | KernelSU (BakaSU) | vendored `drivers/kernelsu/` in-kernel root, wired via `drivers/{Kconfig,Makefile}`; SELinux observer rules in `security/selinux/ss/services.c`; tracepoint syscall-redirect hook (GKI2/5.10+). |
| 0010 | NTSync | `drivers/misc/ntsync.c` + `include/uapi/linux/ntsync.h` NT synchronization primitive emulation, wired into `drivers/misc/{Kconfig,Makefile}`. Built-in (`=y`). |
| 0011 | KernelSU `preinit/blob.S` | force-adds the one KSU asm file that the Windows checkout's `.gitignore *.s` rule case-matched and dropped (`blob.S` embeds the preinit runner via `.incbin`). Without it `drivers/kernelsu/built-in.a` fails with `llvm-ar: preinit/blob.o: No such file`. Pure new-file add. |

## Not carried

Only the R73 tree's non-kernel files are left out: `tools/`, `.github/`, and
`CONTRIBUTORS.md`. All kernel features are now ported, including KernelSU,
NTSync, and the Droidspaces container config (the latter lives in the fragment,
not in a patch).

Notes:
- **KSU vs singularity**: singularity provides the runtime EL1 root used to
  kexec; KernelSU provides persistent manager-driven root inside the booted
  target kernel. They are independent.
- **NTSync** is built **built-in** (`CONFIG_NTSYNC=y`), as R73 does; the earlier
  modpost failure only occurred when building it as a loadable module.
- The **Droidspaces** block in the fragment is kernel prerequisites only and can
  be removed wholesale if it interferes with first-boot bring-up.

## Config notes

`handoff-target.fragment` mirrors R73's proven `tools/quest3s/r73-local.config`:
VA48, thin LTO, `CFI_PERMISSIVE`, `MODULE_FORCE_LOAD`, `DEVTMPFS=y`
(MOUNT off), DEBUG_INFO off, pstore builtin, `QUEST_HANDOFF=y`,
`QCOM_RPMH=y`, `QCOM_COMMAND_DB=y`, plus `CONFIG_KSU=y` (+ sub-options),
`CONFIG_NTSYNC=y`, and the Droidspaces namespace/netfilter/ipset set.

It keeps `SPMI_MSM_PMIC_ARB=m` and `NVMEM_SPMI_SDAM=m` (stock). **Do not** force
those builtin: building the clock/regulator/interconnect providers in breaks the
vmlinux link against vendor helper symbols — R73 keeps them modular.
