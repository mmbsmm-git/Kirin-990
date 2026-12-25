# TAS-AN00 / Kirin 990 5G · 5.10.43 内核编译

| 项 | 结果 |
|---|---|
| 阶段 A 原样树 | **OK** |
| 阶段 B 补丁树 | **SKIP** |
| 补丁集 | `none` |
| 配置 | merge_kirin990_defconfig（内置） |
| 工具链 | clang-cand-2（12.0.7）+ aarch64-linux-android-4.9 |

产物：`stock/Module.symvers`（dfroot.ko 对 CRC）、`stock/Image.gz`、`ksu/Image.gz`、`logs/`

> `dfroot.ko` 必须用 **stock** 的 Module.symvers：它加载进当前运行的原厂内核，
> KSU 补丁会改导出符号 CRC，用错就是 `-ENOEXEC`。

### steps.tsv
```
toolchain_clang	WARN	候选 1 为 clang 9，低于 10，跳过
toolchain_clang	OK	候选 2 命中 clang 12（426M）：https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-12.0.0_r1/clang-r416183b1.tar.gz
toolchain_aarch64-linux-android-4.9	OK	clone 完成
toolchain_verify	OK	Android (7485623, based on r416183b1) clang version 12.0.7 (https://android.googlesource.com/toolchain/llvm-project c935d99d7cf2016289302412d708641d52d2f7ee)
toolchain_binutils_src	WARN	AOSP gcc 目录里没找到 as，改用 apt 兜底
toolchain_apt_binutils	OK	apt 安装 binutils-aarch64-linux-gnu 兜底成功
toolchain_gnu_as	OK	GNU assembler (GNU Binutils for Ubuntu) 2.34
download	OK	574M
archive_check	OK	gzip 完整性通过，601707490 字节
unpack	OK	/workspace/src/AN00_HarmonyOS3_0_0_opensource_tar.gz.unpack/Code_Opensource
drop_external	OK	删除 external/（600M，不参与内核构建）
kernel_root	OK	/workspace/src/AN00_HarmonyOS3_0_0_opensource_tar.gz.unpack/Code_Opensource/kernel
scmversion	OK	写入空 .scmversion
clang_rpath	OK	/workspace/src/AN00_HarmonyOS3_0_0_opensource_tar.gz.unpack/prebuilts/clang/host/linux-x86/clang-r353983c + clang-r416183b1 -> /workspace/toolchain/clang-cand-2
makefile_probe	OK	见 makefile_toolchain_probe.txt（不改 Makefile）
stock_config	OK	merge_kirin990_defconfig（无 baseline/tas.config，走内置 defconfig）
build_stock	OK	Image.gz 编译完成
symvers_alias	OK	vmlinux.symvers → Module.symvers（12344 行符号）
patch	OK	保持原样树（dfroot.ko 的符号 CRC 需要它）
hook_checklist	OK	见 hook_checklist.txt（PATCH_SET=none 时全 MISSING 属预期）
build_ksu	SKIP	PATCH_SET=none，无补丁树可编
dfroot_prepare	OK	scripts/module.lds 已生成
dfroot_ko	OK	244K，见 dfroot_modinfo.txt
```
