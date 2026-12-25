#!/usr/bin/env bash
# 在 runner host 上执行（不在容器内）：把 CI 已下载/解压的源码树里的关键【文本】
# 抽成快照，落到仓库 snapshot/，供 contents API 直接阅读。
# 不存二进制、不存 1.9G 整树；整树与产物仍在 Artifact / 华为下载中心。
set -uo pipefail
WS=${1:?workspace path}
ROOT=${2:?repo root}
DST="$ROOT/snapshot"
mkdir -p "$DST/kernel" "$DST/configs" "$DST/logs"

TREE=$(find "$WS/src" -maxdepth 8 -type d -name 'Code_Opensource' -print -quit 2>/dev/null || true)
K="$TREE/kernel"

pick() { [ -f "$1" ] && cp -f "$1" "$2"; return 0; }

for f in README_Kernel.txt README_Version.txt README_MODULE.txt; do
  pick "$TREE/$f" "$DST/$f"
done
pick "$K/Makefile" "$DST/kernel/Makefile"
pick "$K/include/linux/compiler-clang.h" "$DST/kernel/compiler-clang.h"
pick "$K/scripts/setlocalversion" "$DST/kernel/setlocalversion"

# defconfig 都是小文本文件，全量铺平
if [ -d "$K/arch/arm64/configs" ]; then
  for f in "$K"/arch/arm64/configs/*; do
    [ -f "$f" ] && cp -f "$f" "$DST/configs/$(basename "$f")"
  done
fi

pick "$WS/out/artifacts/stock/final.config" "$DST/final.config"

# 符号表只留头部 + 统计，避免把几 MB 的文本塞进仓库
SYM=""
for c in "$WS/out/artifacts/stock/Module.symvers" \
         "$WS/out/artifacts/stock/vmlinux.symvers" \
         "$WS/out-stock/Module.symvers" \
         "$WS/out-stock/vmlinux.symvers"; do
  [ -f "$c" ] && SYM="$c" && break
done
if [ -n "$SYM" ]; then
  {
    echo "# source: $SYM"
    echo "# lines: $(wc -l < "$SYM")"
    echo "# sha256: $(sha256sum "$SYM" | cut -d' ' -f1)"
    echo "# ---- head 400 ----"
    head -400 "$SYM"
  } > "$DST/symvers.head"
fi

for f in makefile_toolchain_probe.txt kernel_version.txt clang_version.txt download_headers.txt \
         config_diff.txt ikconfig.err; do
  pick "$WS/out/logs/$f" "$DST/logs/$f"
done
if [ -f "$WS/out/logs/tree_listing.txt" ]; then
  head -400 "$WS/out/logs/tree_listing.txt" > "$DST/logs/tree_listing.head"
fi

pick "$WS/out/artifacts/tas.config.ik" "$DST/tas.config.ik"
pick "$WS/out/artifacts/config_diff.txt" "$DST/config_diff.txt"
pick "$WS/out/steps.tsv" "$DST/steps.tsv"
pick "$WS/out/summary.md" "$DST/summary.md"

{
  echo "# 源码快照"
  echo
  echo "- run: \`${GITHUB_RUN_ID:-local}\`"
  echo "- 时间: $(date -u '+%Y-%m-%d %H:%M UTC')"
  echo "- 来源: 华为下载中心 \`AN00_HarmonyOS3_0_0_opensource_tar.gz\`（CI 自行下载解压）"
  echo "- 内核根: \`$K\`"
  echo
  echo "> 只放文本与配置；1.9G 整树、Image.gz、dfroot.ko 仍在 Artifact。"
  echo
  echo "| 文件 | 字节 | sha256 |"
  echo "|---|---|---|"
  find "$DST" -type f ! -name MANIFEST.md | sort | while read -r f; do
    printf '| `%s` | %s | `%s` |\n' "${f#$DST/}" \
      "$(stat -c %s "$f")" "$(sha256sum "$f" | cut -d' ' -f1)"
  done
} > "$DST/MANIFEST.md"

echo "snapshot: $(find "$DST" -type f | wc -l) files, $(du -sh "$DST" | cut -f1)"
