#!/bin/sh
# 检查 pc-init 的静态二进制会不会在没有 AVX 的机器上 "invalid opcode" 并 panic。
#
# glibc 的 ifunc 多版本实现（函数名带 avx/avx2/avx512/evex/rtm）里出现 AVX 指令是正常的：
# 运行时会用 CPUID 选实现，基线路径走 SSE2。危险的只有不带这类后缀的函数里的 AVX ——
# 说明整个 libc 被按 -march=x86-64-v3 之类优化过（CachyOS 的 libc.a 就是这样），
# 那种二进制在 QEMU 默认 CPU 或老机器上必崩。
set -u
bin=${1:?用法：check-baseline.sh <二进制>}
out=$(objdump -d --no-show-raw-insn "$bin" | awk '
	/^[0-9a-fA-F]+ <.*>:/ { fn = $2; next }
	fn ~ /(avx|avx2|avx512|evex|rtm|sse4|ssse3)/ { next }
	/(^|[[:space:]])v[a-z0-9]+[[:space:]]/ { printf "%s %s\n", fn, $0; bad++ }
	END { exit bad ? 1 : 0 }')
rc=$?
if [ "$rc" -eq 0 ]; then
	echo "[pc-init] 指令集检查通过：只在 ifunc 变体里有 AVX"
	exit 0
fi
echo "[pc-init] 错误：$bin 在 ifunc 变体之外还有 AVX 指令，启动时会 invalid opcode 并 panic：" >&2
echo "$out" | head -5 | sed "s/^/    /" >&2
echo "[pc-init] 换 PCINIT=ndk（Android NDK 的 bionic 基线）或 PCINIT=glibc（容器里编译）" >&2
exit 1
