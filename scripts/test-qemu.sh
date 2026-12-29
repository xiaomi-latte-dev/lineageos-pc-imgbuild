#!/usr/bin/env bash
# 冒烟测试：用 QEMU 启动整盘镜像。
# 用法: test-qemu.sh <disk.img> <工作目录> [超时秒数] [grub 菜单序号] [测试盘大小]
#   工作目录一般传 build/，临时盘与串口日志都放在这里。
#   菜单序号默认 3，即 scripts/grub.cfg 里的「debug: serial console, kernel log」项。
#   测试盘大小（如 9G）会把稀疏复制出来的盘再扩大，模拟「镜像刷到比它大的 U 盘上」，
#   这样 pc-init 的 pc.data=auto 才有盘尾空闲空间可用。也可用环境变量 QEMU_EXTEND。
# 不改动传入的镜像：先稀疏复制成 <工作目录>/test-disk.img，再改里面的 grub.cfg。
set -euo pipefail

DISK=${1:?用法: test-qemu.sh <disk.img> <工作目录> [超时秒数] [菜单序号]}
WORK=${2:?缺少工作目录}
TIMEOUT=${3:-900}
MENU=${4:-3}
EXTEND=${5:-${QEMU_EXTEND:-}}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
TEST_DISK=$WORK/test-disk.img
TEST_ESP=$WORK/test-esp.img
SERIAL=$WORK/qemu-serial.log
VARS=$WORK/OVMF_VARS.test.fd
CFG_ORIG=$WORK/grub.cfg.orig
CFG_TEST=$WORK/grub.cfg.test

OVMF_CODE=${OVMF_CODE:-/usr/share/edk2/x64/OVMF_CODE.4m.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/edk2/x64/OVMF_VARS.4m.fd}
QEMU=${QEMU:-qemu-system-x86_64}
# Android 用户态（linker64、pc-prepare 等）用到 SSE4.1/SSE4.2，
# QEMU 默认的 qemu64 模型会 invalid opcode panic，所以这里默认 -cpu max。
QEMU_CPU=${QEMU_CPU:-max}

for t in sgdisk dd mcopy mdir sed awk timeout; do
  command -v "$t" >/dev/null || { echo "[qemu] 缺少工具：$t" >&2; exit 1; }
done
command -v "$QEMU" >/dev/null || { echo "[qemu] 找不到 $QEMU" >&2; exit 1; }
[ -r "$OVMF_CODE" ] || { echo "[qemu] 找不到 $OVMF_CODE" >&2; exit 1; }
[ -r "$OVMF_VARS" ] || { echo "[qemu] 找不到 $OVMF_VARS" >&2; exit 1; }

# ESP 是第 1 个分区：用 sgdisk 取起点与扇区数。
START=$(sgdisk -i 1 "$DISK" | sed -n "s/^First sector: \([0-9]*\).*/\1/p")
COUNT=$(sgdisk -i 1 "$DISK" | sed -n "s/^Partition size: \([0-9]*\) sectors.*/\1/p")
[ -n "$START" ] && [ -n "$COUNT" ] || { echo "[qemu] 读不出分区 1 的布局" >&2; exit 1; }

echo "[qemu] 复制测试盘 $TEST_DISK"
cp --sparse=always "$DISK" "$TEST_DISK"
if [ -n "$EXTEND" ]; then
  truncate -s "$EXTEND" "$TEST_DISK"
  echo "[qemu] 测试盘扩到 $EXTEND（模拟比镜像大的 U 盘，给 pc.data=auto 留出盘尾空间）"
fi

dd if="$TEST_DISK" of="$TEST_ESP" bs=512 skip="$START" count="$COUNT" status=none
mcopy -n -i "$TEST_ESP" ::/boot/grub/grub.cfg "$CFG_ORIG"
# 只改 set 行：直接追加会被 grub.cfg 里原有的 set default=0 盖掉。
{ sed -e "s/^set default=.*/set default=$MENU/" -e "s/^set timeout=.*/set timeout=0/" "$CFG_ORIG"
  grep -q "^set default=" /dev/null 2>/dev/null || true; } > "$CFG_TEST"
grep -q "^set default=" "$CFG_TEST" || echo "set default=$MENU" >> "$CFG_TEST"
grep -q "^set timeout=" "$CFG_TEST" || echo "set timeout=0" >> "$CFG_TEST"
mcopy -o -i "$TEST_ESP" "$CFG_TEST" ::/boot/grub/grub.cfg
dd if="$TEST_ESP" of="$TEST_DISK" bs=512 seek="$START" conv=notrunc status=none

cp -f "$OVMF_VARS" "$VARS"
rm -f "$SERIAL"
echo "[qemu] 启动：cpu=$QEMU_CPU，内存 3072M，菜单项 $MENU，串口日志 $SERIAL，超时 ${TIMEOUT}s"
set +e
timeout "$TIMEOUT" "$QEMU" -m 3072 -smp 2 -machine q35 -cpu "$QEMU_CPU" \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$VARS" \
  -drive file="$TEST_DISK",format=raw,if=virtio \
  -nographic -no-reboot -serial "file:$SERIAL" >/dev/null 2>&1
RC=$?
set -e

echo "--- 启动结果 ---"
grep -aE "pc-init: (install folder|created|system /dev)|pc.data=auto|Kernel panic|invalid opcode|servicemanager|boot_completed" "$SERIAL" | tail -12 || true
echo "--- 串口日志末尾 ---"
tail -3 "$SERIAL" || true
if [ "$RC" = 124 ]; then
  echo "[qemu] 到超时被结束（首次启动的 apexd 解压很慢，属正常）"
fi
exit 0
