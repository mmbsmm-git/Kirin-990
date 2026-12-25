#!/usr/bin/env bash
# TAS-AN00 / HarmonyOS 3.0 开源内核（Linux 5.10.43, kirin990_cs2）CI 编译
# 在 ubuntu:20.04 容器内执行；骨架参考 YOUXUEPAI_U60_Kernel_Action_Builder
#
# 路径约定（由 workflow 的 docker run 挂载）：
#   /repo           只读：本仓库（baseline/、patches/、scripts/）
#   /workspace      可写：源码树、工具链、两个 out、日志、产物
#
# 环境变量（由 workflow -e 传入）：
#   DOWNLOAD_URL      华为开源包地址（含 &，脚本内已加引号）
#   CLANG_URL         clang-r353983c 包地址（googlesource 不通时换镜像）
#   BUILD_KERNEL      true / false
#   PATCH_SET         none | ksu | all（none = 只编原样树）
#   DFROOT_REPO      可选，DFRoot 源码仓库；空 = 跳过 dfroot.ko
#   MAKE_JOBS         并行度（公共 runner 4 vCPU，默认 4）
#
# 设计原则：任何一步失败只记 steps.tsv，不中断，最后一定产出报告。
# 两个阶段共用一份源码树，但用两个独立 O= 目录：
#   out-stock  原样华为树 → Module.symvers（给 dfroot.ko 对 MODVERSIONS CRC）
#   out-ksu    打补丁树   → Image.gz（KSU 内置内核）
# dfroot.ko 加载进的是【当前运行的原厂内核】，绝不能用打过 KSU 补丁的
# 符号表，否则导出符号 CRC 一变就 -ENOEXEC。
set -uo pipefail

WS=/workspace
REPO=/repo
BASE=$REPO/baseline
PDIR=$REPO/patches
OUT=$WS/out
LOGS=$OUT/logs
ART=$OUT/artifacts
SRC=$WS/src
TC=$WS/toolchain
OUT_STOCK=$WS/out-stock
OUT_KSU=$WS/out-ksu

ARCHIVE_NAME=AN00_HarmonyOS3_0_0_opensource_tar.gz
DOWNLOAD_URL=${DOWNLOAD_URL:-"https://download-c1.huawei.com/download/downloadCenter?downloadId=87005650A285AB8FB8D8DB066851A61A&version=D3F4567EAEF20E1233EA9E4645706426&siteCode=worldwide"}
# 与 U60 仓库已验证的 +archive/<tag>/<dir>.tar.gz 形式一致；
# runner 上若 googlesource 不通，把整包传到自己的 GitHub Release 再换 CLANG_URL。
CLANG_URL=${CLANG_URL:-"https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-10.0.0_r1/clang-r353983c.tar.gz"}
AARCH64_GCC_URL=${AARCH64_GCC_URL:-"https://android.googlesource.com/platform/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9"}
BUILD_KERNEL=${BUILD_KERNEL:-"true"}
PATCH_SET=${PATCH_SET:-"none"}
DFROOT_REPO=${DFROOT_REPO:-""}
MAKE_JOBS=${MAKE_JOBS:-"4"}

mkdir -p "$OUT" "$LOGS" "$ART" "$SRC" "$TC" "$OUT_STOCK" "$OUT_KSU"

STATUS=$OUT/steps.tsv
: > "$STATUS"
step() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$STATUS"; echo "[$2] $1: $3"; }
log()  { echo "----- $* -----"; }

echo "=========================================================="
echo " TAS-AN00 5.10.43 内核 | 容器 $(grep -E '^VERSION_ID' /etc/os-release)"
echo " clang  : $(basename "$(dirname "$CLANG_URL")")/$(basename "$CLANG_URL")"
echo " patch  : $PATCH_SET   build: $BUILD_KERNEL   jobs: $MAKE_JOBS"
echo "=========================================================="
log "0. 磁盘基线"
df -h "$WS" | tee "$LOGS/disk_start.txt"

###############################################################################
# 1. 工具链：clang-r353983c + aarch64-linux-android-4.9 + 双 triple binutils
###############################################################################
log "1/6 下载 AOSP 工具链（对齐 README_Kernel.txt：clang-r353983c / gcc 4.9）"

# 本树 include/linux/compiler-clang.h 要求 Clang >= 10.0.1，
# README 写的 r353983c 是 clang 9.0.3，必定在 scripts/mod 阶段 #error。
# Makefile 里的 CLANG_PREBUILTS_PATH 指向 clang-r416183b1，那才是配套工具链。
# 不同 AOSP tag 里目录名不一，这里按候选依次试，用 clang --version 主版本判定。
CLANG_MIN_MAJOR=10
CLANG_CANDIDATES=(
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-12.0.0_r1/clang-r416183b1.tar.gz"
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-12.0.0_r1/clang-r416183b.tar.gz"
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-11.0.0_r1/clang-r383902b.tar.gz"
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-11.0.0_r1/clang-r399163b.tar.gz"
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/master/clang-r416183b1.tar.gz"
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/android-10.0.0_r1/clang-r353983c.tar.gz"
)
[ -n "${CLANG_URL:-}" ] && CLANG_CANDIDATES=("$CLANG_URL" "${CLANG_CANDIDATES[@]}")

clang_major() { "$1/bin/clang" --version 2>/dev/null | sed -n 's/.*clang version \([0-9][0-9]*\)\..*/\1/p' | head -1; }

CLANG_DIR=""
idx=0
for u in "${CLANG_CANDIDATES[@]}"; do
  idx=$((idx+1))
  tgz="$TC/clang-cand-$idx.tar.gz"
  dir="$TC/clang-cand-$idx"
  # 容器是 ubuntu:20.04 (curl 7.68.0)，不能用 7.71.0 才有的 --retry-all-errors
  if curl -fL --retry 2 --retry-delay 5 \
       --connect-timeout 30 --max-time 1800 \
       -D "$LOGS/clang_${idx}_headers.txt" \
       "$u" -o "$tgz" 2>"$LOGS/clang_${idx}_download.err" \
       && [ -s "$tgz" ] \
       && mkdir -p "$dir" \
       && tar -xf "$tgz" -C "$dir" 2>"$LOGS/clang_${idx}_unpack.err" \
       && [ -x "$dir/bin/clang" ]; then
    v=$(clang_major "$dir")
    if [ -n "$v" ] && [ "$v" -ge "$CLANG_MIN_MAJOR" ]; then
      CLANG_DIR="$dir"
      step toolchain_clang OK "候选 $idx 命中 clang $v（$(du -h "$tgz" | cut -f1)）：$u"
      break
    fi
    step toolchain_clang WARN "候选 $idx 为 clang ${v:-?}，低于 $CLANG_MIN_MAJOR，跳过"
  else
    step toolchain_clang WARN "候选 $idx 下载/解包失败，见 clang_${idx}_*.err：$u"
  fi
done
if [ -z "$CLANG_DIR" ]; then
  step toolchain_clang FAIL "所有候选都不可用；用 CLANG_URL 指定 clang>=10.0.1 的 tar.gz"
  CLANG_DIR="$TC/clang-cand-1"   # 让后续步骤给出明确失败而不是 undefined
fi

clone_gcc() {
  local name="$1" url="$2" dir="$TC/$1"
  if compgen -G "$dir/bin/*-gcc" >/dev/null 2>&1; then step "toolchain_$name" OK "已存在"; return; fi
  if git clone --depth=1 "$url" "$dir" >"$LOGS/${name}_clone.log" 2>&1; then
    step "toolchain_$name" OK "clone 完成"
  else
    step "toolchain_$name" FAIL "clone 失败，见 ${name}_clone.log；可换 GitHub 镜像"
  fi
}
clone_gcc aarch64-linux-android-4.9 "$AARCH64_GCC_URL"

export PATH="$CLANG_DIR/bin:$TC/aarch64-linux-android-4.9/bin:$PATH"
if "$CLANG_DIR/bin/clang" -v >"$LOGS/clang_version.txt" 2>&1; then
  step toolchain_verify OK "$(grep -m1 'clang version' "$LOGS/clang_version.txt")"
else
  step toolchain_verify FAIL "clang 不可执行，编译步骤大概率失败"
fi

# 双 triple binutils（照抄 U60 排错结论）：
# AOSP prebuilts/gcc 仓库的 binutils 不在 $TC/.../bin/ 下（那里只有 gcc/g++ driver），
# 而在 <triple>/bin/ 之类子目录；不软链的话 VDSO 会回退到 x86 as，满屏 no such instruction。
GCC_DIR="$TC/aarch64-linux-android-4.9"
GNU_BIN="$TC/gnu-triple-bin"
mkdir -p "$GNU_BIN"

AS_BIN=""
for pat in 'aarch64-linux-android-as' 'as'; do
  AS_BIN=$(find "$GCC_DIR" -type f -name "$pat" -perm -u+x 2>/dev/null | head -1)
  [ -n "$AS_BIN" ] && break
done
BINUTILS_DIR=""
[ -n "$AS_BIN" ] && BINUTILS_DIR=$(dirname "$AS_BIN")

# elfedit 必须有：Makefile 用 $(shell which $(CROSS_COMPILE)elfedit) 推 GCC_TOOLCHAIN_DIR，
# 找不到会让 --prefix= 变成空路径，clang 随后报 invalid argument。
TOOLS="as ld ld.bfd ar nm objcopy objdump ranlib readelf strip size strings addr2line elfedit"
N_LINK=0
if [ -n "$BINUTILS_DIR" ]; then
  for t in $TOOLS; do
    src=""
    for cand in "$BINUTILS_DIR/aarch64-linux-android-$t" "$BINUTILS_DIR/$t"; do
      if [ -x "$cand" ]; then src="$cand"; break; fi
    done
    [ -z "$src" ] && continue
    ln -sf "$src" "$GNU_BIN/aarch64-linux-gnu-$t"
    ln -sf "$src" "$GNU_BIN/aarch64-linux-android-$t"
    N_LINK=$((N_LINK+1))
  done
  step toolchain_binutils_src OK "AOSP binutils 目录：$BINUTILS_DIR，软链 $N_LINK 个工具"
else
  step toolchain_binutils_src WARN "AOSP gcc 目录里没找到 as，改用 apt 兜底"
fi
export PATH="$GNU_BIN${BINUTILS_DIR:+:$BINUTILS_DIR}:$PATH"

if ! command -v aarch64-linux-gnu-as >/dev/null 2>&1; then
  if apt-get update -qq >"$LOGS/apt_update.log" 2>&1 && \
     apt-get install -y -qq binutils-aarch64-linux-gnu >>"$LOGS/apt_install.log" 2>&1; then
    for t in $TOOLS; do
      if [ -x "/usr/bin/aarch64-linux-gnu-$t" ] && [ ! -e "$GNU_BIN/aarch64-linux-android-$t" ]; then
        ln -sf "/usr/bin/aarch64-linux-gnu-$t" "$GNU_BIN/aarch64-linux-android-$t"
      fi
    done
    step toolchain_apt_binutils OK "apt 安装 binutils-aarch64-linux-gnu 兜底成功"
  else
    step toolchain_apt_binutils FAIL "apt 装不上，见 apt_*.log"
  fi
fi

if command -v aarch64-linux-gnu-as >/dev/null 2>&1; then
  step toolchain_gnu_as OK "$(aarch64-linux-gnu-as --version 2>&1 | head -1)"
else
  step toolchain_gnu_as FAIL "仍无 aarch64-linux-gnu-as；VDSO 必定回退 x86 as"
fi

###############################################################################
# 2. 下载 + 多层解压 + 定位 Code_Opensource
###############################################################################
log "2/6 下载并解压华为开源包"

DEST="$WS/$ARCHIVE_NAME"
if [ -f "$DEST" ] && [ "$(stat -c %s "$DEST")" -gt 100000000 ]; then
  step download OK "已存在，跳过下载"
else
  # URL 含 & —— 必须整体加引号，否则 shell 会截断到 downloadId 为止
  # 同上：curl 7.68.0 无 --retry-all-errors；-D / stderr 留档便于下次直接看状态码
  if curl --fail --location --show-error --silent \
       --retry 5 --retry-delay 10 \
       --connect-timeout 30 --max-time 1800 \
       -A 'Mozilla/5.0 (X11; Linux x86_64)' -H 'Accept: */*' \
       -D "$LOGS/download_headers.txt" \
       -o "$DEST" "$DOWNLOAD_URL" \
       2> "$LOGS/download_curl.err"; then
    step download OK "$(du -h "$DEST" | cut -f1)"
  else
    step download FAIL "curl 失败；看 download_curl.err / download_headers.txt 定状态码"
  fi
fi

if [ -f "$DEST" ]; then
  SIZE=$(stat -c %s "$DEST")
  if [ "$SIZE" -lt 100000000 ]; then
    step archive_check FAIL "体积仅 $SIZE 字节，疑似 HTML 错误页而非 gz 包"
  elif gzip -t "$DEST" 2>"$LOGS/gzip_test.err"; then
    step archive_check OK "gzip 完整性通过，$SIZE 字节"
    sha256sum "$DEST" | tee "$LOGS/archive.sha256"
  else
    step archive_check FAIL "gzip -t 失败，见 gzip_test.err"
  fi
  cp "$DEST" "$SRC/"
fi

find_code_tree() {
  find "$SRC" -maxdepth 8 -type d -name 'Code_Opensource' -print -quit 2>/dev/null || true
}

TREE=""
for round in 1 2 3 4; do
  TREE=$(find_code_tree)
  [ -n "$TREE" ] && break
  log "  解压轮次 $round"
  while IFS= read -r f; do
    kind=$(file -b "$f")
    case "$kind" in
      *gzip\ compressed*|*tar\ archive*|*POSIX\ tar*|*GNU\ tar*)
        d="${f}.unpack"
        mkdir -p "$d"
        if tar -xf "$f" -C "$d" 2>"$LOGS/tar_${round}.err"; then
          rm -f "$f"
        elif gzip -dc "$f" > "$WS/inner.bin" 2>/dev/null; then
          mv "$WS/inner.bin" "$d/inner.bin"
          rm -f "$f"
        else
          rmdir "$d" 2>/dev/null || true
        fi
        ;;
    esac
  done < <(find "$SRC" -type f -printf '%s %p\n' | sort -rn | cut -d' ' -f2-)
done

TREE=$(find_code_tree)
if [ -z "$TREE" ]; then
  step unpack FAIL "4 轮后仍找不到 Code_Opensource；见 tar_*.err"
  KROOT=""
else
  step unpack OK "$TREE"
  log "  Code_Opensource 内容"
  ls -la "$TREE" | tee "$LOGS/tree_listing.txt"
  cp "$TREE/README_Kernel.txt" "$ART/README_Kernel.txt" 2>/dev/null || true
  cp "$TREE/README_Version.txt" "$ART/README_Version.txt" 2>/dev/null || true
  cp "$TREE/README_MODULE.txt" "$ART/README_MODULE.txt" 2>/dev/null || true
  cat "$TREE/README_Kernel.txt" > "$LOGS/README_Kernel.txt" 2>/dev/null || true
  cat "$TREE/README_Version.txt" > "$LOGS/README_Version.txt" 2>/dev/null || true

  # external/ 600M：host 工具 + autotest 元数据，不进 make；
  # 且含 METADATA 目录，正是手机端 EISDIR 报错的来源。
  if [ -d "$TREE/external" ]; then
    rm -rf "$TREE/external"
    step drop_external OK "删除 external/（600M，不参与内核构建）"
  fi

  KROOT=""
  MF=$(find "$TREE" -maxdepth 3 -name Makefile \
        -exec grep -l 'PATCHLEVEL = 10' {} + 2>/dev/null | head -n 1 || true)
  [ -n "$MF" ] && KROOT=$(dirname "$MF")
  if [ -n "$KROOT" ]; then
    step kernel_root OK "$KROOT"
    grep -E '^(VERSION|PATCHLEVEL|SUBLEVEL|NAME)' "$KROOT/Makefile" | tee "$LOGS/kernel_version.txt"
  else
    step kernel_root FAIL "未定位到含 PATCHLEVEL = 10 的 Makefile"
  fi
fi

if [ -n "$KROOT" ]; then
  # 防止 LOCALVERSION 自动追加 '+'
  : > "$KROOT/.scmversion"
  step scmversion OK "写入空 .scmversion"

  # README_Kernel.txt 要求把 clang-r353983c 放到 $(kernel)/../../prebuilts/clang/host/linux-x86
  CLANG_RPATH="$(dirname "$(dirname "$KROOT")")/prebuilts/clang/host/linux-x86"
  mkdir -p "$CLANG_RPATH"
  ln -sfn "$CLANG_DIR" "$CLANG_RPATH/clang-r353983c"
  # 本树 Makefile 的 CLANG_PREBUILTS_PATH 实际指向 clang-r416183b1/，与 README 写的
  # clang-r353983c 不一致；两个别名都指向同一份下载的 clang，双保险。
  ln -sfn "$CLANG_DIR" "$CLANG_RPATH/clang-r416183b1"
  step clang_rpath OK "$CLANG_RPATH/clang-r353983c + clang-r416183b1 -> $CLANG_DIR"

  # 只探测、不改源码：命令行变量优先级高于 Makefile 内赋值
  grep -n -E 'CROSS_COMPILE|CLANG|REAL_CC|prebuilts/clang' "$KROOT/Makefile" \
    > "$LOGS/makefile_toolchain_probe.txt" 2>/dev/null || true
  step makefile_probe OK "见 makefile_toolchain_probe.txt（不改 Makefile）"
  df -h "$WS" | tee "$LOGS/disk_after_unpack.txt"
fi

###############################################################################
# 3. 阶段 A：原样树编译（Module.symvers 给 dfroot.ko）
###############################################################################
MAKEV="ARCH=arm64 CROSS_COMPILE=aarch64-linux-android- CLANG_TRIPLE=aarch64-linux-gnu-"
# Makefile: CLANG_PREBUILTS_PATH ?= $(srctree)/../../prebuilts/clang/host/linux-x86/clang-r416183b1/
#           CLANG_PREBUILT_BIN  := $(CLANG_PREBUILTS_PATH)bin/  →  HOSTCC/CC = .../bin/clang
# ?= 不覆盖命令行变量，这里直接指到下载的那份 clang；尾部斜杠必须保留（后面拼 bin/）。
# 原 REAL_CC 在本树 Makefile 里不存在，删掉。
MAKEV="$MAKEV CLANG_PREBUILTS_PATH=$CLANG_DIR/ CONFIG_SECTION_MISMATCH_WARN_ONLY=y"

###############################################################################
# 2b. 真机内核配置：离线从 boot.img 抠 ikconfig，完全不碰 /proc
###############################################################################
# HarmonyOS 对 app 域收紧了整个 procfs（连 /proc/version 都 Permission denied），
# 但 /proc/config.gz 节点存在即证明 CONFIG_IKCONFIG_PROC=y → CONFIG_IKCONFIG=y，
# ikconfig 数据块一定嵌在内核镜像里，extract-ikconfig 可离线取出。
# 优先级：BOOT_IMG_URL > baseline/boot_orig.img > baseline/tas.config > 内置 defconfig
log "2b. 真机 config（离线 ikconfig）"

BOOT_IMG="$OUT/boot_orig.img"
BOOT_IMG_URL=${BOOT_IMG_URL:-""}
if [ -n "$BOOT_IMG_URL" ]; then
  if curl -fL --retry 3 --connect-timeout 30 "$BOOT_IMG_URL" -o "$BOOT_IMG" \
        >"$LOGS/boot_download.log" 2>&1; then
    step boot_img OK "BOOT_IMG_URL 下载 $(du -h "$BOOT_IMG" | cut -f1)"
  else
    step boot_img WARN "BOOT_IMG_URL 下载失败，见 boot_download.log"
    rm -f "$BOOT_IMG"
  fi
elif [ -f "$BASE/boot_orig.img" ]; then
  cp -f "$BASE/boot_orig.img" "$BOOT_IMG"
  step boot_img OK "baseline/boot_orig.img（$(du -h "$BOOT_IMG" | cut -f1)）"
fi

if [ -f "$BOOT_IMG" ]; then
  # 华为 boot.img 的 kernel 段是 gzip 压缩的，IKCFG_ST 只存在于解压后的
  # Image 里，直接对 boot.img 跑 extract-ikconfig 一定找不到。
  # 这里完整解包：Android boot header → kernel 段 → gzip 解压 → IKCFG_ST+gzip。
  python3 - "$BOOT_IMG" "$OUT/tas.config.ik" "$OUT/Image.ik" <<'PY' 2>"$LOGS/ikconfig.err"
import sys, struct, zlib
src, cfgout, imgout = sys.argv[1], sys.argv[2], sys.argv[3]
d = open(src, 'rb').read()
cands = []
def scan(tag, buf):
    p = buf.find(b'IKCFG_ST')
    if p < 0: return False
    for off in range(p, min(p + 128, len(buf))):
        if buf[off:off+2] != b'\x1f\x8b': continue
        try:
            c = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(buf[off:])
            if b'CONFIG_' in c[:4096]:
                open(cfgout, 'wb').write(c)
                print('%s: IKCFG_ST at 0x%x, gzip at 0x%x, config %d bytes' % (tag, p, off, len(c)))
                return True
        except Exception: pass
    return False
# 1) 直接扫原始文件（未压缩内核 / 已经拆出的 Image）
if scan('raw', d): sys.exit(0)
# 2) Android bootimg：取 kernel_size / page_size，定位 kernel 段
if d[:8] == b'ANDROID!':
    ks, ka, rs, ra, ss, sa, ta, ps, hv, ov = struct.unpack_from('<10I', d, 8)
    print('bootimg v%d kernel_size=0x%x page_size=%d' % (hv, ks, ps))
    k = d[ps:ps + ks]
    if k[:2] == b'\x1f\x8b':
        try:
            k = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(k)
            open(imgout, 'wb').write(k)
            print('kernel gz decompressed: %d bytes' % len(k))
        except Exception as e:
            print('kernel gzip fail:', e); sys.exit(1)
    if scan('kernel', k): sys.exit(0)
# 3) 全文件暴力找 gzip 流后扫
for mag in (b'\x1f\x8b\x08', b'\x04\x22\x4d\x18'):
    p = 0
    while True:
        p = d.find(mag, p)
        if p < 0: break
        try:
            c = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(d[p:])
            if len(c) > 1000000 and scan('gzip@0x%x' % p, c): sys.exit(0)
        except Exception: pass
        p += 1
print('IKCFG not found'); sys.exit(1)
PY
  if grep -q '^CONFIG_' "$OUT/tas.config.ik" 2>/dev/null; then
    cp -f "$OUT/tas.config.ik" "$OUT/tas.config"
    step ikconfig OK "从 boot 镜像抠出 $(grep -c '^CONFIG_' "$OUT/tas.config") 项配置"
    # 顺带把内核版本串留档，确认是不是当前在跑的那颗
    grep -a -m1 -o 'Linux/arm64 [0-9.]* Kernel Configuration' "$OUT/tas.config.ik" \
      > "$LOGS/kernel_version.txt" 2>/dev/null || true
    grep -a -m1 'CONFIG_CC_VERSION_TEXT' "$OUT/tas.config.ik" >> "$LOGS/kernel_version.txt" 2>/dev/null || true
  else
    step ikconfig WARN "未抠出 ikconfig，见 ikconfig.err；回退 baseline/tas.config 或内置 defconfig"
  fi
fi

if [ ! -f "$OUT/tas.config" ] && [ -f "$BASE/tas.config" ]; then
  cp -f "$BASE/tas.config" "$OUT/tas.config"
  step ikconfig OK "baseline/tas.config（手工导出）"
fi
[ -f "$OUT/tas.config" ] || step ikconfig SKIP "无真机 config，走 merge_kirin990_defconfig"

config_into() {
  local out="$1" tag="$2"
  if [ -f "$OUT/tas.config" ]; then
    cp "$OUT/tas.config" "$out/.config"
    if make $MAKEV -C "$KROOT" O="$out" olddefconfig >"$LOGS/${tag}_olddefconfig.log" 2>&1; then
      step "${tag}_config" OK "真机 ikconfig → olddefconfig"
    else
      step "${tag}_config" FAIL "olddefconfig 失败，见 ${tag}_olddefconfig.log"
    fi
  elif [ -n "$KROOT" ]; then
    if make $MAKEV -C "$KROOT" O="$out" merge_kirin990_defconfig >"$LOGS/${tag}_defconfig.log" 2>&1; then
      step "${tag}_config" OK "merge_kirin990_defconfig（无 baseline/tas.config，走内置 defconfig）"
    else
      step "${tag}_config" FAIL "merge_kirin990_defconfig 失败，见 ${tag}_defconfig.log"
    fi
  else
    step "${tag}_config" SKIP "无源码树"
  fi
}

build_into() {
  local out="$1" tag="$2" target="${3:-Image.gz}"
  if make $MAKEV -C "$KROOT" O="$out" -j"$MAKE_JOBS" "$target" \
       2>&1 | tee "$LOGS/${tag}_build.log"; then
    step "$tag" OK "$target 编译完成"
    return 0
  else
    step "$tag" FAIL "编译失败；完整日志见 ${tag}_build.log"
    return 1
  fi
}

if [ "$BUILD_KERNEL" != "true" ]; then
  step build_stock SKIP "BUILD_KERNEL=false"
elif [ -z "$KROOT" ] || [ ! -x "$CLANG_DIR/bin/clang" ]; then
  step build_stock SKIP "缺源码树或 clang"
else
  log "3/6 阶段 A：原样树"
  config_into "$OUT_STOCK" stock
  build_into "$OUT_STOCK" build_stock Image.gz || true
  # Android common kernel 改过命名：这棵树 modpost 产出的是 vmlinux.symvers，
  # 不是标准 Module.symvers（日志: MODPOST vmlinux.symvers）。
  # 外部模块 modpost 只认 $(objtree)/Module.symvers，这里补一份别名。
  if [ -f "$OUT_STOCK/vmlinux.symvers" ] && [ ! -f "$OUT_STOCK/Module.symvers" ]; then
    cp -f "$OUT_STOCK/vmlinux.symvers" "$OUT_STOCK/Module.symvers"
    step symvers_alias OK "vmlinux.symvers → Module.symvers（$(wc -l < "$OUT_STOCK/Module.symvers") 行符号）"
  fi
fi

###############################################################################
# 4. 补丁：离线做好的 diff 直接 patch -p1（git diff --no-index 产物兼容）
###############################################################################
log "4/6 应用补丁（PATCH_SET=$PATCH_SET）"

shopt -s nullglob
ALL_PATCHES=( "$PDIR"/*.diff "$PDIR"/*.patch )
shopt -u nullglob
PATCHES=()
case "$PATCH_SET" in
  none) ;;
  ksu) for p in "${ALL_PATCHES[@]}"; do case "$(basename "$p")" in 0[1-4]-*) PATCHES+=("$p");; esac; done ;;
  all)  PATCHES=( "${ALL_PATCHES[@]}" ) ;;
  *)    step patch WARN "未知 PATCH_SET=$PATCH_SET，按 none 处理" ;;
esac

if [ "$PATCH_SET" = "none" ]; then
  step patch OK "保持原样树（dfroot.ko 的符号 CRC 需要它）"
elif [ "${#PATCHES[@]}" -eq 0 ]; then
  step patch WARN "PATCH_SET=$PATCH_SET 但 patches/ 下无匹配文件"
elif [ -z "$KROOT" ]; then
  step patch SKIP "无源码树"
else
  BAD=0
  for p in "${PATCHES[@]}"; do
    if ! patch -p1 --dry-run --forward -d "$KROOT" < "$p" >"$LOGS/$(basename "$p").dryrun" 2>&1; then
      step "patch_dryrun_$(basename "$p")" FAIL "上下文漂移，见 $(basename "$p").dryrun"
      BAD=1
    fi
  done
  if [ "$BAD" -eq 0 ]; then
    for p in "${PATCHES[@]}"; do
      patch -p1 --forward -d "$KROOT" < "$p" >>"$LOGS/patch_apply.log" 2>&1
      step "patch_$(basename "$p")" OK "已应用"
    done
    : > "$KROOT/.scmversion"
  else
    step patch FAIL "存在 dry-run 失败，全部跳过应用，避免半吊子树"
  fi
fi

# ReSukiSU 手动 hook 清单：缺一条官方会直接编译失败
if [ -n "$KROOT" ]; then
  log "  manual hook 清单"
  : > "$LOGS/hook_checklist.txt"
  for spec in \
    'fs/stat.c:ksu_handle_stat' \
    'fs/exec.c:ksu_handle_execveat' \
    'fs/open.c:ksu_handle_faccessat' \
    'kernel/reboot.c:ksu_handle_reboot' \
    'drivers/input/input.c:ksu_handle_input_event' \
    'kernel/sys.c:ksu_handle_setresuid' \
    'fs/read_write.c:ksu_handle_read' \
    'security/selinux/selinuxfs.c:ksu_handle_selinux'; do
    f="${spec%%:*}"; sym="${spec##*:}"
    if grep -q "$sym" "$KROOT/$f" 2>/dev/null; then
      echo "OK      $f ($sym)" | tee -a "$LOGS/hook_checklist.txt"
    else
      echo "MISSING $f ($sym)" | tee -a "$LOGS/hook_checklist.txt"
    fi
  done
  step hook_checklist OK "见 hook_checklist.txt（PATCH_SET=none 时全 MISSING 属预期）"
fi

###############################################################################
# 5. 阶段 B：打补丁树编译 + 可选 dfroot.ko
###############################################################################
if [ "$BUILD_KERNEL" != "true" ]; then
  step build_ksu SKIP "BUILD_KERNEL=false"
elif [ "$PATCH_SET" = "none" ]; then
  step build_ksu SKIP "PATCH_SET=none，无补丁树可编"
elif [ -z "$KROOT" ]; then
  step build_ksu SKIP "无源码树"
else
  log "5/6 阶段 B：补丁树"
  config_into "$OUT_KSU" ksu
  build_into "$OUT_KSU" build_ksu Image.gz || true
fi

log "5b. 可选：dfroot.ko（用原样树的 Module.symvers）"
if [ -z "$DFROOT_REPO" ]; then
  step dfroot_ko SKIP "未设置 DFROOT_REPO（填上 DFRoot 仓库地址即启用）"
elif [ ! -f "$OUT_STOCK/Module.symvers" ]; then
  step dfroot_ko SKIP "缺 out-stock/Module.symvers，先让阶段 A 编译成功"
else
  if git clone --depth=1 "$DFROOT_REPO" "$WS/DFRoot" >"$LOGS/dfroot_clone.log" 2>&1; then
    LKM="$WS/DFRoot/lkm"
    if [ -f "$LKM/Makefile" ]; then
      cp "$OUT_STOCK/Module.symvers" "$LKM/Module.symvers"
      # 阶段 A 只编了 Image.gz，没跑 modules_prepare → 缺 $(objtree)/scripts/module.lds，
      # 外部模块链接 .ko 时会报 "No rule to make target 'scripts/module.lds'"。
      # 先补这一步（上游在 DDK 容器里 KDIR 已预置完整构建目录，故从未暴露）。
      if make $MAKEV -C "$KROOT" O="$OUT_STOCK" modules_prepare \
           2>&1 | tee "$LOGS/dfroot_prepare.log"; then
        step dfroot_prepare OK "scripts/module.lds 已生成"
      else
        step dfroot_prepare WARN "modules_prepare 失败，见 dfroot_prepare.log"
      fi
      # 外部模块 kbuild：源码树 -C + O= 指向已整编过的 stock 输出目录，
      # 保证用同一份 Module.symvers / autoconf.h / 编译器。
      # 注：上游 lkm/Makefile 是给 DDK 容器 + KMI 变量用的，若它自己再设
      # KDIR / 调 make -C，会与这里的 M= 冲突，见 dfroot_build.log 再适配。
      if make -C "$KROOT" O="$OUT_STOCK" M="$LKM" $MAKEV -j"$MAKE_JOBS" \
           2>&1 | tee "$LOGS/dfroot_build.log"; then
        KO=$(find "$LKM" -name 'dfroot*.ko' -print -quit)
        if [ -n "$KO" ]; then
          # 照上游 lkm/Makefile / workflow 剥段，避免 BTF / llvm_addrsig / hyp.* 残留
          # 裸 objcopy 是 x86 版，不认 aarch64 ko；用同套 clang 的 llvm-objcopy
          "$CLANG_DIR/bin/llvm-objcopy" --strip-unneeded \
            -R .comment -R .note.gnu.build-id -R .note.gnu.property \
            -R .note.Linux -R .note.GNU-stack \
            -R .BTF -R .BTF.base -R .llvm_addrsig \
            -R .hyp.text -R .hyp.bss -R .hyp.rodata -R .hyp.event_ids \
            -R .hyp.patchable_function_entries -R .hyp.data \
            "$KO" 2>"$LOGS/dfroot_objcopy.err" || true
          cp "$KO" "$ART/dfroot-kirin990-5.10.43.ko"
          # exp.c 里 .incbin "ko/dfroot-android12-5.10.ko"，同名可直接塞进 App
          cp "$KO" "$ART/dfroot-android12-5.10.ko"
          if command -v modinfo >/dev/null 2>&1; then
            modinfo "$ART/dfroot-kirin990-5.10.43.ko" > "$LOGS/dfroot_modinfo.txt" 2>&1 || true
          else
            readelf -h "$ART/dfroot-kirin990-5.10.43.ko" > "$LOGS/dfroot_modinfo.txt" 2>&1 || true
          fi
          step dfroot_ko OK "$(du -h "$ART/dfroot-kirin990-5.10.43.ko" | cut -f1)，见 dfroot_modinfo.txt"
        else
          step dfroot_ko FAIL "make 成功但未找到 dfroot*.ko"
        fi
      else
        step dfroot_ko FAIL "见 dfroot_build.log"
      fi
    else
      step dfroot_ko SKIP "DFRoot 仓库里没有 lkm/Makefile，结构不同需适配"
    fi
  else
    step dfroot_ko FAIL "clone 失败，见 dfroot_clone.log"
  fi
fi

###############################################################################
# 6. 归集产物 + summary
###############################################################################
log "6/6 归集产物"

collect() {
  local out="$1" tag="$2"
  [ -d "$out" ] || return 0
  mkdir -p "$ART/$tag"
  for f in "$out/.config" "$out/include/generated/autoconf.h" \
           "$out/vmlinux" "$out/Module.symvers" "$out/vmlinux.symvers" \
           "$out/arch/arm64/boot/Image.gz" "$out/arch/arm64/boot/Image.gz-dtb"; do
    [ -f "$f" ] && cp -f "$f" "$ART/$tag/" 2>/dev/null || true
  done
  [ -f "$out/.config" ] && cp -f "$out/.config" "$ART/$tag/final.config"
}
collect "$OUT_STOCK" stock
collect "$OUT_KSU" ksu

# 真机 ikconfig 与官方包 defconfig 差异：关键项对照 + 限量 unified diff
if [ -f "$OUT/tas.config" ] && [ -f "$ART/stock/final.config" ]; then
  python3 - "$OUT/tas.config" "$ART/stock/final.config" "$LOGS/config_diff.txt" <<'PY'
import sys, re, difflib
a, b, o = sys.argv[1], sys.argv[2], sys.argv[3]
def load(p):
    d = {}
    for ln in open(p, errors='replace'):
        ln = ln.strip()
        m = re.match(r'^CONFIG_([A-Z0-9_]+)=(.*)$', ln)
        if m: d[m.group(1)] = m.group(2)
        else:
            m = re.match(r'^# CONFIG_([A-Z0-9_]+) is not set$', ln)
            if m: d[m.group(1)] = 'not set'
    return d
A, B = load(a), load(b)
KEY = re.compile(r'^(KPROBES|KPROBE_EVENTS|MODULES|MODVERSIONS|MODULE_SIG|MODULE_SIG_FORCE|'
  r'IKCONFIG|KALLSYMS|KALLSYMS_ALL|LOCALVERSION|HKIP_|HUAWEI_|HW_ROOT|KSU|CFI_CLANG|'
  r'SHADOW_CALL_STACK|LTO_CLANG|SECCOMP|STRICT_KERNEL_RWX|DEBUG_RODATA|CC_IS_CLANG|CLANG_VERSION)')
keys = sorted(set(k for k in set(A) | set(B) if KEY.match(k)))
out = ['# 真机 ikconfig vs merge_kirin990_defconfig', '',
       '| 配置项 | 真机 | 官方包 | 差异 |', '|---|---|---|---|']
diffkeys = []
for k in keys:
    x, y = A.get(k, '(缺)'), B.get(k, '(缺)')
    flag = '' if x == y else '**≠**'
    if flag: diffkeys.append(k)
    out.append('| `CONFIG_%s` | `%s` | `%s` | %s |' % (k, x, y, flag))
out += ['', '共 %d 个关键项，其中 %d 项不一致：%s' % (len(keys), len(diffkeys), ', '.join(diffkeys) or '无'),
        '', '## 关键结论', '']
for k, why in [('KPROBES', 'dfroot.c 的 register_kprobe 依赖'),
               ('MODVERSIONS', '外部模块符号 CRC 校验'),
               ('MODULE_SIG', '自编 ko 是否需要签名'),
               ('MODULE_SIG_FORCE', '强制签名检查'),
               ('IKCONFIG', 'ikconfig 数据是否嵌入镜像')]:
    out.append('- `CONFIG_%s`: 真机 `%s`（%s）' % (k, A.get(k, '(缺)'), why))
out += ['', '## unified diff（前 200 行）', '```']
la = open(a, errors='replace').read().splitlines()
lb = open(b, errors='replace').read().splitlines()
out += list(difflib.unified_diff(la, lb, 'tas.config', 'final.config', n=1))[:200]
out += ['```']
open(o, 'w').write('\n'.join(out) + '\n')
PY
  cp -f "$LOGS/config_diff.txt" "$ART/config_diff.txt" 2>/dev/null || true
  step config_diff OK "$(grep -c '| .**≠**' "$LOGS/config_diff.txt" 2>/dev/null || echo 0) 项关键配置不一致，见 config_diff.txt"
fi
# 真机 config 本身也留一份给 API 直接读
[ -f "$OUT/tas.config" ] && cp -f "$OUT/tas.config" "$ART/tas.config.ik" 2>/dev/null || true

[ -f "$OUT/steps.tsv" ] && cp "$OUT/steps.tsv" "$ART/steps.tsv"
cp -r "$LOGS" "$ART/logs" 2>/dev/null || true

STOCK_STATUS=$(awk -F'\t' '$1=="build_stock"{print $2}' "$STATUS" | tail -1)
KSU_STATUS=$(awk -F'\t' '$1=="build_ksu"{print $2}' "$STATUS" | tail -1)
[ -z "$STOCK_STATUS" ] && STOCK_STATUS="SKIP"
[ -z "$KSU_STATUS" ] && KSU_STATUS="SKIP"

{
  echo "# TAS-AN00 / Kirin 990 5G · 5.10.43 内核编译"
  echo
  echo "| 项 | 结果 |"
  echo "|---|---|"
  echo "| 阶段 A 原样树 | **$STOCK_STATUS** |"
  echo "| 阶段 B 补丁树 | **$KSU_STATUS** |"
  echo "| 补丁集 | \`$PATCH_SET\` |"
  echo "| 配置 | $([ -f "$OUT/tas.config" ] && echo '真机 config（离线 ikconfig / baseline）' || echo 'merge_kirin990_defconfig（内置）') |"
  echo "| 工具链 | $(basename "$CLANG_DIR")（$("$CLANG_DIR/bin/clang" --version 2>/dev/null | sed -n 's/.*clang version \([0-9.]*\).*/\1/p' | head -1)）+ aarch64-linux-android-4.9 |"
  echo
  echo "产物：\`stock/Module.symvers\`（dfroot.ko 对 CRC）、\`stock/Image.gz\`、\`ksu/Image.gz\`、\`logs/\`"
  echo
  echo "> \`dfroot.ko\` 必须用 **stock** 的 Module.symvers：它加载进当前运行的原厂内核，"
  echo "> KSU 补丁会改导出符号 CRC，用错就是 \`-ENOEXEC\`。"
  echo
  echo "### steps.tsv"
  echo '```'
  cat "$STATUS"
  echo '```'
} > "$OUT/summary.md"
cp "$OUT/summary.md" "$ART/summary.md"

step done OK "stock=$STOCK_STATUS ksu=$KSU_STATUS"
log "最终磁盘"
df -h "$WS" | tee "$LOGS/disk_end.txt"
