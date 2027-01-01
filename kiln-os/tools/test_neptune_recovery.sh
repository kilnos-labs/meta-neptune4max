#!/bin/sh
# Laptop test of the Neptune 4 Max's recovery handling
# (docs/neptune4max/updates.md, "The recovery"), without a printer or an
# image:
#   1. /usr/libexec/neptune/fat-swap on real FAT16 and FAT32 file systems
#      (mkfs.vfat, read back with mtools, checked with fsck.fat);
#   2. neptune-recovery-update: the recovery a system image carries, put
#      on the recovery partition. The partition is a real FAT image file
#      and the change-over is the real fat-swap; mount and umount are fakes
#      that unpack the image into a folder with mtools and pack what
#      changed back, and can spoil one file of one mount (a read that
#      differs). Moonraker (wget), neptune-bootstate and sleep are fakes;
#   3. board/neptune4max/boot-recovery (neptune-boot-recovery, the device
#      mode's hook): every refusal, the boot state it sets, the reboot;
#   4. S68ad5x-update-agent's device mode: Moonraker's "boot-recovery"
#      request handed to that hook, its answers;
#   5. the recovery's side: S01neptune's "why this recovery runs" (and the
#      boot count it resets when it was asked for), neptune-boot-main and
#      the banner, with fake block devices (folders), blockdev, mount,
#      reboot.
# AD5X_TEST_BB_ROOT=ROOT: the printer's scripts run under a Neptune image
# root's BusyBox ash through qemu-aarch64-static
# (buildroot/output-neptune4max/target), as tools/test_neptune_os_update.sh
# does. (A computer's own BusyBox won't do: built "standalone", its shell
# runs its own wget and sleep instead of the fakes.)
# Needs mkfs.vfat, fsck.fat, mtools and python3; not root.
# usage: sh tools/test_neptune_recovery.sh
set -u
LC_ALL=C
export LC_ALL
HERE=$(cd "$(dirname "$0")/.." && pwd)
SYS=$HERE/buildroot/package/neptune4max-system/rootfs
REC=$HERE/buildroot/package/neptune4max-recovery
BOARD=$HERE/buildroot/board/neptune4max
PKG=$HERE/buildroot/package/kiln-system
FATSWAP=$SYS/usr/libexec/neptune/fat-swap
RU=$SYS/usr/bin/neptune-recovery-update
BR=$BOARD/boot-recovery
S68=$PKG/init.d/S68ad5x-update-agent
SH="sh"
PATH=$PATH:/usr/sbin:/sbin
for c in mkfs.vfat fsck.fat mcopy mdir mtype mdel mmd mrd python3; do
	command -v $c > /dev/null || { echo "test_neptune_recovery: needs $c"; exit 2; }
done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fails=0
T_NAME=setup
fail() { echo "FAIL $T_NAME: $*"; fails=$((fails + 1)); return 1; }
export T

mkdir -p "$T/bin" "$T/lib" "$T/src/dtb" "$T/old/dtb"
# (its /run/neptune is a folder here: neptune.conf's copy is read from it)
sed "s|^NEPTUNE_RUN=.*|NEPTUNE_RUN=$T/nrun|" "$SYS/usr/lib/neptune/common.sh" > "$T/lib/common.sh"
DTB=n4plus-n4max-v1.1-2.0.dtb

# kernel FILE SEED KB: a stand-in with an arm64 Image's magic at byte 56
kernel() {
	{ head -c 56 /dev/zero; printf 'ARM\144'; echo "$2"; head -c "$(($3 * 1024))" /dev/urandom; } > "$1"
}
initrd() { { printf '\047\005\031\126'; echo "$2"; head -c "$(($3 * 1024))" /dev/urandom; } > "$1"; }
dtb() { { printf '\320\015\376\355'; echo "$2"; } > "$1"; }
# The recovery the image carries (v2) and the one before it (v1)
kernel "$T/src/Image" new 900; initrd "$T/src/uInitrd" new 300
dtb "$T/src/dtb/$DTB" new; echo "VERSION=v2.0.0" > "$T/src/neptune-release"
(cd "$T/src" && sha256sum Image uInitrd neptune-release dtb/*.dtb > SHA256SUMS)
kernel "$T/old/Image" old 800; initrd "$T/old/uInitrd" old 250
dtb "$T/old/dtb/$DTB" old; echo "VERSION=v1.0.0" > "$T/old/neptune-release"

# fat IMAGE [16|32] [DIR]: a 64 MiB FAT file system, with DIR's recovery
fat() {
	rm -f "$1"; truncate -s 64M "$1"
	mkfs.vfat -F "${2:-16}" -n RECOVERY -i 4e505432 "$1" > /dev/null || return 1
	[ -z "${3:-}" ] && return 0
	mcopy -i "$1" "$3/Image" "$3/uInitrd" "$3/neptune-release" ::/ &&
		mcopy -s -i "$1" "$3/dtb" ::/
}
# on IMAGE NAME: sha256 of that file on the image ("-" when not there)
on() { mtype -i "$1" "::/$2" 2> /dev/null | sha256sum | cut -d' ' -f1; }
of() { sha256sum < "$1" | cut -d' ' -f1; }
# holds IMAGE DIR: the image's recovery is DIR's, file by file
holds() {
	local f
	for f in Image uInitrd neptune-release "dtb/$DTB"; do
		[ "$(on "$1" "$f")" = "$(of "$2/$f")" ] || { echo "$f differs"; return 1; }
	done
}
no_new() { ! mdir -b -i "$1" ::/ 2> /dev/null | grep -qi kilnnew; }
clean() { fsck.fat -n "$1" > "$T/fsck.out" 2>&1; }
sum() { sha256sum < "$1" | cut -d' ' -f1; }

if [ -n "${AD5X_TEST_BB_ROOT:-}" ]; then
	printf '#!/bin/sh\nexec qemu-aarch64-static -L "%s" "%s/bin/busybox" sh "$@"\n' \
		"$AD5X_TEST_BB_ROOT" "$AD5X_TEST_BB_ROOT" > "$T/bbsh"
	chmod +x "$T/bbsh"
	SH=$T/bbsh
	echo "under BusyBox ash ($AD5X_TEST_BB_ROOT)"
fi

# --- fakes
# Moonraker: klippy_state from $T/klippy, the print state from $T/print
cat > "$T/bin/wget" << 'EOF'
#!/bin/sh
for a; do url=$a; done
[ -f "$T/klippy" ] || exit 1
case $url in
*server/info*) printf '{"result": {"klippy_state": "%s"}}\n' "$(cat "$T/klippy")" ;;
*print_stats*) printf '{"result": {"status": {"print_stats": {"state": "%s"}}}}\n' "$(cat "$T/print")" ;;
esac
EOF
# neptune-bootstate: show prints $T/bootstate; anything else is recorded
cat > "$T/bin/neptune-bootstate" << 'EOF'
#!/bin/sh
if [ "$1" = show ]; then cat "$T/bootstate"; exit; fi
echo "neptune-bootstate $*" >> "$T/calls"
[ ! -f "$T/bootstate-fails" ]
EOF
# sleep: no waiting; $T/after-sleep (a boot state) takes effect at the first
cat > "$T/bin/sleep" << 'EOF'
#!/bin/sh
echo "sleep $*" >> "$T/calls"
[ -e "$T/run/recovery-update.lock" ] && echo "locked while waiting" >> "$T/calls"
[ -f "$T/after-sleep" ] && mv "$T/after-sleep" "$T/bootstate"
exit 0
EOF
for c in sync chown start-stop-daemon; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
printf '#!/bin/sh\necho reboot >> "%s/calls"\nexit 0\n' "$T" > "$T/bin/reboot"
# mount -t vfat -o OPTS IMAGE DIR: the image unpacked into DIR (mtools);
# $T/fault "N FILE": the Nth mount of a run reads FILE differently
cat > "$T/bin/fake-mount" << 'EOF'
#!/bin/sh
[ "$1 $2 $3" = "-t vfat -o" ] && [ $# = 6 ] || { echo "mount: $*" >&2; exit 1; }
opts=$4 img=$5 dir=$6
mdir -i "$img" ::/ > /dev/null 2>&1 || exit 1
find "$dir" -mindepth 1 -delete 2> /dev/null
mcopy -s -n -i "$img" '::/*' "$dir/" > /dev/null 2>&1
case $opts in rw*) mode=rw ;; *) mode=ro ;; esac
echo "$mode $img" > "$T/mounted"
echo "mount $mode" >> "$T/calls"
(cd "$dir" && find . -mindepth 1 | sort) > "$T/mounted.list"
(cd "$dir" && find . -type f -exec sha256sum {} + | sort -k 2) > "$T/mounted.sums"
n=$(($(cat "$T/mount-count" 2> /dev/null || echo 0) + 1))
echo $n > "$T/mount-count"
if [ -f "$T/fault" ]; then
	read -r at file < "$T/fault"
	[ "$at" = "$n" ] && [ -f "$dir/$file" ] && echo spoiled >> "$dir/$file"
fi
exit 0
EOF
# umount DIR: what changed in DIR packed back into the image (rw only)
cat > "$T/bin/fake-umount" << 'EOF'
#!/bin/sh
dir=$1
[ -f "$T/mounted" ] || exit 1
read -r mode img < "$T/mounted"
rm -f "$T/mounted"
if [ "$mode" = rw ]; then
	(cd "$dir" && find . -mindepth 1 | sort) > "$T/now.list"
	(cd "$dir" && find . -type f -exec sha256sum {} + | sort -k 2) > "$T/now.sums"
	comm -23 "$T/mounted.list" "$T/now.list" | sort -r | while read -r p; do
		mdel -i "$img" "::/${p#./}" 2> /dev/null || mrd -i "$img" "::/${p#./}"
	done
	comm -13 "$T/mounted.list" "$T/now.list" | while read -r p; do
		[ -d "$dir/$p" ] && mmd -i "$img" "::/${p#./}"
	done
	comm -13 "$T/mounted.sums" "$T/now.sums" | while read -r _ p; do
		mcopy -o -n -i "$img" "$dir/$p" "::/${p#./}" || echo "pack $p failed" >> "$T/calls"
	done
fi
find "$dir" -mindepth 1 -delete
exit 0
EOF
# fat-swap that is cut short: "before" the write, or right "after" it (the
# script that called it is killed, as by a power cut)
cat > "$T/bin/cut-swap" << EOF
#!/bin/sh
[ "\$(cat "$T/cut")" = after ] && python3 "$FATSWAP" "\$@"
kill -9 \$PPID
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

# ru ARGS: neptune-recovery-update on $T/p2.img
ru() {
	rm -f "$T/mount-count"
	NEPTUNE_LIB=$T/lib NEPTUNE_FAT_SWAP=${SWAP:-$T/bin/fat-swap} \
		NEPTUNE_RECOVERY_SRC=$T/src NEPTUNE_RECOVERY_PART=$T/p2.img \
		NEPTUNE_RECOVERY_RUN=$T/run NEPTUNE_RECOVERY_STATE=$T/state \
		NEPTUNE_RECOVERY_WAIT=${WAIT:-20} KILN_DATA=$T/data \
		KILN_MOUNT=$T/bin/fake-mount KILN_UMOUNT=$T/bin/fake-umount \
		KILN_DROP_CACHES=$T/drop-caches \
		"$SH" "$RU" "$@" > "$T/out" 2>&1
}
printf '#!/bin/sh\nexec python3 "%s" "$@"\n' "$FATSWAP" > "$T/bin/fat-swap"
chmod +x "$T/bin/fat-swap"
setup() {
	rm -rf "$T/run" "$T/nrun" "$T/state" "$T/data" "$T/calls" "$T/fault" "$T/mounted" \
		"$T/after-sleep" "$T/bootstate-fails" "$T/cut"
	mkdir -p "$T/data/ad5x"
	: > "$T/calls"
	echo ready > "$T/klippy"; echo standby > "$T/print"
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=0\nRUNNING=b\n' > "$T/bootstate"
	SWAP= WAIT=
	fat "$T/p2.img" 16 "$T/old" || fail "can't make the FAT image"
}
out() { cat "$T/out"; }
logged() { grep -q -- "$1" "$T/state/recovery-update.log" 2> /dev/null; }

# ---------------------------------------------------------------- fat-swap
swap_on() {	# FAT TYPE
	local t=$1 rc=0
	fat "$T/s.img" "$t" "$T/old"
	cp "$T/src/Image" "$T/KILNNEW.IMG"; cp "$T/src/uInitrd" "$T/KILNNEW.RD"
	cp "$T/src/neptune-release" "$T/KILNNEW.REL"
	rm -rf "$T/KILNNEW.DTB"; cp -r "$T/src/dtb" "$T/KILNNEW.DTB"
	mcopy -i "$T/s.img" "$T/KILNNEW.IMG" "$T/KILNNEW.RD" "$T/KILNNEW.REL" ::/
	mcopy -s -i "$T/s.img" "$T/KILNNEW.DTB" ::/
	set -- Image KILNNEW.IMG uInitrd KILNNEW.RD neptune-release KILNNEW.REL dtb KILNNEW.DTB
	before=$(sum "$T/s.img")
	python3 "$FATSWAP" --check "$T/s.img" "$@" || fail "FAT$t --check: exit $?"
	[ "$(sum "$T/s.img")" = "$before" ] || fail "FAT$t --check wrote"
	python3 "$FATSWAP" "$T/s.img" "$@" || fail "FAT$t swap: exit $?"
	holds "$T/s.img" "$T/src" > /dev/null || fail "FAT$t: the names don't hold the new files"
	[ "$(on "$T/s.img" KILNNEW.IMG)" = "$(of "$T/old/Image")" ] &&
		[ "$(on "$T/s.img" KILNNEW.RD)" = "$(of "$T/old/uInitrd")" ] &&
		[ "$(on "$T/s.img" "KILNNEW.DTB/$DTB")" = "$(of "$T/old/dtb/$DTB")" ] ||
		fail "FAT$t: the other names don't hold the old files"
	clean "$T/s.img" || fail "FAT$t: fsck.fat after the swap: $(cat "$T/fsck.out")"
	# exactly one 512-byte sector differs
	cp "$T/s.img" "$T/s2.img"
	python3 "$FATSWAP" "$T/s2.img" "$@"
	n=$(cmp -l "$T/s.img" "$T/s2.img" | awk '{print int(($1 - 1) / 512)}' | sort -u | wc -l)
	[ "$n" = 1 ] || fail "FAT$t: a swap changed $n sectors, not 1"
	# the same call again puts everything back
	[ "$(sum "$T/s2.img")" = "$before" ] || fail "FAT$t: swapping back doesn't give the image as it was"
	python3 "$FATSWAP" "$T/s.img" Image NOPE.IMG > /dev/null 2>&1 || rc=$?
	[ $rc = 1 ] || fail "FAT$t: a missing name: exit $rc"
	rc=0; python3 "$FATSWAP" "$T/s.img" Image dtb > /dev/null 2>&1 || rc=$?
	[ $rc = 1 ] || fail "FAT$t: a file and a folder: exit $rc"
	rc=0; python3 "$FATSWAP" "$T/s.img" Image > /dev/null 2>&1 || rc=$?
	[ $rc = 2 ] || fail "FAT$t: wrong use: exit $rc"
}
test_fat_swap_fat16() { swap_on 16; }
test_fat_swap_fat32() { swap_on 32; }
test_fat_swap_two_sectors() {
	local rc=0 i
	fat "$T/s.img" 16 "$T/old"
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
		echo x > "$T/Filler-number-$i.txt"; mcopy -i "$T/s.img" "$T/Filler-number-$i.txt" ::/
	done
	cp "$T/src/Image" "$T/KILNNEW.IMG"; mcopy -i "$T/s.img" "$T/KILNNEW.IMG" ::/
	before=$(sum "$T/s.img")
	python3 "$FATSWAP" "$T/s.img" Image KILNNEW.IMG > "$T/out" 2>&1 || rc=$?
	[ $rc = 3 ] || fail "exit $rc, not 3: $(out)"
	[ "$(sum "$T/s.img")" = "$before" ] || fail "something was written"
}
test_fat_swap_not_fat() {
	local rc=0
	head -c 1048576 /dev/zero > "$T/s.img"
	python3 "$FATSWAP" "$T/s.img" Image KILNNEW.IMG > /dev/null 2>&1 || rc=$?
	[ $rc = 1 ] || fail "exit $rc"
}

# ------------------------------------------------ neptune-recovery-update
test_write_puts_the_new_recovery() {
	ru write || fail "exit $?: $(out)"
	holds "$T/p2.img" "$T/src" || fail "p2 doesn't hold the carried recovery"
	no_new "$T/p2.img" || fail "KILNNEW files left: $(mdir -b -i "$T/p2.img" ::/)"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
	logged "OK: recovery v2.0.0" || fail "not logged: $(cat "$T/state/recovery-update.log")"
	logged "recovery v1.0.0 -> v2.0.0" || fail "the versions are not logged"
	[ ! -e "$T/run/recovery-update.lock" ] || fail "lock left"
	[ ! -e "$T/mounted" ] || fail "left mounted"
	[ "$(grep -c '^mount rw' "$T/calls")" = 2 ] || fail "read-write mounts: $(grep -c '^mount rw' "$T/calls"), not 2"
}
test_same_recovery_nothing_written() {
	fat "$T/p2.img" 16 "$T/src"
	before=$(sum "$T/p2.img")
	ru write || fail "exit $?"
	[ "$(sum "$T/p2.img")" = "$before" ] || fail "the partition changed"
	! grep -q '^mount rw' "$T/calls" || fail "mounted read-write"
	[ ! -e "$T/state/recovery-update.log" ] || fail "logged: $(cat "$T/state/recovery-update.log")"
	ru check || fail "check: exit $?"
	ru status; out | grep -q "^partition: the same" || fail "status: $(out)"
}
# refused REASON: exit 3 with that reason, the partition as it was
refused() {
	local rc=0
	before=$(sum "$T/p2.img")
	ru write || rc=$?
	[ $rc = 3 ] || fail "exit $rc, not 3: $(out)"
	out | tail -n 1 | grep -q -- "$1" || fail "reason: $(out)"
	[ "$(sum "$T/p2.img")" = "$before" ] || fail "the partition changed"
	! grep -q '^mount rw' "$T/calls" || fail "mounted read-write"
}
test_refused_in_a_tried_slot() {
	printf 'SLOT=a\nTRY=b\nBOOTCOUNT=1\nRUNNING=b\n' > "$T/bootstate"
	refused "slot b is tried after an update and not confirmed yet"
}
test_refused_with_an_update_waiting() {
	printf 'SLOT=b\nTRY=a\nBOOTCOUNT=0\nRUNNING=b\n' > "$T/bootstate"
	refused "an update is waiting for a reboot (slot a)"
}
test_refused_before_confirmation() {
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=1\nRUNNING=b\n' > "$T/bootstate"
	refused "this start isn't confirmed yet"
}
test_refused_outside_a_slot() {
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=0\nRUNNING=unknown\n' > "$T/bootstate"
	refused "isn't running from slot A or B"
}
test_refused_while_printing() {
	echo printing > "$T/print"; refused "a print is running"
	echo paused > "$T/print"; refused "a print is running"
}
test_refused_without_moonraker() { rm "$T/klippy"; refused "no answer from Moonraker"; }
test_refused_while_klipper_starts() { echo startup > "$T/klippy"; refused "Klipper is starting"; }
test_written_with_klipper_in_error() {
	echo error > "$T/klippy"; echo printing > "$T/print"
	ru write || fail "exit $?: $(out)"
	holds "$T/p2.img" "$T/src" || fail "not written"
}
test_new_files_read_back_wrong() {
	local rc=0
	echo "3 KILNNEW.RD" > "$T/fault"	# mounts: compare, write, read back
	ru write || rc=$?
	[ $rc = 1 ] || fail "exit $rc: $(out)"
	holds "$T/p2.img" "$T/old" || fail "the old recovery is not whole"
	no_new "$T/p2.img" || fail "KILNNEW files left"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
	logged "FAILED: the new files .* don't read back" || fail "log: $(cat "$T/state/recovery-update.log")"
}
test_wrong_after_changeover_old_put_back() {
	local rc=0
	echo "4 uInitrd" > "$T/fault"	# the mount after the change-over
	ru write || rc=$?
	[ $rc = 1 ] || fail "exit $rc: $(out)"
	holds "$T/p2.img" "$T/old" || fail "the old recovery was not put back"
	no_new "$T/p2.img" || fail "KILNNEW files left"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
	logged "the old recovery was put back" || fail "log: $(cat "$T/state/recovery-update.log")"
}
test_power_cut_before_changeover() {
	echo before > "$T/cut"; SWAP=$T/bin/cut-swap
	# (in a subshell: its "Killed" line is not this test's output)
	(ru write) 2> /dev/null
	holds "$T/p2.img" "$T/old" || fail "the old recovery is not whole after the cut"
	! no_new "$T/p2.img" || fail "the cut left no new files (not cut where meant)"
	SWAP=
	ru present || fail "present: the old recovery doesn't count as whole"
	ru write || fail "the next write: exit $?: $(out)"
	holds "$T/p2.img" "$T/src" || fail "the next write did not put the new recovery"
	no_new "$T/p2.img" || fail "KILNNEW files left"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
}
test_power_cut_after_changeover() {
	echo after > "$T/cut"; SWAP=$T/bin/cut-swap
	# (in a subshell: its "Killed" line is not this test's output)
	(ru write) 2> /dev/null
	holds "$T/p2.img" "$T/src" || fail "the new recovery is not whole after the cut"
	! no_new "$T/p2.img" || fail "the cut left no old files (not cut where meant)"
	clean "$T/p2.img" || fail "fsck.fat right after the cut: $(cat "$T/fsck.out")"
	SWAP=
	ru check && fail "check says done with the old files still there"
	ru write || fail "the next write: exit $?: $(out)"
	holds "$T/p2.img" "$T/src" || fail "the new recovery is gone"
	no_new "$T/p2.img" || fail "old files left"
	[ "$(on "$T/p2.img" Image)" = "$(of "$T/src/Image")" ] || fail "Image damaged by the clean-up"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
	logged "was in place; the files of the one before removed" || fail "log: $(cat "$T/state/recovery-update.log")"
}
test_names_in_two_sectors_left_alone() {
	local rc=0 i
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
		echo x > "$T/Filler-number-$i.txt"; mcopy -i "$T/p2.img" "$T/Filler-number-$i.txt" ::/
	done
	ru write || rc=$?
	[ $rc = 1 ] || fail "exit $rc: $(out)"
	holds "$T/p2.img" "$T/old" || fail "the old recovery is not whole"
	no_new "$T/p2.img" || fail "KILNNEW files left"
	logged "not in one sector" || fail "log: $(cat "$T/state/recovery-update.log")"
}
test_empty_partition_gets_the_recovery() {
	fat "$T/p2.img" 16
	ru present && fail "present on an empty partition"
	ru write || fail "exit $?: $(out)"
	holds "$T/p2.img" "$T/src" || fail "not written"
	no_new "$T/p2.img" || fail "KILNNEW files left"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
	ru present || fail "present after the write"
}
test_fat32_partition() {
	fat "$T/p2.img" 32 "$T/old"
	ru write || fail "exit $?: $(out)"
	holds "$T/p2.img" "$T/src" || fail "not written"
	clean "$T/p2.img" || fail "fsck.fat: $(cat "$T/fsck.out")"
}
test_not_fat_left_alone() {
	local rc=0
	head -c 4194304 /dev/zero > "$T/p2.img"
	before=$(sum "$T/p2.img")
	ru write || rc=$?
	[ $rc = 1 ] || fail "exit $rc: $(out)"
	[ "$(sum "$T/p2.img")" = "$before" ] || fail "the partition changed"
	logged "can't be mounted as FAT" || fail "log"
}
test_no_room_left_alone() {
	local rc=0
	head -c 62000000 /dev/zero > "$T/big"; mcopy -i "$T/p2.img" "$T/big" ::/big
	rm "$T/big"
	# the fake mount's folder is on this computer's disk: df is faked too
	printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted on"\necho "x 65536 65000 536 99%% /x"\n' > "$T/bin/df"
	chmod +x "$T/bin/df"
	ru write || rc=$?
	rm -f "$T/bin/df"
	[ $rc = 1 ] || fail "exit $rc: $(out)"
	holds "$T/p2.img" "$T/old" || fail "the old recovery is not whole"
	no_new "$T/p2.img" || fail "KILNNEW files left"
	logged "no room" || fail "log: $(cat "$T/state/recovery-update.log")"
}
test_busy_while_another_runs() {
	local rc=0
	mkdir -p "$T/run"; echo $$ > "$T/run/recovery-update.lock"
	ru busy || fail "busy: exit $?"
	ru write || rc=$?
	[ $rc = 2 ] || fail "write while another runs: exit $rc"
	holds "$T/p2.img" "$T/old" || fail "written"
	echo 999999999 > "$T/run/recovery-update.lock"
	ru busy && fail "busy with a lock nobody holds"
	ru write || fail "a lock nobody holds kept the write away: $(out)"
}
test_status_and_present() {
	ru status
	out | grep -q "^carried: v2.0.0 (" || fail "status: $(out)"
	out | grep -q "^partition: another one: v1.0.0" || fail "status: $(out)"
	ru present || fail "present: exit $?"
	ru check && fail "check: the old recovery counts as the carried one"
	# BOARD=qemu (the QEMU tests): U-Boot loads no device tree from p2
	mdel -i "$T/p2.img" "::/dtb/$DTB"
	ru present && fail "present without the board's device tree"
	mkdir -p "$T/nrun/boot"; echo "BOARD=qemu" > "$T/nrun/boot/neptune.conf"
	ru present || fail "present with BOARD=qemu: exit $?"
	head -c 100 /dev/zero > "$T/z"; mcopy -o -n -i "$T/p2.img" "$T/z" ::/uInitrd
	ru present && fail "present with an initramfs that is none"
	return 0
}
test_auto_writes_after_confirmation() {
	printf 'SLOT=a\nTRY=b\nBOOTCOUNT=1\nRUNNING=b\n' > "$T/bootstate"
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=0\nRUNNING=b\n' > "$T/after-sleep"
	ru auto || fail "exit $?: $(out)"
	grep -q '^sleep 10' "$T/calls" || fail "did not wait"
	! grep -q "locked while waiting" "$T/calls" || fail "held the lock while waiting (boot-recovery and os-update would be refused)"
	holds "$T/p2.img" "$T/src" || fail "not written"
	[ ! -e "$T/state/recovery-update.tries" ] || fail "tries left after a good write"
}
test_auto_gives_up_waiting() {
	local rc=0
	echo printing > "$T/print"
	before=$(sum "$T/p2.img")
	WAIT=20; ru auto || rc=$?
	[ $rc = 3 ] || fail "exit $rc: $(out)"
	[ "$(sum "$T/p2.img")" = "$before" ] || fail "the partition changed"
	logged "not written at this start (a print is running)" || fail "log: $(cat "$T/state/recovery-update.log")"
	! grep -q "locked while waiting" "$T/calls" || fail "held the lock while waiting"
	[ ! -e "$T/run/recovery-update.lock" ] || fail "lock left"
	[ ! -e "$T/state/recovery-update.tries" ] || fail "a wait counted as a try"
}
test_auto_same_recovery_no_wait() {
	fat "$T/p2.img" 16 "$T/src"
	rm "$T/klippy"
	ru auto || fail "exit $?: $(out)"
	! grep -q '^sleep' "$T/calls" || fail "waited"
}
test_auto_three_tries() {
	local i
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
		echo x > "$T/Filler-number-$i.txt"; mcopy -i "$T/p2.img" "$T/Filler-number-$i.txt" ::/
	done
	for i in 1 2 3; do
		ru auto && fail "try $i: exit 0"
		grep -q " $i\$" "$T/state/recovery-update.tries" || fail "try $i not counted: $(cat "$T/state/recovery-update.tries")"
	done
	: > "$T/calls"
	ru auto && fail "the 4th: exit 0"
	out | grep -q "gave up on recovery .* after 3 tries" || fail "the 4th: $(out)"
	! grep -q '^mount rw' "$T/calls" || fail "the 4th wrote"
}
test_auto_off() {
	: > "$T/data/ad5x/recovery-update.disable"
	before=$(sum "$T/p2.img")
	ru auto || fail "exit $?"
	out | grep -q "off (" || fail "$(out)"
	[ "$(sum "$T/p2.img")" = "$before" ] || fail "the partition changed"
	[ ! -s "$T/calls" ] || fail "did something: $(cat "$T/calls")"
}
test_image_without_recovery() {
	mv "$T/src/SHA256SUMS" "$T/sums.away"
	ru auto; rc=$?
	mv "$T/sums.away" "$T/src/SHA256SUMS"
	[ $rc = 0 ] || fail "auto: exit $rc"
	[ ! -s "$T/calls" ] || fail "did something: $(cat "$T/calls")"
}

# ------------------------------------------------------------ boot-recovery
# br ARGS: the hook with a fake neptune-recovery-update ($T/rec-busy,
# $T/rec-absent) and reboot
br() {
	NEPTUNE_RECOVERY_UPDATE=$T/bin/fake-recupdate "$SH" "$BR" "$@" > "$T/out" 2>&1
}
cat > "$T/bin/fake-recupdate" << 'EOF'
#!/bin/sh
case $1 in
busy) [ -f "$T/rec-busy" ] ;;
present) [ ! -f "$T/rec-absent" ] ;;
esac
EOF
chmod +x "$T/bin/fake-recupdate"
br_refused() {	# REASON [ARGS]
	local rc=0 why=$1
	shift
	br "$@" || rc=$?
	[ $rc = 3 ] || fail "exit $rc, not 3: $(out)"
	out | tail -n 1 | grep -q -- "^boot-recovery: $why" || fail "reason: $(out)"
	[ ! -s "$T/calls" ] || fail "did something: $(cat "$T/calls")"
}
test_boot_recovery_sets_and_reboots() {
	rm -f "$T/rec-busy" "$T/rec-absent"
	br || fail "exit $?: $(out)"
	[ "$(cat "$T/calls")" = "neptune-bootstate recovery
reboot" ] || fail "calls: $(cat "$T/calls")"
	out | grep -q "the next boot is the recovery, once; the boot after it is Kiln OS (slot b) again" || fail "$(out)"
}
test_boot_recovery_no_reboot() {
	br --no-reboot || fail "exit $?: $(out)"
	[ "$(cat "$T/calls")" = "neptune-bootstate recovery" ] || fail "calls: $(cat "$T/calls")"
}
test_boot_recovery_asked_twice() {
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=99\nRUNNING=b\n' > "$T/bootstate"
	br --no-reboot || fail "exit $?: $(out)"
	[ ! -s "$T/calls" ] || fail "wrote again: $(cat "$T/calls")"
}
test_boot_recovery_refusals() {
	printf 'SLOT=a\nTRY=b\nBOOTCOUNT=1\nRUNNING=b\n' > "$T/bootstate"
	br_refused "start-up has not finished yet (slot b is tried"
	printf 'SLOT=b\nTRY=a\nBOOTCOUNT=0\nRUNNING=b\n' > "$T/bootstate"
	br_refused "an update is waiting for a reboot already (slot a)"
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=2\nRUNNING=b\n' > "$T/bootstate"
	br_refused "start-up has not finished yet (this start"
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=0\nRUNNING=unknown\n' > "$T/bootstate"
	br_refused "this printer isn't running from slot A or B"
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=0\nRUNNING=b\n' > "$T/bootstate"
	: > "$T/rec-busy"; br_refused "the recovery OS is being written"; rm "$T/rec-busy"
	: > "$T/rec-absent"; br_refused "the recovery partition holds no whole recovery"; rm "$T/rec-absent"
	echo printing > "$T/print"; br_refused "a print is running"
	echo paused > "$T/print"; br_refused "a print is running" --no-reboot
}
test_boot_recovery_without_moonraker() {
	# root over SSH with Moonraker down: allowed (the agent refuses then)
	rm "$T/klippy"
	br --no-reboot || fail "exit $?: $(out)"
}
test_boot_recovery_failures() {
	local rc=0
	: > "$T/bootstate-fails"
	br || rc=$?
	[ $rc = 1 ] || fail "the boot state can't be written: exit $rc"
	! grep -qx reboot "$T/calls" || fail "rebooted"
	rc=0; br --what || rc=$?
	[ $rc = 2 ] || fail "wrong use: exit $rc"
}

# ---------------------------------------------- the agent's device mode
agent_setup() {
	mkdir -p "$T/alib" "$T/kiln-device"
	echo "APPS=$T/apps; app_root() { echo /usr/lib/\$1; }; app_sub() { echo \$1; }" > "$T/alib/apps.sh"
	echo "SLOT= OTHER=; read_flag() { :; }; flag_for() { :; }" > "$T/alib/slot.sh"
	cp "$PKG/lib/plugin-root.sh" "$PKG/lib/printer.sh" "$T/alib/"
	printf 'NAME="Kiln OS"\nVERSION_CODENAME="Neptune4Max"\n' > "$T/os-release"
	# the printer is device.json's id (lib/printer.sh since PR #123)
	printf '{\n  "codename": "Neptune4Max",\n  "id": "neptune4max"\n}\n' > "$T/device.json"
	: > "$T/kiln-device/root-agent"
	cp "$BR" "$T/kiln-device/boot-recovery"; chmod +x "$T/kiln-device/boot-recovery"
	[ "$SH" = sh ] || sed -i "1s|.*|#!$SH|" "$T/kiln-device/boot-recovery"
	rm -f "$T/rec-busy" "$T/rec-absent"
	export KILN_OS_RELEASE=$T/os-release KILN_DEVICE_DIR=$T/kiln-device
	export KILN_DEVICE_JSON=$T/device.json
	export AD5X_LIB=$T/alib AD5X_DATA=$T/data
	AD5X_PLUGIN_ROOT_OWNER=$(id -u)
	export AD5X_PLUGIN_ROOT_OWNER AD5X_PLUGIN_ROOT_RUN=$T/prun
	export NEPTUNE_RECOVERY_UPDATE=$T/bin/fake-recupdate
	D=$T/data/ad5x/kiln-update; ALOG=$T/data/ad5x/kiln-log/agent.log
	"$SH" "$S68" start > /dev/null
	: > "$T/calls"
}
agent_ask() {
	echo boot-recovery > "$D/boot-recovery"
	timeout 60 "$SH" "$S68" once || fail "agent stuck or failed"
}
astatus() { cat "$D/status" 2> /dev/null; }
test_agent_boot_recovery() {
	agent_setup
	agent_ask
	[ "$(astatus)" = rebooting ] || fail "status: $(astatus)"
	[ "$(grep -v '^sleep' "$T/calls")" = "neptune-bootstate recovery
reboot" ] || fail "calls: $(cat "$T/calls")"
	[ ! -e "$D/boot-recovery" ] || fail "request left"
	grep -q "boot into recovery: .*rebooting" "$ALOG" || fail "not logged"
}
test_agent_boot_recovery_refused() {
	agent_setup
	echo printing > "$T/print"; agent_ask
	[ "$(astatus)" = "refused: a print is running" ] || fail "printing: $(astatus)"
	echo standby > "$T/print"; rm "$T/klippy"; agent_ask
	[ "$(astatus)" = "refused: no answer from Moonraker" ] || fail "no Moonraker: $(astatus)"
	echo ready > "$T/klippy"
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=1\nRUNNING=b\n' > "$T/bootstate"; agent_ask
	case $(astatus) in "refused: start-up has not finished yet (this start"*) ;; *) fail "not confirmed: $(astatus)" ;; esac
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=0\nRUNNING=b\n' > "$T/bootstate"
	: > "$T/rec-absent"; agent_ask
	case $(astatus) in "refused: the recovery partition holds no whole recovery"*) ;; *) fail "no recovery: $(astatus)" ;; esac
	[ ! -s "$T/calls" ] || fail "did something: $(cat "$T/calls")"
}
test_agent_boot_recovery_no_hook() {
	agent_setup
	rm "$T/kiln-device/boot-recovery"
	agent_ask
	[ "$(astatus)" = "refused: this image has no recovery to boot into on request" ] || fail "status: $(astatus)"
	[ ! -s "$T/calls" ] || fail "did something: $(cat "$T/calls")"
}
test_agent_boot_recovery_hook_fails() {
	agent_setup
	: > "$T/bootstate-fails"
	agent_ask
	case $(astatus) in "failed: the boot into recovery (exit 1)"*) ;; *) fail "status: $(astatus)" ;; esac
	! grep -qx reboot "$T/calls" || fail "rebooted"
}

# --------------------------------------------------- the recovery's side
# The recovery's scripts with their fixed paths moved into $T/r, a block
# device test ([ -b ]) taken for "is there", the eMMC a folder (its p1
# $T/r/disk1 with neptune/bootstate.txt, its slots the files disk3, disk4)
rec_setup() {	# CMDLINE STATE-TEXT
	local f
	R=$T/r
	rm -rf "$R"; mkdir -p "$R/lib" "$R/bin" "$R/run" "$R/disk1/neptune" "$R/etc"
	for f in common/rootfs/usr/lib/neptune/common.sh rootfs/usr/lib/neptune/bootstate.sh \
		rootfs/usr/lib/neptune/banner rootfs/etc/init.d/S01neptune rootfs/usr/bin/neptune-boot-main; do
		sed -e "s|/usr/lib/neptune|$R/lib|g" -e "s|/run/neptune|$R/run|g" \
			-e "s|/proc/cmdline|$R/cmdline|g" -e "s|/etc/neptune|$R/etc|g" \
			-e 's/\[ -b /[ -e /g' -e 's/&& \[ -b /\&\& [ -e /g' \
			"$REC/$f" > "$R/lib/${f##*/}"
	done
	echo "$1" > "$R/cmdline"
	printf '%b' "$2" > "$R/disk1/neptune/bootstate.txt"
	: > "$R/disk"; printf 'hsqs....' > "$R/disk3"; printf 'hsqs....' > "$R/disk4"
	echo "$R/disk" > "$R/run/emmc"; echo "$R/disk1" > "$R/run/bootpart"
	# blockdev: recorded; --getro answers 1 (S01neptune locked it)
	printf '#!/bin/sh\necho "blockdev $1 ${2##*/}" >> "%s/calls"\n[ "$1" = --getro ] && echo 1\nexit 0\n' "$T" > "$R/bin/blockdev"
	printf '#!/bin/sh\necho vfat\n' > "$R/bin/blkid"
	# mount [-t T] [-o O] DEV DIR: DIR becomes a link to the folder DEV
	cat > "$R/bin/mount" << 'EOF'
#!/bin/sh
while [ $# -gt 2 ]; do shift; done
echo "mount ${1##*/}" >> "$T/calls"
[ -d "$1" ] || exit 1
rmdir "$2" 2> /dev/null; ln -s "$1" "$2"
EOF
	printf '#!/bin/sh\n[ -L "$1" ] && rm "$1" && mkdir "$1"\n' > "$R/bin/umount"
	for f in dmesg hostname; do printf '#!/bin/sh\nexit 0\n' > "$R/bin/$f"; done
	chmod +x "$R/bin/"*
	: > "$T/calls"
}
rec() { NEPTUNE_EMMC=$R/disk PATH="$R/bin:$PATH" "$SH" "$@" > "$T/out" 2>&1; }
state() { sort "$R/disk1/neptune/bootstate.txt" | tr '\n' ' '; }
test_recovery_on_request_old_boot_script() {
	rec_setup "console=ttyS2 neptune.recovery=1 neptune.bootcount=99" 'BOOTCOUNT=99\nSLOT=b\n'
	rec "$R/lib/S01neptune" start || fail "S01neptune: exit $?: $(out)"
	[ "$(cat "$R/run/boot-reason")" = request ] || fail "reason: $(cat "$R/run/boot-reason")"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=b " ] || fail "boot state: $(state)"
	grep -q "blockdev --setrw disk1" "$T/calls" || fail "p1 not unlocked for the write"
	[ "$(grep 'blockdev --set' "$T/calls" | tail -n 2 | tr '\n' ' ')" = "blockdev --setro disk1 blockdev --setro disk " ] ||
		fail "p1 and the disk not locked again: $(grep blockdev "$T/calls" | tr '\n' ' ')"
	rec "$R/lib/banner" show
	out | grep -q "Started on request" || fail "banner: $(out)"
	out | grep -q "The next start is Kiln OS" || fail "banner: $(out)"
}
test_recovery_on_request_keeps_a_try() {
	rec_setup "neptune.recovery=1 neptune.bootcount=99" 'BOOTCOUNT=99\nSLOT=b\nTRY=a\n'
	rec "$R/lib/S01neptune" start
	[ "$(state)" = "BOOTCOUNT=0 SLOT=b TRY=a " ] || fail "boot state: $(state)"
}
test_recovery_on_request_new_boot_script() {
	# U-Boot saved the count as 0 already: nothing to write
	rec_setup "neptune.recovery=1 neptune.bootcount=99" 'BOOTCOUNT=0\nSLOT=b\n'
	rec "$R/lib/S01neptune" start
	[ "$(cat "$R/run/boot-reason")" = request ] || fail "reason: $(cat "$R/run/boot-reason")"
	! grep -q "blockdev --setrw" "$T/calls" || fail "unlocked the eMMC for nothing"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=b " ] || fail "boot state: $(state)"
}
test_recovery_after_failed_boots_stays() {
	rec_setup "neptune.recovery=1 neptune.bootcount=4" 'BOOTCOUNT=4\nSLOT=b\n'
	rec "$R/lib/S01neptune" start
	[ "$(cat "$R/run/boot-reason")" = fallback ] || fail "reason: $(cat "$R/run/boot-reason")"
	[ "$(state)" = "BOOTCOUNT=4 SLOT=b " ] || fail "the count was reset: $(state)"
	! grep -q "blockdev --setrw" "$T/calls" || fail "unlocked the eMMC"
	rec "$R/lib/banner" show
	out | grep -q "did not finish its start 4 times" || fail "banner: $(out)"
	out | grep -q "Back to Kiln OS: neptune-boot-main" || fail "banner: $(out)"
}
test_recovery_netboot_and_unknown() {
	rec_setup "neptune.recovery=1 neptune.netboot=1" 'BOOTCOUNT=2\nSLOT=a\n'
	rec "$R/lib/S01neptune" start
	[ "$(cat "$R/run/boot-reason")" = netboot ] || fail "netboot: $(cat "$R/run/boot-reason")"
	[ "$(state)" = "BOOTCOUNT=2 SLOT=a " ] || fail "netboot wrote: $(state)"
	rec_setup "console=ttyAMA0" 'BOOTCOUNT=0\nSLOT=a\n'
	rec "$R/lib/S01neptune" start
	[ "$(cat "$R/run/boot-reason")" = unknown ] || fail "no count: $(cat "$R/run/boot-reason")"
	rec "$R/lib/banner" show
	out | grep -q "Back to Kiln OS: neptune-boot-main" || fail "banner: $(out)"
}
# main_run STATE ARGS: neptune-boot-main after a fallback start
main_run() {
	local st=$1
	shift
	rec_setup "neptune.recovery=1 neptune.bootcount=4" "$st"
	[ -z "${NO_SYSTEM:-}" ] || printf 'junkjunk' > "$R/disk$NO_SYSTEM"
	rec "$R/lib/neptune-boot-main" "$@"
}
test_boot_main_resets_and_reboots() {
	main_run 'BOOTCOUNT=4\nSLOT=b\n' || fail "exit $?: $(out)"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=b " ] || fail "boot state: $(state)"
	grep -qx reboot "$T/calls" || fail "no reboot"
	out | grep -q "boot count reset (was 4), the next boot is slot b" || fail "$(out)"
	[ "$(grep 'blockdev --set' "$T/calls" | tail -n 2 | tr '\n' ' ')" = "blockdev --setro disk1 blockdev --setro disk " ] ||
		fail "not locked again: $(grep blockdev "$T/calls" | tr '\n' ' ')"
}
test_boot_main_no_reboot() {
	main_run 'BOOTCOUNT=4\nSLOT=a\n' --no-reboot || fail "exit $?"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=a " ] || fail "boot state: $(state)"
	! grep -qx reboot "$T/calls" || fail "rebooted"
}
test_boot_main_other_slot() {
	main_run 'BOOTCOUNT=4\nSLOT=b\nTRY=b\n' a --no-reboot || fail "exit $?"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=a " ] || fail "boot state: $(state)"
}
test_boot_main_keeps_a_waiting_update() {
	main_run 'BOOTCOUNT=4\nSLOT=b\nTRY=a\n' --no-reboot || fail "exit $?"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=b TRY=a " ] || fail "boot state: $(state)"
}
test_boot_main_slot_without_system() {
	local rc=0
	NO_SYSTEM=4 main_run 'BOOTCOUNT=4\nSLOT=b\n' || rc=$?
	[ $rc = 1 ] || fail "exit $rc: $(out)"
	[ "$(state)" = "BOOTCOUNT=4 SLOT=b " ] || fail "boot state changed: $(state)"
	! grep -qx reboot "$T/calls" || fail "rebooted"
	out | grep -q "slot b (.*) holds no system image" || fail "$(out)"
	NO_SYSTEM=4 main_run 'BOOTCOUNT=4\nSLOT=b\n' --force --no-reboot || fail "--force: exit $?"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=b " ] || fail "--force: $(state)"
	NO_SYSTEM=4 main_run 'BOOTCOUNT=4\nSLOT=b\n' a --no-reboot || fail "the other slot: exit $?"
	[ "$(state)" = "BOOTCOUNT=0 SLOT=a " ] || fail "the other slot: $(state)"
}
test_boot_main_already_main() {
	main_run 'BOOTCOUNT=0\nSLOT=b\n' || fail "exit $?"
	! grep -q "blockdev --setrw" "$T/calls" || fail "wrote for nothing"
	grep -qx reboot "$T/calls" || fail "no reboot"
	rc=0; main_run 'BOOTCOUNT=4\nSLOT=b\n' --nope || rc=$?
	[ $rc = 2 ] || fail "wrong use: exit $rc"
}

for t in test_fat_swap_fat16 test_fat_swap_fat32 test_fat_swap_two_sectors test_fat_swap_not_fat \
	test_write_puts_the_new_recovery test_same_recovery_nothing_written \
	test_refused_in_a_tried_slot test_refused_with_an_update_waiting \
	test_refused_before_confirmation test_refused_outside_a_slot \
	test_refused_while_printing test_refused_without_moonraker \
	test_refused_while_klipper_starts test_written_with_klipper_in_error \
	test_new_files_read_back_wrong test_wrong_after_changeover_old_put_back \
	test_power_cut_before_changeover test_power_cut_after_changeover \
	test_names_in_two_sectors_left_alone test_empty_partition_gets_the_recovery \
	test_fat32_partition test_not_fat_left_alone test_no_room_left_alone \
	test_busy_while_another_runs test_status_and_present \
	test_auto_writes_after_confirmation test_auto_gives_up_waiting \
	test_auto_same_recovery_no_wait test_auto_three_tries test_auto_off \
	test_image_without_recovery \
	test_boot_recovery_sets_and_reboots test_boot_recovery_no_reboot \
	test_boot_recovery_asked_twice test_boot_recovery_refusals \
	test_boot_recovery_without_moonraker test_boot_recovery_failures \
	test_agent_boot_recovery test_agent_boot_recovery_refused \
	test_agent_boot_recovery_no_hook test_agent_boot_recovery_hook_fails \
	test_recovery_on_request_old_boot_script test_recovery_on_request_keeps_a_try \
	test_recovery_on_request_new_boot_script test_recovery_after_failed_boots_stays \
	test_recovery_netboot_and_unknown \
	test_boot_main_resets_and_reboots test_boot_main_no_reboot test_boot_main_other_slot \
	test_boot_main_keeps_a_waiting_update test_boot_main_slot_without_system \
	test_boot_main_already_main; do
	T_NAME=$t
	before_fails=$fails
	setup
	$t
	[ "$fails" = "$before_fails" ] && echo "ok   $t"
done
echo "Neptune 4 Max recovery tests: $fails failed"
[ $fails = 0 ]
