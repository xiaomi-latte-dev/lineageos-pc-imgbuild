# LineageOS PC 镜像构建 Makefile
# 中间产物：build/；最终产物：out/efi.img、out/system.img、out/disk.img
# 布局：ESP 放 /lineage 安装目录（内核、initrd、install-live.id、grub.cfg），
#       system 为裸 EROFS 分区，data 为独立分区（默认 F2FS，可选 ext4）。

ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
ISO ?= $(ROOT)/lineageos-pc-latest.iso
BUILD ?= $(ROOT)/build
OUT ?= $(ROOT)/out

EFI_OUT := $(OUT)/efi.img
SYSTEM_OUT := $(OUT)/system.img
DISK_OUT := $(OUT)/disk.img

ISO_DIR := $(BUILD)/iso
ESP_DIR := $(BUILD)/esp
SYSTEM_IMG := $(BUILD)/system.img
DATA_IMG := $(BUILD)/data.img
DATA_FS ?= f2fs
# DATA_SIZE=0（默认）表示**不预置** data 分区：disk.img 更小、刷写更快，首次启动时 pc-init
# 会在安装盘的最大空闲处现建一个（grub.cfg 里 pc.data=auto）。填 256M 之类的小值则预置一个
# 占位分区，首次启动同样会被放大到整块盘（原地 resize.f2fs/resize2fs，不动已有数据）。
DATA_SIZE ?= 0
DATA_ARG := $(if $(filter 0,$(DATA_SIZE)),-,$(DATA_IMG))
# ESP 大小：内核约 19M + initrd 约 20M + 首次启动时 pc-init 建的 metadata.img(64MiB) + misc.img(1MiB)
# 约 108M，128M 留出约 20M 余量。改这里会重建 efi.img（靠 esp.stamp 跟踪）。
ESP_SIZE ?= 128M

ISO_STAMP := $(BUILD)/iso.stamp
PCINIT_BIN := $(BUILD)/pc-init
INITRD_PATCHED := $(BUILD)/initrd.img
ESP_STAMP := $(BUILD)/esp.stamp

# ---- pc-init 的编译器 ---------------------------------------------------------
# 必须编出**不含 AVX** 的静态二进制：pc-init 是 pid 1，一旦用到 CPU 不支持的指令就是
# "invalid opcode" + init 被杀 + kernel panic（本仓库实测过）。
# 宿主优化版 glibc（CachyOS 等）的静态 libc.a 自带 AVX，-mno-avx 也压不住。
# PCINIT 三选一：
#   ndk   （默认）本地 Android NDK 的 bionic，无 AVX；按 Android x86_64 ABI 基线是 SSSE3/SSE4.2
#   glibc 容器里 Debian glibc 静态编译，真 x86-64 基线（只有 SSE2），代价是需要 docker 与网络
#   host  本机 gcc，可能带上宿主 libc.a 的 AVX，会被 scripts/check-baseline.sh 拦下
# 注意：glibc 版 pc-init 能跑到系统起来，但 Android 用户态自己（/system/bin/linker64 等）
# 就用了 SSE4.1/SSE4.2，所以 **QEMU 必须 -cpu max 之类带 SSE4.2 的 CPU 模型**，
# 只解决 pc-init 的指令集是不够的。真机只要是 Nehalem 之后都没问题。
NDK ?= /opt/android-ndk
NDK_HOST ?= linux-x86_64
NDK_TARGET ?= x86_64-linux-android29
NDK_CLANG := $(firstword $(wildcard $(NDK)/toolchains/llvm/prebuilt/$(NDK_HOST)/bin/clang))
PCINIT ?= $(if $(NDK_CLANG),ndk,host)
PCINIT_CC ?= gcc
PCINIT_DOCKER ?= docker
PCINIT_IMAGE ?= debian:trixie

TOOLS := xorriso sgdisk mkfs.f2fs mkfs.ext4 mcopy mmd mdir objdump cp dd truncate stat od awk gzip cpio numfmt

# QEMU 冒烟测试（make qemu）：默认超时 900 秒，CPU 模型必须是带 SSE4.2 的。
QEMU ?= qemu-system-x86_64
QEMU_TIMEOUT ?= 900
QEMU_CPU ?= max
# 测试盘扩到多大（稀疏文件）。pc.data=auto 要在盘尾现建 data 分区，所以冒烟测试得给盘留出空间；
# 留空就是按镜像原大小测，那种情况下 pc-init 会报没有空间建 data（属于预期行为）。
QEMU_EXTEND ?=

.DELETE_ON_ERROR:
.PHONY: all clean distclean check-tools qemu
.DEFAULT_GOAL := all

all: $(EFI_OUT) $(SYSTEM_OUT) $(DISK_OUT)

check-tools:
	@for t in $(TOOLS); do command -v $$t >/dev/null 2>&1 || { echo "缺少工具：$$t" >&2; exit 1; }; done
	@echo "工具检查通过"

$(BUILD):
	mkdir -p $@

$(OUT):
	mkdir -p $@

# 只在 ISO 变化时重新提取，避免重复解压 2.8GB 镜像。
$(ISO_STAMP): $(ISO) | $(BUILD)
	@if [ -d $(ISO_DIR) ]; then find $(ISO_DIR) -type d -exec chmod u+w {} +; rm -rf $(ISO_DIR); fi
	mkdir -p $(ISO_DIR)
	echo "[iso] 提取 $(ISO)"
	xorriso -osirrox on -indev $(ISO) \
	  -extract /efi.img $(ISO_DIR)/efi.img \
	  -extract /lineage $(ISO_DIR)/lineage \
	  -extract /boot/grub/grub.cfg $(ISO_DIR)/grub.cfg >/dev/null
	test -s $(ISO_DIR)/efi.img
	test -s $(ISO_DIR)/lineage/system.img
	test -s $(ISO_DIR)/lineage/install-live.id
	test -s $(ISO_DIR)/lineage/kernel
	test -s $(ISO_DIR)/lineage/initrd.img
	touch $@

# 编译 patch 版 pc-init（支持 pc.system/pc.data 分区模式）。
$(PCINIT_BIN): $(ROOT)/src/pc_init.c $(ROOT)/scripts/check-baseline.sh | $(BUILD)
ifeq ($(PCINIT),ndk)
	@test -x "$(NDK_CLANG)" || { echo "[pc-init] PCINIT=ndk 但找不到 $(NDK_CLANG)" >&2; exit 1; }
	@echo "[pc-init] ndk：$(NDK_CLANG) --target=$(NDK_TARGET)"
	$(NDK_CLANG) --target=$(NDK_TARGET) -O2 -Wall -Wextra -static -o $@ $<
else ifeq ($(PCINIT),glibc)
	@echo "[pc-init] glibc：$(PCINIT_DOCKER) $(PCINIT_IMAGE) 里静态编译（真 x86-64 基线）"
	$(PCINIT_DOCKER) run --rm -v $(ROOT):/work -w /work \
	  -e HUID=$(shell id -u) -e HGID=$(shell id -g) $(PCINIT_IMAGE) bash -c \
	  'apt-get update -qq && apt-get install -y -qq gcc libc6-dev >/dev/null && gcc -O2 -Wall -Wextra -static -o build/.pc-init.tmp src/pc_init.c && chown $$HUID:$$HGID build/.pc-init.tmp'
	mv $(BUILD)/.pc-init.tmp $@
else
	@echo "[pc-init] host：$(PCINIT_CC)"
	$(PCINIT_CC) -O2 -Wall -Wextra -static -o $@ $<
endif
	$(ROOT)/scripts/check-baseline.sh $@

# 重打包 initrd，替换 pc-init。
$(INITRD_PATCHED): $(ISO_STAMP) $(PCINIT_BIN) $(ROOT)/scripts/repack-initrd.sh | $(BUILD)
	$(ROOT)/scripts/repack-initrd.sh $(ISO_DIR)/lineage/initrd.img $(PCINIT_BIN) $@

# 组装 ESP：保留原 shim/grub/MOK 证书，并加入 /lineage 安装目录与 /boot/grub/grub.cfg。
# ESP 大小是命令行变量，用戳文件跟踪，改了 ESP_SIZE 才会重建 efi.img。
$(ESP_STAMP): FORCE | $(BUILD)
	@printf '%s\n' '$(ESP_SIZE)' > $@.tmp
	@if ! cmp -s $@.tmp $@; then mv $@.tmp $@; else rm -f $@.tmp; fi

$(EFI_OUT): $(ISO_STAMP) $(INITRD_PATCHED) $(ROOT)/scripts/grub.cfg $(ROOT)/scripts/make-esp.sh $(ESP_STAMP) | $(OUT)
	$(ROOT)/scripts/make-esp.sh $(ISO_DIR)/efi.img $(ISO_DIR)/lineage/kernel $(INITRD_PATCHED) $(ISO_DIR)/lineage/install-live.id $(ROOT)/scripts/grub.cfg $@ $(ESP_SIZE)

$(SYSTEM_OUT): $(ISO_STAMP) | $(OUT)
	@if [ -f $@ ] && cmp -s $(ISO_DIR)/lineage/system.img $@; then \
	   echo "[system] 复用已有 $@"; touch $@; \
	 else \
	   cp -f $(ISO_DIR)/lineage/system.img $@; \
	 fi

$(SYSTEM_IMG): $(SYSTEM_OUT) | $(BUILD)
	cp -f $(SYSTEM_OUT) $@

# 独立 data 分区镜像：默认 F2FS，可选 ext4。
# 每次 make 都做一次校验（只读几十字节，命中就立刻返回，不会改动文件），
# 因为 DATA_FS/DATA_SIZE 是命令行变量，用戳文件容易和实际内容脱节。
# 复用条件是「容量对得上，而且文件系统类型也对得上」，靠 superblock magic 判断：
# F2FS 在分区偏移 1024 是 10 20 f5 f2，ext4 在偏移 1080 是 53 ef。
ifeq ($(DATA_SIZE),0)
$(DATA_IMG): FORCE | $(BUILD)
	@rm -f $@
else
$(DATA_IMG): FORCE | $(BUILD)
	@want=$$(numfmt --from=iec $(DATA_SIZE)); ok=0; \
	 if [ -f $@ ] && [ "$$(stat -c %s $@)" = "$$want" ]; then \
	   if [ "$(DATA_FS)" = "ext4" ]; then \
	     [ "$$(dd if=$@ bs=1 skip=1080 count=2 status=none | od -An -tx1 | tr -d ' \n')" = "53ef" ] && ok=1 || true; \
	   else \
	     [ "$$(dd if=$@ bs=1 skip=1024 count=4 status=none | od -An -tx1 | tr -d ' \n')" = "1020f5f2" ] && ok=1 || true; \
	   fi; \
	 fi; \
	 if [ "$$ok" = "1" ]; then \
	   echo "[data] 复用已有 $@（$(DATA_FS)，$(DATA_SIZE)）"; \
	 else \
	   echo "[data] 创建 $@（$(DATA_FS)，$(DATA_SIZE)）"; \
	   rm -f $@; truncate -s $(DATA_SIZE) $@; \
	   if [ "$(DATA_FS)" = "ext4" ]; then \
	     mkfs.ext4 -q -F -L userdata $@; \
	   else \
	     mkfs.f2fs -q -f -l userdata $@ >/dev/null; \
	   fi; \
	 fi
endif

$(DISK_OUT): $(EFI_OUT) $(SYSTEM_IMG) $(DATA_IMG) $(ROOT)/scripts/mkdisk.sh | $(OUT)
	$(ROOT)/scripts/mkdisk.sh $(EFI_OUT) $(SYSTEM_IMG) $(DATA_ARG) $@

clean:
	@if [ -d $(BUILD) ]; then find $(BUILD) -type d -exec chmod u+w {} +; rm -rf $(BUILD); fi

distclean: clean
	rm -rf $(OUT)

# 让依赖它的目标每次都跑一遍自己的校验逻辑（本身不产生副作用）。
FORCE:

# 在 QEMU 里启动整盘镜像做冒烟测试：复制一份盘、把 grub 默认项切到串口调试项，
# 串口日志写到 $(BUILD)/qemu-serial.log。out/disk.img 本身不会被改动。
qemu: $(DISK_OUT)
	QEMU=$(QEMU) QEMU_CPU=$(QEMU_CPU) QEMU_EXTEND=$(QEMU_EXTEND) \
		$(ROOT)/scripts/test-qemu.sh $(DISK_OUT) $(BUILD) $(QEMU_TIMEOUT) 3 $(QEMU_EXTEND)
