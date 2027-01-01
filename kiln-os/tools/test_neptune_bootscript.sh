#!/bin/bash
# Laptop test of the Neptune 4 Max's boot script (buildroot/board/
# neptune4max/boot.cmd) in U-Boot itself: the QEMU build of Kiln's U-Boot
# (uboot/build.sh's bootloader/test/u-boot-qemu.bin, the same boot script
# features as the printer's) runs boot.scr from a small disk whose p1 has
# neptune/bootstate.txt and whose p2 has a stand-in recovery (files that
# load but aren't a kernel: booti refuses them and the script goes on).
# No kernel, no image build: each case is one U-Boot start of a few
# seconds, then what the script said on the console and the boot state it
# saved on p1 are compared. The cases: a normal boot counts, BOOTLIMIT
# failed boots end in the recovery and stay there, the recovery on request
# (BOOTCOUNT=99, neptune-boot-recovery) is started once and the saved count
# is 0, a TRY waits for the boot after it, and the boot script of
# v1.3.0-rc4 (before "on request") starts the recovery for 99 too and
# leaves the count for the recovery to reset.
#
#   tools/test_neptune_bootscript.sh [U-BOOT-QEMU.BIN [MKIMAGE]]
# Defaults: buildroot/output-neptune4max-image/out/bootloader/test/
# u-boot-qemu.bin and buildroot/output-neptune4max/host/bin/mkimage (or
# mkimage on PATH). Without them, qemu-system-aarch64 or mtools: exit 2
# ("needs"), nothing tested. Runs as a normal user.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
BR=$HERE/buildroot
UBOOT=${1:-${N4M_UBOOT_QEMU:-$BR/output-neptune4max-image/out/bootloader/test/u-boot-qemu.bin}}
MKIMAGE=${2:-${N4M_MKIMAGE:-$BR/output-neptune4max/host/bin/mkimage}}
[ -x "$MKIMAGE" ] || MKIMAGE=$(command -v mkimage || true)
need() { echo "test_neptune_bootscript: needs $*"; exit 2; }
[ -f "$UBOOT" ] || need "U-Boot's QEMU build ($UBOOT; uboot/build.sh)"
[ -n "$MKIMAGE" ] && [ -x "$MKIMAGE" ] || need "mkimage"
for c in qemu-system-aarch64 mkfs.vfat mcopy mtype sfdisk git; do
	command -v $c > /dev/null || need "$c"
done
# -nic none: no default network card. U-Boot needs none, and without it
# QEMU would load efi-virtio.rom, which a host without ipxe-qemu lacks
# (the builder image: "failed to find romfile").
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0 FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }
check() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# The disk: GPT, p1 FAT 16 MiB at 1 MiB, p2 FAT 16 MiB (no slots: p3 and
# p4 are missing, so a slot "could not be loaded" and the script goes on)
P1=$T/disk.img@@1M P2=$T/disk.img@@17M
mkdisk() {	# BOOT.CMD
	rm -f "$T/disk.img"; truncate -s 40M "$T/disk.img"
	printf 'label: gpt\nstart=2048, size=32768, type=uefi\nstart=34816, size=32768, type=uefi\n' |
		sfdisk -q "$T/disk.img" || return 1
	# (mkfs.vfat warns that the file is larger than the file system)
	mkfs.vfat -n NEPTUNE --offset 2048 "$T/disk.img" 16384 > /dev/null 2>&1 || return 1
	mkfs.vfat -n RECOVERY --offset 34816 "$T/disk.img" 16384 > /dev/null 2>&1 || return 1
	"$MKIMAGE" -C none -A arm64 -T script -d "$1" "$T/boot.scr" > /dev/null || return 1
	mmd -i "$P1" ::/neptune
	mcopy -i "$P1" "$T/boot.scr" ::/boot.scr
	printf 'BOARD=qemu\nBOOTLIMIT=3\n' > "$T/neptune.conf"
	mcopy -i "$P1" "$T/neptune.conf" ::/neptune/neptune.conf
	head -c 4096 /dev/urandom > "$T/notakernel"
	mcopy -i "$P2" "$T/notakernel" ::/Image
	mcopy -i "$P2" "$T/notakernel" ::/uInitrd
}
# boot STATE-TEXT: one U-Boot start with that neptune/bootstate.txt; the
# console in $T/serial.log, the state it saved in $T/state
boot() {
	printf '%b' "$1" > "$T/bootstate.txt"
	mcopy -o -i "$P1" "$T/bootstate.txt" ::/neptune/bootstate.txt
	: > "$T/serial.log"
	timeout 60 qemu-system-aarch64 -M virt -cpu cortex-a53 -m 256 -bios "$UBOOT" \
		-drive if=none,file="$T/disk.img",format=raw,id=d -device virtio-blk-device,drive=d \
		-nic none -display none -monitor none -serial "file:$T/serial.log" 2> /dev/null &
	local q=$! i=0
	while [ $i -lt 50 ]; do
		grep -aq "Neptune: nothing bootable" "$T/serial.log" && break
		sleep 1; i=$((i + 1))
	done
	kill $q 2> /dev/null; wait $q 2> /dev/null
	mtype -i "$P1" ::/neptune/bootstate.txt 2> /dev/null | tr -d '\r' | sort | tr '\n' ' ' > "$T/state"
	grep -aq "Neptune: nothing bootable" "$T/serial.log"
}
said() { grep -aqF -- "$1" "$T/serial.log"; }
state() { [ "$(cat "$T/state")" = "$1" ]; }
show() { echo "  state: $(cat "$T/state")"; grep -a "Neptune:" "$T/serial.log" | sed 's/^/  /'; }

echo "== this tree's boot.cmd"
mkdisk "$BR/board/neptune4max/boot.cmd" || { echo "test_neptune_bootscript: can't make the disk"; exit 1; }
check "a normal boot: the script runs to its end" boot 'BOOTCOUNT=0\nSLOT=a\n'
check "a normal boot: slot a, counted (BOOTCOUNT=1)" state "BOOTCOUNT=1 SLOT=a "
check "a normal boot: slot a is the one started" said "Neptune: booting slot a ("
boot 'BOOTCOUNT=3\nSLOT=b\n'
check "BOOTLIMIT failed boots: the recovery" said "4 boots without confirmation (limit 3): recovery"
check "BOOTLIMIT failed boots: the count stays above the limit" state "BOOTCOUNT=4 SLOT=b "
boot 'BOOTCOUNT=4\nSLOT=b\n'
check "the recovery again at the next boot (a real fallback stays)" said "4 boots without confirmation (limit 3): recovery"
check "the count is not raised further" state "BOOTCOUNT=4 SLOT=b "
boot 'BOOTCOUNT=99\nSLOT=b\n'
check "on request (BOOTCOUNT=99): the recovery, once" said "the recovery on request, once (the next boot is slot b again)"
check "on request: the count is saved as 0 before the recovery is loaded" state "BOOTCOUNT=0 SLOT=b "
check "on request: not a fallback" bash -c "! grep -aq 'boots without confirmation' '$T/serial.log'"
check "on request: without a recovery that starts, the slot instead" said "no recovery to start, slot b instead"
show
boot "$(tr ' ' '\n' < "$T/state")\n"
check "the boot after it: slot b, a normal boot" state "BOOTCOUNT=1 SLOT=b "
check "the boot after it: no recovery on request" bash -c "! grep -aq 'on request' '$T/serial.log'"
boot 'BOOTCOUNT=99\nSLOT=b\nTRY=a\n'
check "on request with a TRY waiting: the recovery, the TRY kept" state "BOOTCOUNT=0 SLOT=b TRY=a "
boot "$(tr ' ' '\n' < "$T/state")\n"
check "the boot after it tries slot a once" said "trying slot a once"
boot 'BOOTCOUNT=1\nSLOT=b\nTRY=a\n'
check "a TRY that did not confirm: back to the slot (as before)" said "slot a did not confirm its boot, back to slot b"

echo "== v1.3.0-rc4's boot.cmd (a printer whose p1 was not written since)"
if git -C "$HERE" cat-file -e v1.3.0-rc4:buildroot/board/neptune4max/boot.cmd 2> /dev/null; then
	git -C "$HERE" show v1.3.0-rc4:buildroot/board/neptune4max/boot.cmd > "$T/old.cmd"
	mkdisk "$T/old.cmd"
	boot 'BOOTCOUNT=99\nSLOT=b\n'
	check "old script, BOOTCOUNT=99: the recovery" said "99 boots without confirmation (limit 3): recovery"
	check "old script: the count is left at 99 (the recovery resets it, S01neptune)" state "BOOTCOUNT=99 SLOT=b "
	check "old script: the recovery is told neptune.bootcount=99" bash -c \
		"strings '$T/old.cmd' | grep -q 'neptune.bootcount=\${BOOTCOUNT}'"
	show
else
	echo "skipped: no tag v1.3.0-rc4 in this clone"
fi

echo "=== result: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
