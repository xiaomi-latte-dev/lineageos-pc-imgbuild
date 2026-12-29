# LineageOS PC 整盘镜像构建

把官方 LineageOS PC 的 ISO 重新组装成可以直接 `dd` 到硬盘或 U 盘的整盘镜像。
相比 ISO 的「安装到分区 + system.img 文件」模式，这里改成 **ESP 放安装目录 + 裸 EROFS 的 system 分区 + 独立 data 分区**，
由 patch 过的 `pc-init` 直接把分区挂成 `/system` 和 `/data`。

## 产物（`out/`）

| 文件 | 大小 | 内容 |
| --- | --- | --- |
| `efi.img` | 128 MiB | FAT32 ESP，卷标 `LINEAGE_PC`：原厂 shim/grub/mmx64 + MOK 证书 + `/lineage` 安装目录 + `/boot/grub/grub.cfg` |
| `system.img` | 2.6 GiB | 原厂 EROFS 系统镜像，逐字节复制，未改动 |
| `disk.img` | 约 2.7 GiB | GPT 整盘：EFI + system 两个分区，可直接写入磁盘；data 分区由首次启动在盘尾空闲处现建 |

中间产物都在 `build/`，可复用：ISO 只在时间戳变化时重新提取（省掉 2.8G 解压），
`build/system.img` 命中就直接用（`build/data.img` 只在 `DATA_SIZE` 不为 0 时才存在）。

## 依赖

- 必需：`xorriso` `sgdisk` `mkfs.f2fs` `mkfs.ext4` `mtools`（mcopy/mmd/mdir）`objdump` `cpio` `gzip` `awk` `dd`
- `pc-init` 编译器：Android NDK（默认 `/opt/android-ndk`），或 docker + `debian:trixie`（`PCINIT=glibc`），或本机 gcc（`PCINIT=host`）
- 冒烟测试可选：`qemu-system-x86_64` + OVMF（`/usr/share/edk2/x64/OVMF_*.4m.fd`）
- **全程不需要 root，也不需要 loop 设备**：分区表用 `sgdisk` 写、分区内容用 `dd` 按偏移写入、FAT 用 mtools 操作

## 用法

```sh
make                          # 默认：不预置 data 分区，首次启动用盘尾空闲空间现建（F2FS）
make DATA_SIZE=256M           # 预置一个 256 MiB 的 data 占位分区，首次启动放大到整盘可用空间
make DATA_SIZE=4G DATA_FS=ext4 ESP_SIZE=512M
make qemu QEMU_EXTEND=9G      # 冒烟测试时把测试盘扩到 9G，给现建 data 留出盘尾空间
make PCINIT=glibc             # 用容器里的 Debian glibc 编 pc-init（需要 docker 与网络）
make                          # 增量重建；只改 grub.cfg 时只会重做 ESP 与 disk.img
make qemu                     # QEMU 冒烟测试（不改动 out/disk.img）
make clean                    # 删 build/
make distclean                # 删 build/ 与 out/
```

ISO 路径默认是仓库根目录的 `lineageos-pc-latest.iso`，可用 `make ISO=/path/to.iso` 覆盖。

## 磁盘布局

| 分区 | GPT 名 | 类型 | 大小 | 内容 |
| --- | --- | --- | --- | --- |
| 1 | `EFI` | `ef00` | 128 MiB | FAT32 ESP，同 `out/efi.img` |
| 2 | `system` | `8300` | 2.6 GiB | 裸 EROFS（`out/system.img`） |
| 3 | `userdata` | `8300` | 首次启动时定 | 默认不预置：pc-init 在盘尾最大空闲块上现建并格式化（F2FS）。`DATA_SIZE` 非 0 时预置成那么大的占位分区，首启再放大 |

`scripts/grub.cfg` 里的 `pc.system=2` 是**分区序号**，改布局时要同步改；`pc.data=auto` 表示 data 分区现找现建。

## 启动链路

```
UEFI → shim(BOOTX64.EFI) → grubx64.efi（内嵌配置：search --file /lineage/install-live.id 定位 ESP）
     → /boot/grub/grub.cfg → kernel + initrd(/lineage/*)
     → initrd 的 /init（#!/pc-init）→ pc-init → chroot /android → exec /system/bin/init
```

`pc-init` 的工作：在块设备里找带 `/lineage/install-live.id` 的安装目录 → 找到 system/data 分区 →
把 EROFS 挂到 `/android/system`、把 data 分区挂到 `/android/data` → 挂 metadata/misc → 交棒给 Android init。

### data 分区：`pc.data=auto`

`pc.data=auto` 时 pc-init 在安装目录所在的磁盘上自己安排 data，所以 `disk.img` 不用带 data 分区，
镜像从 4.8 GiB 降到 2.7 GiB（刷 U 盘少写 2 GiB）：

1. 找 `userdata`（GPT 名）或第 3 号分区，找到了就用它；
2. 没找到就把备份 GPT 挪到整盘末尾（`sgdisk --move-second-header`），取盘尾最大空闲块，
   空闲不足 2 GiB 就报错退出（不会动分区表）；
3. 用 `sgdisk --new` 建 `8300` 类型、名为 `userdata` 的分区，再 `sgdisk --verify` 校验分区表；
4. 用 `BLKPG_ADD_PARTITION` ioctl 让运行中的内核看见新分区（`blockdev --rereadpt` 在 ESP 已挂载时会 EBUSY）；
5. 空分区直接 `make_f2fs` 格式化；已有文件系统且只是被放大，则 `resize.f2fs`/`resize2fs` 放大，不动数据；
6. 以后每次启动都只是「找到了就用」，不会重复建、也不会重新格式化。

分区设备节点按内核命名规则拼：`vda1`、`sda2`，但 `mmcblk0p3`、`nvme0n1p3` 这种名字以数字结尾的要加 `p`。
分区已经存在但里面还是空的（头 4 KiB 全零）时，照样按首次建分区那样格式化，不会因为「分区存在」就跳过。

只有收到「恢复出厂设置」请求（`misc.img` 里的 bootloader message `--wipe_data`/`--wipe_ab`）时才会重建 data；
重建沿用原分区类型（已经是 ext4 的仍用 ext4，F2FS 或空分区则用 F2FS）。

## pc-init 的改动（相对上游 `lineage-24.0`）

源码在 `src/pc_init.c`，上游是 `mateusseiboth/android_device_pc_x86_64` 的 `initrd/pc_init.c`。

1. 新增 cmdline 参数 `pc.system=`、`pc.data=`（放进 `struct options`，`OPTIONS[]` 注册 setter）。
2. 新增 `find_partition()` 三种定位方式（`find_partition` 派发）：
   - 以 `/` 开头 → 直接当设备路径；
   - 纯数字 → `find_partition_by_number()`，按 `/sys/class/block/<dev>/partition` 序号匹配（同时试 `%s%d` 与 `%sp%d`，覆盖 `vda1` 和 `mmcblk0p1`）；
   - 其它 → `find_partition_by_label()`，按 `/sys/class/block/*/uevent` 里的 `PARTNAME=` 匹配 GPT 卷名。
3. `find_system()` / `find_data()` 命中分区时 `*_kind = "part"`，`mount_kind()` 对 `"part"` 直接用设备路径。
4. 新增 `mount_part()`，依次尝试 `erofs` / `f2fs` / `ext4` 挂载（所以 system 分区也能是 ext4）。
5. 新增 `format_partition()` / `format_data_partition()`（恢复出厂、`pc.data=auto` 首建分区时用）：读分区块头，偏移 1080 是 `53 ef` 就当 ext4，否则按 F2FS；然后 bind mount `/dev` 进 `/android`，
   `fork` + `chroot(/android)` 后执行 `/system/bin/make_f2fs -f <dev>` 或 `/system/bin/mke2fs -t ext4 -F <dev>`。
6. `mount_source()` 先读写挂载再退到只读（首次启动要往 ESP 写 `misc.img`、`metadata.img`）。
7. `mount_data()`：指定了 `pc.data` 分区时不再走原厂的 persist 镜像逻辑。
8. `print_cmdline` / `halt_with` 的输出补上 system、data。
9. 新增 `pc.data=auto`：见上面「data 分区」一节，包含 `scan_partitions()`、`auto_setup_data()`、`tell_kernel_partition()`（`BLKPG` ioctl）。
10. 新增 `exec_android()`：system.img 里的 `sgdisk`/`make_f2fs`/`resize.f2fs` 都是动态链接，program interpreter 是
    `/system/bin/linker64` —— 而它是指向 `/apex/com.android.runtime/bin/linker64` 的符号链接，`/apex` 要等 apexd 起来才挂得上。
    所以在 pc-init 阶段直接 `execv()` 会 `ENOENT`；改为用第一阶段 init 的 `/system/bin/bootstrap/linker64` 显式加载
    （`LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64`）。
11. `scan_partitions()` / `partition_node()` 认得 `mmcblk0p1`、`nvme0n1p1` 这类 `pN` 命名；`partition_is_blank()`
    在复用已有分区前先看它是不是空的，空的就补一次格式化（真机上第一次建 data 失败，就是这两处引起的）。

## pc-init 的工具链

`pc-init` 是 pid 1，二进制一旦用到 CPU 不支持的指令就是 `invalid opcode` + init 被杀 + kernel panic。`scripts/check-baseline.sh` 会扫出非 ifunc 变体函数里的 AVX 指令，命中就让构建失败。

| `PCINIT=` | 编译器 | 指令集基线 | 说明 |
| --- | --- | --- | --- |
| `ndk`（默认） | `/opt/android-ndk` clang | SSSE3/SSE4.2 | 无 AVX，不需要网络 |
| `glibc` | docker `debian:trixie` gcc | SSE2 | 真 x86-64 基线，需要 docker + 网络 |
| `host` | 本机 gcc | 宿主的 libc.a 决定 | 优化版发行版（CachyOS 等）的 libc.a 带 AVX，会被基线检查拦下 |

实测结论：**只解决 pc-init 的指令集不够**。Android 用户态自身（`/system/bin/linker64`、`pc-prepare` 等）就用了 SSE4.1/SSE4.2（`pinsrq`、`pextrq`、`palignr`），所以在 QEMU 默认的 `qemu64` CPU 上，即使用 `PCINIT=glibc` 也会在交棒给 `/system/bin/init` 后 `invalid opcode` panic。QEMU 里请用 `-cpu max`（`make qemu` 已是默认）；真机只要是 Nehalem 之后的 CPU 都没问题。

## 为什么 ESP 给 128 MiB

除了内核（约 19 MiB）和 initrd（约 20 MiB），`pc-init` 首次启动会在安装目录里创建：

- `misc.img`：bootloader message 分区，1 MiB；
- `metadata.img`：由 initrd 里的 `/persist/metadata.pcx` 模板展开，**目标 64 MiB**。

合计约 104 MiB（39 MiB 内核+initrd + 3.5 MiB shim/grub + 64 MiB metadata + 1 MiB misc + FAT 表），128 MiB 留出约 18 MiB 余量（QEMU 实测：首次启动后占用 104 MiB、剩 18 MiB）。
64 MiB 的 ESP 装完这些几乎没剩空间，`metadata.img` 创建会 `No space left on device`，pc-init 只能退回 RAM 里的 tmpfs metadata（`/metadata is in RAM on this boot`）。可用 `ESP_SIZE` 调整，改了会自动重建 `efi.img`。

## 冒烟测试

```sh
make qemu                    # 默认超时 900 秒，CPU 模型 max
make qemu QEMU_TIMEOUT=1800 QEMU_CPU=max
```

做法：把 `out/disk.img` 稀疏复制成 `build/test-disk.img`，从 ESP 里取出 `grub.cfg`，把默认菜单项改成串口调试项（`console=ttyS0,115200`，loglevel=7），写回分区，再用 OVMF + virtio 盘启动；串口日志落在 `build/qemu-serial.log`。

成功的标志：

```
pc-init: install folder lineage on /dev/vda1
pc-init: created /mnt/src/lineage/metadata.img
pc-init: pc.data=auto: made a 6403 MiB data partition /dev/vda3
pc-init: system /dev/vda2 (part), data /dev/vda3 (part), metadata lineage/metadata.img (img), 0 add-ons; starting Android
```

之后 `apexd` 开始把 `/system/apex/*.capex` 解压到 `/data/apex/decompressed/`（首次启动很慢，TCG 下要十几分钟，每个 5–30 秒），再往下是 `servicemanager`、zygote。

SD 卡（`mmcblk`）路径也实测过：q35 不支持 `if=sd`，用 `-device sdhci-pci -drive if=none,id=sd0,file=<disk>,format=raw -device sd-card,drive=sd0` 挂上去，
把测试盘 `truncate` 到 9 GB 模拟富余的 U 盘，日志里能看到 `pc.data=auto: /dev/mmcblk0p3 formatted`、
`made a 6403 MiB data partition /dev/mmcblk0p3`，然后 `system /dev/mmcblk0p2 (part), data /dev/mmcblk0p3 (part)` 正常进 Android。

## 已知限制

- 首次启动慢：apexd 要把所有 capex 解压到 data 分区，纯 TCG 模拟下十几分钟起步。
- `disk.img` 是表观约 2.7 GiB 的稀疏文件，`cp` 到别处请用 `--sparse=always`，写盘用 `dd` 或 `balenaEtcher` 之类。
- `pc.data=auto` 会改写安装盘的 GPT。写之前会校验 LBA1 的 `EFI PART`（MBR 盘直接拒绝）、写完 `sgdisk --verify` 必须通过，
  失败就报错退出、不继续启动；但只要动分区表就存在断电风险，内置盘上请先备份。不想让它动分区表就用 `DATA_SIZE=2G` 之类的预置布局。
- 恢复出厂与首建 data 的格式化都依赖 system.img 里的 `make_f2fs`/`mke2fs`（经 bootstrap 链接器在 `/android` 里执行）：system 分区本身坏掉时，这两件事也做不成。
- ESP 里的 `misc.img`、`metadata.img` 是首次启动写进去的，重新刷 `efi.img` 会连带把它们清掉（等于恢复出厂）。
- system 分区未做 dm-verity/AVB 签名处理，沿用原厂 EROFS 内容，`androidboot.selinux=permissive` 便于调试。
