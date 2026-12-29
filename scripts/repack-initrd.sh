#!/usr/bin/env bash
# 重打包 initrd：保留第一段（microcode）与第二段（pc-init/persist/update），
# 只替换其中的 pc-init 二进制。
# 用法：repack-initrd.sh <原 initrd.img> <新 pc-init> <输出 initrd.img>
set -Eeuo pipefail
export LC_ALL=C

if [ "$#" -ne 3 ]; then
  echo "用法：$0 <原 initrd.img> <新 pc-init> <输出 initrd.img>" >&2
  exit 2
fi

ORIG=$1
NEW_PC_INIT=$2
OUT=$3

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# 1. 拆出第一段（未压缩 cpio）与第二段（gzip cpio）
python3 - "$ORIG" "$T" <<'PY'
import sys
src, outdir = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
i = data.find(b'TRAILER!!!')
if i < 0:
    raise SystemExit('找不到 cpio TRAILER')
pos = data.find(b'\x00' * 4, i) + 4
while pos < len(data) and data[pos] == 0:
    pos += 1
open(outdir + '/stage1.cpio', 'wb').write(data[:pos])
open(outdir + '/stage2.cpio.gz', 'wb').write(data[pos:])
print('stage1=%d stage2=%d' % (pos, len(data) - pos))
PY

# 2. 解第二段，替换 pc-init
mkdir -p "$T/s2"
gzip -dc "$T/stage2.cpio.gz" | (cd "$T/s2" && cpio -idmu --no-absolute-filenames 2>/dev/null)
install -m 0755 "$NEW_PC_INIT" "$T/s2/pc-init"

# 3. 重新打包第二段为 gzip 压缩的 newc cpio
(cd "$T/s2" && find . -print0 | sort -z | cpio --null -o -H newc 2>/dev/null | gzip -9) > "$T/stage2.new.cpio.gz"

# 4. 合并
cat "$T/stage1.cpio" "$T/stage2.new.cpio.gz" > "$OUT"
echo "已生成 $OUT（$(stat -c %s "$OUT") 字节）"