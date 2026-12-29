#!/usr/bin/env bash
# 生成 ESP 镜像：保留原 efi.img 中的 shim/grub/MOK 证书文件，并加入 /lineage 安装目录
# 与 /boot/grub/grub.cfg。
# 用法：make-esp.sh <原 efi.img> <kernel> <initrd.img> <install-live.id> <grub.cfg> <输出 efi.img> [大小]
set -Eeuo pipefail
export LC_ALL=C

if [ "$#" -lt 6 ]; then
  echo "用法：$0 <原 efi.img> <kernel> <initrd.img> <install-live.id> <grub.cfg> <输出 efi.img> [大小]" >&2
  exit 2
fi

ORIG_EFI=$1
KERNEL=$2
INITRD=$3
IDFILE=$4
GRUBCFG=$5
OUT=$6
# 默认 256M：ESP 不只是引导分区，还是安装目录的所在。/lineage 里约 45MB 是内核+initrd，
# 首次启动时 pc-init 还要在同一个 FAT 上建 misc.img 和 metadata.img（模板 64MiB），
# 给少了会 "cannot create metadata.img: No space left on device"，/metadata 只能退到 RAM。
SIZE=${7:-128M}

for f in "$ORIG_EFI" "$KERNEL" "$INITRD" "$IDFILE" "$GRUBCFG"; do
  [ -s "$f" ] || { echo "make-esp: 缺少输入文件或为空：$f" >&2; exit 1; }
done

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# 1. 解出原 efi.img 内容（shim/grub/MOK 证书）
mkdir -p "$T/orig"
7z x -y -o"$T/orig" "$ORIG_EFI" >/dev/null 2>&1

# 2. 创建新 FAT 镜像并写入原有文件
rm -f "$OUT"
truncate -s "$SIZE" "$OUT"
mkfs.vfat -F 32 -n LINEAGE_PC "$OUT" >/dev/null

# 逐级创建 mtools 目录（mmd 不递归）
mkmdirs() {
  local rel=$1 cur="" part
  local IFS='/'
  for part in $rel; do
    cur="${cur:+$cur/}$part"
    mmd -i "$OUT" "::/$cur" 2>/dev/null || true
  done
}

(cd "$T/orig" && find . -type f -printf '%P\n') | while IFS= read -r rel; do
  dir=$(dirname "$rel")
  [ "$dir" = "." ] || mkmdirs "$dir"
  mcopy -o -i "$OUT" "$T/orig/$rel" "::/$rel"
done

# 3. 加入 /lineage 安装目录与 grub 配置
mkmdirs lineage
mkmdirs boot/grub
mcopy -o -i "$OUT" "$KERNEL" ::/lineage/kernel
mcopy -o -i "$OUT" "$INITRD" ::/lineage/initrd.img
mcopy -o -i "$OUT" "$IDFILE" ::/lineage/install-live.id
mcopy -o -i "$OUT" "$GRUBCFG" ::/boot/grub/grub.cfg

echo "已生成 ESP：$OUT（$(stat -c %s "$OUT") 字节）"
echo "--- 内容 ---"
mdir -i "$OUT" -/ ::/ | sed 's/^/  /'
