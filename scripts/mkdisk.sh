#!/usr/bin/env bash
# 组装 GPT 磁盘镜像：ESP + 裸 EROFS system 分区（+ 可选的 data 分区）。
# 用法：mkdisk.sh <efi.img> <system.img> <data.img|-> <disk.img>
#   data.img 传 "-" 表示不预置 data 分区：盘上只留 ESP + system，实际空间留给首次启动时
#   pc-init 在盘尾空闲处现建（pc.data=auto）。
# 全程不需要 root / loop 设备：truncate 建稀疏盘，sgdisk 写 GPT，dd 按偏移写入。
set -Eeuo pipefail
export LC_ALL=C

if [ "$#" -ne 4 ]; then
  echo "用法：$0 <efi.img> <system.img> <data.img|-> <disk.img>" >&2
  exit 2
fi

EFI_IMG=$1
SYSTEM_IMG=$2
DATA_IMG=$3
DISK=$4

[ -s "$EFI_IMG" ] || { echo "mkdisk: 缺少输入文件或为空：$EFI_IMG" >&2; exit 1; }
[ -s "$SYSTEM_IMG" ] || { echo "mkdisk: 缺少输入文件或为空：$SYSTEM_IMG" >&2; exit 1; }

# 分区大小按 1 MiB 向上对齐，保证各分区起始扇区 2048 对齐。
align_mib() {
  local bytes=$1
  local mib=$(( (bytes + 1048575) / 1048576 ))
  [ "$mib" -ge 1 ] || mib=1
  echo "$mib"
}

EFI_MIB=$(align_mib "$(stat -c %s "$EFI_IMG")")
SYSTEM_MIB=$(align_mib "$(stat -c %s "$SYSTEM_IMG")")

WITH_DATA=0
if [ "$DATA_IMG" != "-" ]; then
  [ -s "$DATA_IMG" ] || { echo "mkdisk: 缺少输入文件或为空：$DATA_IMG" >&2; exit 1; }
  DATA_MIB=$(align_mib "$(stat -c %s "$DATA_IMG")")
  WITH_DATA=1
  TOTAL_MIB=$(( 1 + EFI_MIB + SYSTEM_MIB + DATA_MIB + 1 ))
  echo "[mkdisk] 布局（MiB）：EFI=$EFI_MIB  system=$SYSTEM_MIB  userdata=$DATA_MIB  总计=$TOTAL_MIB"
else
  TOTAL_MIB=$(( 1 + EFI_MIB + SYSTEM_MIB + 1 ))
  echo "[mkdisk] 布局（MiB）：EFI=$EFI_MIB  system=$SYSTEM_MIB  userdata=（不预置，首启由 pc-init 现建）  总计=$TOTAL_MIB"
fi

rm -f "$DISK"
truncate -s "${TOTAL_MIB}M" "$DISK"

if [ "$WITH_DATA" = "1" ]; then
  sgdisk --clear --set-alignment=2048 \
    --new=1:2048:+${EFI_MIB}M --typecode=1:ef00 --change-name=1:EFI \
    --new=2:0:+${SYSTEM_MIB}M --typecode=2:8300 --change-name=2:system \
    --new=3:0:+${DATA_MIB}M --typecode=3:8300 --change-name=3:userdata \
    "$DISK" >/dev/null
else
  sgdisk --clear --set-alignment=2048 \
    --new=1:2048:+${EFI_MIB}M --typecode=1:ef00 --change-name=1:EFI \
    --new=2:0:+${SYSTEM_MIB}M --typecode=2:8300 --change-name=2:system \
    "$DISK" >/dev/null
fi

part_start() { sgdisk -i "$1" "$DISK" | awk '/First sector:/ {print $3}'; }

put() {
  local pn=$1 file=$2 desc=$3 start cap sz seek
  start=$(part_start "$pn")
  cap=$(sgdisk -i "$pn" "$DISK" | awk '/Partition size:/ {print $3}')
  sz=$(stat -c %s "$file")
  if [ "$sz" -gt "$(( cap * 512 ))" ]; then
    echo "mkdisk: $desc 大小 $sz 超过分区 $pn 容量 $(( cap * 512 ))" >&2
    exit 1
  fi
  seek=$(( start * 512 / 1048576 ))
  dd if="$file" of="$DISK" bs=1M seek="$seek" conv=notrunc,sparse status=none
  echo "[mkdisk] p$pn $desc <- $file（$sz 字节，位于 ${seek} MiB）"
}

put 1 "$EFI_IMG" "EFI（shim/grub + 安装目录）"
put 2 "$SYSTEM_IMG" "system（裸 EROFS）"
[ "$WITH_DATA" = "1" ] && put 3 "$DATA_IMG" "userdata（独立数据分区）"

echo "[mkdisk] 校验分区表"
sgdisk -v "$DISK" >/dev/null
sgdisk -p "$DISK"

# 校验各分区起始处的文件系统魔数。
EFI_START=$(part_start 1)
got=$(dd if="$DISK" bs=1 skip=$(( EFI_START * 512 + 510 )) count=2 status=none | od -An -tx1 | tr -d ' \n')
if [ "$got" != "55aa" ]; then
  echo "mkdisk: p1 EFI 引导扇区结尾不是 55aa：$got" >&2
  exit 1
fi
echo "[mkdisk] p1 EFI 引导扇区 OK（55aa）"

SYSTEM_START=$(part_start 2)
got=$(dd if="$DISK" bs=1 skip=$(( SYSTEM_START * 512 + 1024 )) count=4 status=none | od -An -tx1 | tr -d ' \n')
if [ "$got" != "e2e1f5e0" ]; then
  echo "mkdisk: p2 EROFS 魔数不符：实际 $got" >&2
  exit 1
fi
echo "[mkdisk] p2 EROFS 魔数 OK（$got）"

if [ "$WITH_DATA" = "1" ]; then
  DATA_START=$(part_start 3)
  # 同时支持 F2FS 与 ext4，两家的魔数位置不同：
  #   F2FS 在分区偏移 1024 处 4 字节 0x10 0x20 0xF5 0xF2
  #   ext4 在分区偏移 1080 处 2 字节 0x53 0xEF
  f2fs_mag=$(dd if="$DISK" bs=1 skip=$(( DATA_START * 512 + 1024 )) count=4 status=none | od -An -tx1 | tr -d ' \n')
  ext4_mag=$(dd if="$DISK" bs=1 skip=$(( DATA_START * 512 + 1080 )) count=2 status=none | od -An -tx1 | tr -d ' \n')
  if [ "$f2fs_mag" = "1020f5f2" ]; then
    echo "[mkdisk] p3 F2FS 魔数 OK（$f2fs_mag）"
  elif [ "$ext4_mag" = "53ef" ]; then
    echo "[mkdisk] p3 ext4 魔数 OK（$ext4_mag）"
  else
    echo "mkdisk: p3 数据分区魔数未知：1024 处 $f2fs_mag，1080 处 $ext4_mag" >&2
    exit 1
  fi
fi

echo "[mkdisk] 完成：$DISK"
echo "[mkdisk] 分区序号：1=EFI 2=system 3=userdata（grub.cfg 里的 pc.system=2 与之对应；data 由 pc.data=auto 现找现建）"
