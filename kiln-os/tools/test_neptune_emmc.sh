#!/bin/bash
# Test of kiln-emmc (buildroot/board/neptune4max/tools/kiln-emmc), the
# computer-side tool that backs up, writes and restores the Neptune 4 Max's
# eMMC module in a USB adapter (docs/neptune4max/install.md). No printer and
# no module: plain files first (KILN_EMMC_ALLOW_FILE=1, any user), then loop
# devices the size of a real module (needs root or sudo without a password,
# and loop devices; skipped with a line that says so otherwise).
#
# usage: tools/test_neptune_emmc.sh [--out DIR] [--big]
#   --out DIR  write build.sh's real image (DIR/neptune4max-emmc.img.zst,
#              as the release's .img.xz) to the loop modules, not the small
#              image made here
#   --big      a 32 GB module too (reads 2 x 32 GB: minutes)
# Loop modules are sparse files in $TMPDIR (default /tmp): 7.28 GiB
# (15269888 sectors, the module of the printer Kiln was brought up on).
# In a container without loop device nodes in /dev the test makes the
# nodes it needs (mknod) and removes them again.
# The test counts its failures itself: set -u, no -e
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
TOOL=$HERE/buildroot/board/neptune4max/tools/kiln-emmc
OUT= BIG=
while [ $# -gt 0 ]; do
	case "$1" in
	--out) OUT=${2:?--out needs a folder}; shift ;;
	--big) BIG=1 ;;
	*) sed -n '2,18p' "$0"; exit 2 ;;
	esac
	shift
done
for c in xz zstd gzip sfdisk sha256sum; do
	command -v $c > /dev/null || { echo "test_neptune_emmc: needs $c"; exit 2; }
done
T=$(mktemp -d)
LOOPS=() NODES=() MNT=
SUDO=
[ "$(id -u)" = 0 ] || SUDO="sudo -n"
cleanup() {
	[ -z "$MNT" ] || $SUDO umount "$MNT" 2> /dev/null
	for l in "${LOOPS[@]:-}"; do [ -z "$l" ] || $SUDO losetup -d "$l" 2> /dev/null; done
	for n in "${NODES[@]:-}"; do [ -z "$n" ] || $SUDO rm -f "$n"; done
	rm -rf "$T"
}
trap cleanup EXIT
pass=0 fails=0
check() {	# DESCRIPTION COMMAND...
	local d=$1
	shift
	if "$@"; then
		echo "ok   $d"
		pass=$((pass + 1))
	else
		echo "FAIL $d"
		fails=$((fails + 1))
		[ ! -s "$T/log" ] || sed 's/^/     | /' "$T/log"
	fi
}
sha() { sha256sum < "$1" | cut -d' ' -f1; }
said() { grep -q -- "$1" "$T/log"; }
# ke ARGS...: the tool on a plain file; its output in $T/log
ke() { KILN_EMMC_ALLOW_FILE=1 sh "$TOOL" "$@" > "$T/log" 2>&1; }
# kl ARGS...: the tool as root on a real block device
kl() { $SUDO env ${MI:+KILN_EMMC_TEST_MOUNTINFO=$MI} sh "$TOOL" "$@" > "$T/log" 2>&1; }

# A small disk image: GPT, a FAT partition with a file, a second partition
IMG=$T/small.img
truncate -s 48M "$IMG"
printf 'label: gpt\nstart=2048, size=32768, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7\nstart=34816, size=32768, type=L\n' |
	sfdisk -q "$IMG" > /dev/null
truncate -s 16M "$T/p1.vfat"
mkfs.vfat -n TESTBOOT "$T/p1.vfat" > /dev/null
dd if="$T/p1.vfat" of="$IMG" bs=1M seek=1 conv=notrunc 2> /dev/null
dd if=/dev/urandom of="$IMG" bs=1M seek=20 count=8 conv=notrunc 2> /dev/null
IMGSHA=$(sha "$IMG")
xz -T0 -1 -k "$IMG"
zstd -q -1 -k "$IMG"
gzip -1 -k "$IMG"
# module FILE SIZE: a "module" full of 0xff, so untouched parts show
module() { head -c "$2" /dev/zero | tr '\0' '\377' > "$1"; }

echo "== plain files"
module "$T/m" $((64 << 20))
ke write --yes "$T/m" "$IMG.xz"
check "write: an .img.xz image, read back and verified" said "verified: the module holds the image"
check "write: the module starts with the image" [ "$(head -c $((48 << 20)) "$T/m" | sha256sum | cut -d' ' -f1)" = "$IMGSHA" ]
check "write: the rest of the module is untouched" [ "$(tail -c $((16 << 20)) "$T/m" | tr -d '\377' | wc -c)" = 0 ]
for f in "$IMG" "$IMG.zst" "$IMG.gz"; do
	module "$T/m2" $((64 << 20))
	ke write --yes "$T/m2" "$f"
	check "write: ${f##*.} image the same" cmp -s -n $((48 << 20)) "$T/m" "$T/m2"
done
ke verify "$T/m" "$IMG.xz"
check "verify: a module that holds the image" said "verified"
printf 'X' | dd of="$T/m" bs=1 seek=$((30 << 20)) conv=notrunc 2> /dev/null
ke verify "$T/m" "$IMG.xz"
check "verify: one changed byte is found, exit not 0" said "does NOT hold the image"

module "$T/m" $((64 << 20))
before=$(sha "$T/m")
module "$T/tiny" $((32 << 20))
ke write --yes "$T/tiny" "$IMG.xz"
check "write: an image larger than the module refused" said "the module only"
head -c 3000000 /dev/urandom > "$T/update.squashfs"
ke write --yes "$T/m" "$T/update.squashfs"
check "write: a file that is no disk image refused" said "is not a disk image"
head -c 100000 "$IMG.xz" > "$T/cut.img.xz"
ke write --yes "$T/m" "$T/cut.img.xz"
check "write: a download cut short refused" said "can't be read to its end"
ke write --yes "$T/m" "$T/nothing.img"
check "write: a missing file refused" said "no file"
echo no | KILN_EMMC_ALLOW_FILE=1 sh "$TOOL" write "$T/m" "$IMG.xz" > "$T/log" 2>&1
check "write: asks first; not \"yes\" stops" said "stopped, nothing written"
check "write: none of the refusals wrote to the module" [ "$(sha "$T/m")" = "$before" ]
echo yes | KILN_EMMC_ALLOW_FILE=1 sh "$TOOL" write "$T/m" "$IMG.xz" > "$T/log" 2>&1
check "write: \"yes\" writes" said "verified"
truncate -s 65G "$T/huge"
ke write --yes "$T/huge" "$IMG.xz"
check "a disk larger than 64 GB refused" said "larger than 64 GB"
rm -f "$T/huge"
sh "$TOOL" write --yes "$T/m" "$IMG.xz" > "$T/log" 2>&1
check "a plain file is no disk (without the test switch)" said "refused: not a disk"

# Backup, and the way back
# "the printer's own system": not the image, and something past its end
dd if=/dev/urandom of="$T/m" bs=1M seek=10 count=2 conv=notrunc 2> /dev/null
dd if=/dev/urandom of="$T/m" bs=1M seek=50 count=4 conv=notrunc 2> /dev/null
orig=$(sha "$T/m")
ke backup "$T/m" "$T/stock.img.zst"
check "backup: read twice, both the same" said "read twice, both the same"
check "backup: the file holds the module" [ "$(zstd -dc "$T/stock.img.zst" | sha256sum | cut -d' ' -f1)" = "$orig" ]
check "backup: its .sha256 names the module's sha256 and size" grep -q "^$orig  $((64 << 20))  stock.img.zst$" "$T/stock.img.zst.sha256"
ke backup "$T/m" "$T/stock.img.zst"
check "backup: an existing file is not overwritten" said "exists already"
ke backup "$T/m" "$T/stock2.img.xz"
check "backup: as .img.xz too" [ "$(xz -dc "$T/stock2.img.xz" | sha256sum | cut -d' ' -f1)" = "$orig" ]
# A module that reads differently the second time: a dd that changes the
# first byte of its second whole read of the module
REALDD=$(command -v dd)
mkdir "$T/stub"
cat > "$T/stub/dd" <<EOF
#!/bin/sh
case "\$*" in
*of=/dev/null*) exec $REALDD "\$@" ;;
*if=$T/m\ *)
	n=\$((\$(cat $T/stub/n 2> /dev/null || echo 0) + 1))
	echo \$n > $T/stub/n
	[ \$n = 2 ] || exec $REALDD "\$@"
	printf Z
	$REALDD "\$@" | tail -c +2 ;;
*) exec $REALDD "\$@" ;;
esac
EOF
chmod +x "$T/stub/dd"
PATH=$T/stub:$PATH ke backup "$T/m" "$T/flaky.img.zst"
check "backup: two reads that differ are refused" said "the two reads differ"
check "backup: that file is set aside as .bad, with no .sha256" [ -f "$T/flaky.img.zst.bad" ] && [ ! -e "$T/flaky.img.zst" ] && [ ! -e "$T/flaky.img.zst.sha256" ]

ke write --yes "$T/m" "$IMG.xz"	# "Kiln OS installed"
check "restore: (the module now holds another system)" [ "$(sha "$T/m")" != "$orig" ]
ke restore --yes "$T/m" "$T/stock.img.zst"
check "restore: verified" said "verified: the module holds the image"
check "restore: the module is byte for byte as it was" [ "$(sha "$T/m")" = "$orig" ]
before=$(sha "$T/m")
ke restore --yes "$T/m" "$IMG.xz"
check "restore: a file with no .sha256 refused" said "not a backup made by kiln-emmc"
cp "$T/stock.img.zst" "$T/bad.img.zst"
cp "$T/stock.img.zst.sha256" "$T/bad.img.zst.sha256"
printf 'X' | dd of="$T/bad.img.zst" bs=1 seek=5000 conv=notrunc 2> /dev/null
ke restore --yes "$T/m" "$T/bad.img.zst"
check "restore: a damaged backup file refused" grep -q "damaged\|can't be read" "$T/log"
module "$T/m96" $((96 << 20))
ke restore --yes "$T/m96" "$T/stock.img.zst"
check "restore: a module of another size refused" said "another module?"
ke restore --yes --any-size "$T/m96" "$T/stock.img.zst"
check "restore: --any-size takes a larger module" said "verified"
ke restore --yes --any-size "$T/tiny" "$T/stock.img.zst"
check "restore: --any-size never a smaller one" said "another module?"
check "restore: none of the refusals wrote to the module" [ "$(sha "$T/m")" = "$before" ]
: > "$T/log"

echo "== loop devices"
loop_ok=1
if [ -n "$SUDO" ] && ! $SUDO true 2> /dev/null; then
	loop_ok=
fi
# attach FILE: a loop device with its partitions; sets L
attach() {
	local n
	L=$($SUDO losetup -f 2> /dev/null) || return 1
	L=${L%% *}	# "/dev/loop2 (lost)": its node is missing
	n=${L#/dev/loop}
	[ -b "$L" ] || { $SUDO mknod "$L" b 7 "$n" && NODES+=("$L"); } || return 1
	$SUDO losetup -P "$L" "$1" || return 1
	LOOPS+=("$L")
	partnodes
}
# nparts_seen: how many partitions the kernel found on L
nparts_seen() {
	local p n=0
	for p in /sys/class/block/"${L#/dev/}"/"${L#/dev/}"p*; do
		[ ! -e "$p/dev" ] || n=$((n + 1))
	done
	echo $n
}
# partnodes: /dev nodes of L's partitions where no udev makes them
partnodes() {
	local p ma mi
	$SUDO partx -u "$L" 2> /dev/null || $SUDO blockdev --rereadpt "$L" 2> /dev/null
	for p in /sys/class/block/"${L#/dev/}"/"${L#/dev/}"p*; do
		[ -e "$p/dev" ] || continue
		[ ! -b "/dev/${p##*/}" ] || continue
		IFS=: read -r ma mi < "$p/dev"
		$SUDO mknod "/dev/${p##*/}" b "$ma" "$mi" && NODES+=("/dev/${p##*/}")
	done
}
[ -z "$loop_ok" ] || { truncate -s 64M "$T/probe" && attach "$T/probe"; } || loop_ok=
if [ -z "$loop_ok" ]; then
	echo "SKIP loop devices: no root (sudo -n) or no loop devices here; the module-size runs were NOT made"
else
	$SUDO losetup -d "$L"
	LOOPS=()
	REAL=$IMG.xz REALSHA=$IMGSHA REALSIZE=$((48 << 20)) nparts=2
	if [ -n "$OUT" ]; then
		zstd -dc "$OUT/neptune4max-emmc.img.zst" > "$T/real.img" || exit 2
		REALSHA=$(sha "$T/real.img")
		REALSIZE=$(stat -c %s "$T/real.img")
		t0=$(date +%s)
		xz -T0 -6 "$T/real.img"
		REAL=$T/real.img.xz nparts=5
		echo "     real image: $REALSIZE bytes, .img.xz $(stat -c %s "$REAL") bytes (xz -6: $(($(date +%s) - t0)) s)"
	fi
	sizes="7818182656"
	[ -z "$BIG" ] || sizes="$sizes 31914983424"
	first=1
	for size in $sizes; do
		gib=$(awk -v b="$size" 'BEGIN { printf "%.2f GiB", b / 1073741824 }')
		truncate -s "$size" "$T/emmc"
		attach "$T/emmc" || { check "$gib: loop device" false; continue; }
		# "the printer's own system": something at the start, in the
		# middle and in the module's last megabyte
		for at in 0 3000 $((size / 1048576 - 1)); do
			$SUDO dd if=/dev/urandom of="$L" bs=1M seek=$at count=1 conv=notrunc 2> /dev/null
		done
		$SUDO sync
		orig=$($SUDO cat "$L" | sha256sum | cut -d' ' -f1)
		MI=
		t0=$(date +%s)
		kl backup "$L" "$T/own.img.zst"
		check "$gib module: backup read twice, both the same ($(($(date +%s) - t0)) s, file $(stat -c %s "$T/own.img.zst" 2> /dev/null) bytes)" said "read twice, both the same"
		check "$gib module: the backup is the whole module ($size bytes)" grep -q "^$orig  $size  " "$T/own.img.zst.sha256"
		t0=$(date +%s)
		kl write --yes "$L" "$REAL"
		check "$gib module: image written, read back, verified ($(($(date +%s) - t0)) s)" said "verified: the module holds the image"
		check "$gib module: the module starts with the image" [ "$($SUDO head -c "$REALSIZE" "$L" | sha256sum | cut -d' ' -f1)" = "$REALSHA" ]
		partnodes
		check "$gib module: the kernel reads the partition table ($nparts partitions)" [ "$(nparts_seen)" = "$nparts" ]
		# The image is smaller than the module, so the GPT's backup copy is
		# not at the module's end: the first copy must be valid by itself
		# (the printer moves the backup on its first start, neptune-preinit)
		$SUDO sfdisk -l "$L" > "$T/log" 2>&1
		check "$gib module: sfdisk reads the GPT from its first copy" said "Disklabel type: gpt"
		if [ -n "$first" ]; then
			first=
			kl write --yes "${L}p1" "$REAL"
			check "a partition refused, the whole disk named" said "a partition: give the whole disk ($L)"
			MNT=$T/mnt
			mkdir -p "$MNT"
			if $SUDO mount -o ro "${L}p1" "$MNT" 2> "$T/log"; then
				kl write --yes "$L" "$REAL"
				check "a disk with a mounted partition refused (write)" said "is mounted at $MNT: unmount it first"
				kl backup "$L" "$T/mounted.img.zst"
				check "a disk with a mounted partition refused (backup)" said "is mounted at $MNT"
				$SUDO umount "$MNT"
				MNT=
			else
				check "mounting the module's first partition" false
				MNT=
			fi
			# The disk the computer runs from: its mount table says / is on it
			MI=$T/mountinfo
			echo "30 1 $(cat "/sys/class/block/${L#/dev/}/${L#/dev/}p1/dev") / / rw - ext4 ${L}p1 rw" > "$MI"
			kl write --yes "$L" "$REAL"
			check "the disk this computer runs from refused" said "this computer runs from it"
			echo "30 1 0:31 /@ /srv/data rw - btrfs ${L}p2 rw" > "$MI"
			kl write --yes "$L" "$REAL"
			check "a mount known only by its device name (btrfs) refused" said "is mounted at /srv/data"
			MI=
			check "the refusals wrote nothing" [ "$($SUDO head -c "$REALSIZE" "$L" | sha256sum | cut -d' ' -f1)" = "$REALSHA" ]
		fi
		t0=$(date +%s)
		kl restore --yes "$L" "$T/own.img.zst"
		check "$gib module: restore verified ($(($(date +%s) - t0)) s)" said "verified: the module holds the image"
		check "$gib module: byte for byte as before the install" [ "$($SUDO cat "$L" | sha256sum | cut -d' ' -f1)" = "$orig" ]
		$SUDO losetup -d "$L"
		LOOPS=()
		rm -f "$T/emmc" "$T/own.img.zst" "$T/own.img.zst.sha256"
	done
	kl list
	check "list: runs, one line per disk" grep -q "usable\|refused\|no disks found" "$T/log"
fi
: > "$T/log"
echo "kiln-emmc tests: $pass passed, $fails failed"
[ $fails = 0 ]
