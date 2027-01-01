#!/bin/sh
# Laptop test of Kiln OS updates on the Neptune 4 Max through the root
# agent's device mode (docs/devices.md "Root agent", docs/neptune4max/
# updates.md): Moonraker's "install" request in klipper's folder, read by
# S68ad5x-update-agent's device mode ("once"), handed to the Neptune's
# installer board/neptune4max/os-update, which checks the boot state, the
# sha256 and the image (its device id, its files) before neptune-update
# writes the other slot; then the agent reboots. No printer: Moonraker
# (wget), neptune-bootstate, neptune-update, mount and umount (the image is
# unpacked with the computer's unsquashfs instead of a loop mount), chown,
# start-stop-daemon, sync, sleep and reboot are fakes; every root path is
# in a temp folder. Needs mksquashfs and unsquashfs.
# AD5X_TEST_BB_ROOT=ROOT: the agent and the installer (and every sh they
# start) run under a Neptune image root's BusyBox ash through
# qemu-aarch64-static (buildroot/output-neptune4max/target), as
# the AD5X's tests do with its image root.
# usage: sh tools/test_neptune_os_update.sh
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
PKG=$HERE/buildroot/package/kiln-system
S68=$PKG/init.d/S68ad5x-update-agent
OSU=$HERE/buildroot/board/neptune4max/os-update
KDEV=$HERE/buildroot/board/common/kiln_device.py
# squashfs-tools: the computer's, else a Buildroot build's host tools
for c in mksquashfs unsquashfs; do
	command -v $c > /dev/null && continue
	for d in "$HERE"/buildroot/output*/host/bin "$HERE"/buildroot/output*/host/sbin; do
		[ -x "$d/$c" ] && { PATH=$PATH:$d; break; }
	done
done
for c in mksquashfs unsquashfs python3; do
	command -v $c > /dev/null || { echo "test_neptune_os_update: needs $c"; exit 2; }
done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fails=0
fail() { echo "FAIL $T_NAME: $*"; fails=$((fails + 1)); return 1; }

mkdir -p "$T/bin" "$T/lib" "$T/kiln-device" "$T/images"
# Moonraker: klippy_state from $T/klippy, the print state from $T/print
cat > "$T/bin/wget" <<EOF
#!/bin/sh
for a; do url=\$a; done
[ -f "$T/klippy" ] || exit 1
case \$url in
*server/info*) printf '{"result": {"klippy_state": "%s"}}\n' "\$(cat "$T/klippy")" ;;
*print_stats*) printf '{"result": {"status": {"print_stats": {"state": "%s"}}}}\n' "\$(cat "$T/print")" ;;
esac
EOF
for c in chown start-stop-daemon sync sleep; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
printf '#!/bin/sh\necho reboot >> "%s/calls"\nexit 0\n' "$T" > "$T/bin/reboot"
# the boot state as neptune-bootstate shows it ($T/bootstate)
printf '#!/bin/sh\n[ "$1" = show ] && cat "%s/bootstate"\n' "$T" > "$T/bin/neptune-bootstate"
# neptune-update FILE SHA: recorded; exit code from $T/update-rc
cat > "$T/bin/neptune-update" <<EOF
#!/bin/sh
echo "neptune-update \$1 \$2" >> "$T/calls"
echo "slot b written and verified; reboot to try it"
exit \$(cat "$T/update-rc")
EOF
# mount -t squashfs -o ro,loop FILE DIR: unpacked instead (the laptop's
# unsquashfs); umount DIR empties it
cat > "$T/bin/fake-mount" <<'EOF'
#!/bin/sh
[ "$1 $2 $3 $4" = "-t squashfs -o ro,loop" ] || { echo "mount: $*" >&2; exit 1; }
unsquashfs -q -n -f -d "$6" "$5" > /dev/null 2>&1
EOF
printf '#!/bin/sh\nfind "$1" -mindepth 1 -delete\n' > "$T/bin/fake-umount"
chmod +x "$T/bin/"*
echo "APPS=$T/apps; app_root() { echo /usr/lib/\$1; }; app_sub() { echo \$1; }" > "$T/lib/apps.sh"
echo "SLOT= OTHER=; read_flag() { :; }; flag_for() { :; }" > "$T/lib/slot.sh"
cp "$PKG/lib/plugin-root.sh" "$PKG/lib/printer.sh" "$T/lib/"
# another printer with the device mode's marker and the Neptune's installer
printf 'NAME="Kiln OS"\nVERSION_CODENAME="Neptune4Max"\n' > "$T/os-release"
: > "$T/kiln-device/root-agent"
cp "$OSU" "$T/kiln-device/os-update"
if [ -n "${AD5X_TEST_BB_ROOT:-}" ]; then
	printf '#!/bin/sh\nexec qemu-aarch64-static -L "%s" "%s/bin/busybox" sh "$@"\n' \
		"$AD5X_TEST_BB_ROOT" "$AD5X_TEST_BB_ROOT" > "$T/bin/sh"
	chmod +x "$T/bin/sh"
	sed -i "1s|.*|#!$T/bin/sh|" "$T/kiln-device/os-update"
	echo "under BusyBox ash ($AD5X_TEST_BB_ROOT)"
fi
python3 "$KDEV" json "$HERE/buildroot/board/neptune4max/device.toml" > "$T/device.json"
export KILN_OS_RELEASE=$T/os-release KILN_DEVICE_DIR=$T/kiln-device
export AD5X_LIB=$T/lib PATH="$T/bin:$PATH"
AD5X_PLUGIN_ROOT_OWNER=$(id -u)
export AD5X_PLUGIN_ROOT_OWNER AD5X_PLUGIN_ROOT_RUN=$T/prun
export KILN_DEVICE_JSON=$T/device.json KILN_MOUNT=$T/bin/fake-mount
export KILN_UMOUNT=$T/bin/fake-umount KILN_RUN=$T/run
mkdir -p "$T/run"

# image NAME [ID] [SKIP]: a system image with etc/kiln/device.json for ID
# (neptune4max; "none": no device.json), etc/kiln-version, boot/Image and
# the device tree; SKIP: a file left out
image() {
	local r=$T/images/$1.root id=${2:-neptune4max}
	rm -rf "$r"; mkdir -p "$r/etc/kiln" "$r/boot"
	echo "VERSION=v9.9.9" > "$r/etc/kiln-version"
	echo kernel > "$r/boot/Image"; echo dtb > "$r/boot/n4plus-n4max-v1.1-2.0.dtb"
	case $id in
	none) ;;
	neptune4max) cp "$T/device.json" "$r/etc/kiln/device.json" ;;
	*) python3 "$KDEV" json "$HERE/buildroot/board/$id/device.toml" > "$r/etc/kiln/device.json" ;;
	esac
	[ -n "${3:-}" ] && rm -f "$r/$3"
	mksquashfs "$r" "$T/images/$1.squashfs" -noappend -quiet -comp gzip > /dev/null
}
image good
image ad5x ad5x
image noid none
image noimage neptune4max boot/Image
head -c 4096 /dev/urandom > "$T/images/junk.squashfs"

# The release file's name (docs/releasing.md, "File names"); the old name
# (v1.3.0-rc5 and older) in test_old_name_installs
NEW_NAME=kiln-os-v9.9.9-elegoo-neptune4max-update.squashfs
NAME=$NEW_NAME
setup() {
	rm -rf "$T/data" "$T/calls"; export AD5X_DATA=$T/data
	D=$T/data/ad5x/kiln-update; LOG=$T/data/ad5x/kiln-log/agent.log
	echo ready > "$T/klippy"; echo standby > "$T/print"; echo 0 > "$T/update-rc"
	printf 'SLOT=a\nTRY=\nBOOTCOUNT=0\nRUNNING=a\n' > "$T/bootstate"
	sh "$S68" start > /dev/null
	: > "$T/data/ad5x/os-updates.enable"
	: > "$T/calls"
}
# ask IMAGE [SUM]: the download in klipper's folder, Moonraker's request,
# one agent round
ask() {
	cp "$T/images/$1.squashfs" "$D/$NAME"
	SUM=${2:-$(sha256sum "$D/$NAME" | cut -d' ' -f1)}
	printf '%s\n%s\n' "$NAME" "$SUM" > "$D/install"
	timeout 60 sh "$S68" once || fail "agent stuck or failed"
}
status() { cat "$D/status" 2>/dev/null; }
calls() { cat "$T/calls"; }
updated() { grep -q '^neptune-update ' "$T/calls"; }

test_installs_and_reboots() {
	ask good
	[ "$(status)" = rebooting ] || fail "status: $(status)"
	updated || fail "neptune-update not run"
	# shellcheck disable=SC2046 # the call's words
	set -- $(grep '^neptune-update ' "$T/calls") x x x
	case $2 in "$T/data/ad5x/kiln-stage/"*) ;; *) fail "not the staged copy: $2" ;; esac
	[ "$3" = "$SUM" ] || fail "sha256 passed: $3"
	grep -qx reboot "$T/calls" || fail "no reboot"
	[ ! -e "$D/$NAME" ] && [ ! -e "$D/install" ] || fail "download or request left in klipper's folder"
	[ -z "$(ls "$T/data/ad5x/kiln-stage")" ] || fail "staged copy left: $(ls "$T/data/ad5x/kiln-stage")"
	grep -q "os-update: Kiln OS v9.9.9 for neptune4max" "$LOG" || fail "not logged"
	[ -z "$(ls "$T/run")" ] || fail "mount folder left: $(ls "$T/run")"
}
test_old_name_installs() {
	# a release from before the new names: Moonraker hands over the old name
	NAME=kiln-os-v9.9.9-neptune4max-update.squashfs
	test_installs_and_reboots
	NAME=$NEW_NAME
}
test_off_without_switch() {
	rm "$T/data/ad5x/os-updates.enable"
	ask good
	case $(status) in "refused: Kiln OS updates are off on this printer"*) ;; *) fail "status: $(status)" ;; esac
	! updated && ! grep -qx reboot "$T/calls" || fail "ran: $(calls)"
}
test_switch_link_is_off() {
	rm "$T/data/ad5x/os-updates.enable"
	: > "$T/elsewhere"; ln -s "$T/elsewhere" "$T/data/ad5x/os-updates.enable"
	ask good
	case $(status) in "refused: Kiln OS updates are off"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
}
test_no_installer() {
	mv "$T/kiln-device/os-update" "$T/os-update.away"
	ask good
	mv "$T/os-update.away" "$T/kiln-device/os-update"
	[ "$(status)" = "refused: this image has no installer for Kiln OS updates" ] || fail "status: $(status)"
}
test_wrong_device() {
	ask ad5x
	[ "$(status)" = "refused: this update is for ad5x, this printer is neptune4max: not installed" ] ||
		fail "status: $(status)"
	! updated && ! grep -qx reboot "$T/calls" || fail "ran: $(calls)"
	[ -z "$(ls "$T/run")" ] || fail "mount folder left"
}
test_no_device_id() {
	ask noid
	case $(status) in "refused: this update is for another printer"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
}
test_not_squashfs() {
	ask junk
	case $(status) in "refused: this update is not a system image"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
	[ -z "$(ls "$T/run")" ] || fail "mount folder left"
}
test_not_whole() {
	ask noimage
	[ "$(status)" = "refused: this update is not a whole system image (missing: boot/Image): not installed" ] ||
		fail "status: $(status)"
	! updated || fail "ran"
}
test_update_waiting() {
	printf 'SLOT=a\nTRY=b\nBOOTCOUNT=0\nRUNNING=a\n' > "$T/bootstate"
	ask good
	case $(status) in "refused: an update is waiting for a reboot already (slot b)"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
}
test_tried_slot_not_confirmed() {
	printf 'SLOT=a\nTRY=b\nBOOTCOUNT=1\nRUNNING=b\n' > "$T/bootstate"
	ask good
	case $(status) in "refused: start-up has not finished yet (slot b is tried"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran: the slot that works would be written"
}
test_boot_not_confirmed() {
	printf 'SLOT=b\nTRY=\nBOOTCOUNT=2\nRUNNING=b\n' > "$T/bootstate"
	ask good
	case $(status) in "refused: start-up has not finished yet (this start"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
}
test_not_a_slot() {
	printf 'SLOT=a\nTRY=\nBOOTCOUNT=0\nRUNNING=unknown\n' > "$T/bootstate"
	ask good
	case $(status) in "refused: this printer isn't running from slot A or B"*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
}
test_sha_mismatch() {
	ask good 0000000000000000000000000000000000000000000000000000000000000000
	case $(status) in "failed: the update's install (exit 1)"*) ;; *) fail "status: $(status)" ;; esac
	! updated && ! grep -qx reboot "$T/calls" || fail "ran: $(calls)"
	grep -q "os-update: sha256 mismatch" "$LOG" || fail "not logged"
}
test_write_fails() {
	echo 1 > "$T/update-rc"
	ask good
	case $(status) in "failed: the update's install (exit 1)"*) ;; *) fail "status: $(status)" ;; esac
	! grep -qx reboot "$T/calls" || fail "rebooted"
}
test_refused_while_printing() {
	echo printing > "$T/print"
	ask good
	[ "$(status)" = "refused: a print is running" ] || fail "status: $(status)"
	! updated || fail "ran"
}
test_refused_without_moonraker() {
	rm -f "$T/klippy"
	ask good
	[ "$(status)" = "refused: no answer from Moonraker" ] || fail "status: $(status)"
	! updated || fail "ran"
}
test_bad_name() {
	cp "$T/images/good.squashfs" "$D/system.squashfs"
	printf 'system.squashfs\n%s\n' "$(sha256sum "$D/system.squashfs" | cut -d' ' -f1)" > "$D/install"
	timeout 60 sh "$S68" once
	[ "$(status)" = "failed: bad request" ] || fail "status: $(status)"
	! updated || fail "ran"
}
test_request_link_ignored() {
	cp "$T/images/good.squashfs" "$D/$NAME"
	printf '%s\n%s\n' "$NAME" "$(sha256sum "$D/$NAME" | cut -d' ' -f1)" > "$T/req"
	ln -s "$T/req" "$D/install"
	timeout 60 sh "$S68" once
	[ "$(status)" = "failed: bad request" ] || fail "status: $(status)"
	! updated || fail "ran"
}
test_download_link_refused() {
	ln -s "$T/images/good.squashfs" "$D/$NAME"
	printf '%s\n%s\n' "$NAME" "$(sha256sum "$T/images/good.squashfs" | cut -d' ' -f1)" > "$D/install"
	timeout 60 sh "$S68" once
	[ "$(status)" = "failed: the download is missing or not a plain file" ] || fail "status: $(status)"
	! updated || fail "ran"
}
test_ad5x_zip_name_not_installed() {
	# an AD5X package name reaches the installer, which refuses it
	cp "$T/images/junk.squashfs" "$D/kiln-os-v9.9.9-update.zip"
	printf 'kiln-os-v9.9.9-update.zip\n%s\n' "$(sha256sum "$D/kiln-os-v9.9.9-update.zip" | cut -d' ' -f1)" > "$D/install"
	timeout 60 sh "$S68" once
	case $(status) in refused:*) ;; *) fail "status: $(status)" ;; esac
	! updated || fail "ran"
}
test_installer_usage() {
	local rc=0
	sh "$OSU" > /dev/null 2>&1 || rc=$?
	[ $rc = 2 ] || fail "no arguments: exit $rc"
	rc=0; sh "$OSU" install "$T/images/good.squashfs" nothex > /dev/null 2>&1 || rc=$?
	[ $rc = 1 ] || fail "bad sha256: exit $rc"
	rc=0; sh "$OSU" install "$T/missing" "$(printf '%064d' 0)" > /dev/null 2>&1 || rc=$?
	[ $rc = 1 ] || fail "missing file: exit $rc"
	! updated || fail "ran"
}

for t in test_installs_and_reboots test_old_name_installs test_off_without_switch test_switch_link_is_off \
	test_no_installer test_wrong_device test_no_device_id test_not_squashfs \
	test_not_whole test_update_waiting test_tried_slot_not_confirmed \
	test_boot_not_confirmed test_not_a_slot test_sha_mismatch test_write_fails \
	test_refused_while_printing test_refused_without_moonraker test_bad_name \
	test_request_link_ignored test_download_link_refused \
	test_ad5x_zip_name_not_installed test_installer_usage; do
	T_NAME=$t
	before=$fails
	setup
	$t
	[ $fails = $before ] && echo "ok   $t"
done
echo "Neptune 4 Max OS update tests: $fails failed"
[ $fails = 0 ]
