# 用 GitHub Actions 编译 TAS-AN00 / Kirin 990 5G 内核

骨架来自 [YOUXUEPAI_U60_Kernel_Action_Builder](https://github.com/mmbsmm-git/YOUXUEPAI_U60_Kernel_Action_Builder)，按华为开源包改成 **CI 自行下载 → 多层解压 → 改树 → 编译**，仓库里不存 1.9G 源码。

## 源码

```
https://download-c1.huawei.com/download/downloadCenter?downloadId=87005650A285AB8FB8D8DB066851A61A&version=D3F4567EAEF20E1233EA9E4645706426&siteCode=worldwide
```

- 下载产物：`AN00_HarmonyOS3_0_0_opensource_tar.gz`
- 一层：`TAS-AN00_HarmonyOS3_0_0_opensource_tar`
- 二层：`Code_Opensource/` → `{external, kernel, vendor, README_*.txt}`
- 内核：`Linux 5.10.43`，`CFG_PLATFORM := kirin990`，`kirin990_cs2`

## 工具链（按 `README_Kernel.txt`）

| 项 | 值 |
|---|---|
| Clang | `clang-r353983c` |
| GCC / binutils | `aarch64-linux-android-4.9` |
| 配置目标 | `make ARCH=arm64 O=../out merge_kirin990_defconfig` |
| 编译 | `make ARCH=arm64 O=../out -j8` |
| 输出 | `out/arch/arm64/boot/Image.gz`、`out/drivers/*/*.ko` |

脚本不改 `Makefile`：`CROSS_COMPILE` / `REAL_CC` 等用命令行变量覆盖，clang 用软链摆到 README 要求的 `$(kernel)/../../prebuilts/clang/host/linux-x86/clang-r353983c`。

## 两个独立 out

```
out-stock/  原样华为树 → Module.symvers + Image.gz（给 dfroot.ko 对 MODVERSIONS CRC）
out-ksu/    打补丁树   → Image.gz（内置 KSU）
```

`dfroot.ko` 加载进的是**当前运行的原厂内核**，必须用 stock 的符号表；KSU 补丁会改导出符号 CRC，用错就 `-ENOEXEC`。

## 用法

Actions → **TAS-AN00 5.10.43 内核编译** → Run workflow：

- `PATCH_SET=none`：只编原样树，先验证工具链和 defconfig
- `PATCH_SET=ksu`：应用 `patches/0[1-4]-*.diff`，编补丁树
- `DFROOT_REPO`：填 DFRoot 仓库 URL 即启用 `dfroot.ko` 编译（用 stock 的 Module.symvers）
- `PUBLISH_RELEASE`：默认 `false`，只留 30 天 Artifact；要公开分发再开

## 放进 `baseline/` 的可选数据

找到以后丢进来，重跑即可，缺失不阻塞：

```
baseline/tas.config        <- zcat /proc/config.gz（存在则用它 olddefconfig，
                              否则走 merge_kirin990_defconfig）
```

同理 `baseline/ko_versions.tsv` 之类可作为以后 CRC 对账表，当前脚本不读。

## 放进 `patches/` 的补丁

`patch -p1 --forward -d <kernel root>` 兼容的 diff，
`git diff --no-index -- orig/... new/...` 出来的就是这种格式。
先把离线做好的补丁放进去，CI 会先 `--dry-run` 全部通过再统一 apply，避免半吊子树。

## 已知注意点

- 公共 runner 4 vCPU / 16GB / **14GB SSD**，所以保留 slimhub 清理 + 12GB swap；`external/`（600M）解压后直接删
- 下载 URL 含 `&`，脚本里整体加引号；下载后做 `gzip -t` + 最小体积校验，防 HTML 错误页
- 空 `.scmversion` 防止 `LOCALVERSION` 自动追加 `+`
- `CONFIG_SECTION_MISMATCH_WARN_ONLY=y` 把 modpost 的 section mismatch 降级为警告
- `hook_checklist.txt` 列出 ReSukiSU 手动 hook 的 8 个落点；`PATCH_SET=none` 时全 MISSING 属预期
