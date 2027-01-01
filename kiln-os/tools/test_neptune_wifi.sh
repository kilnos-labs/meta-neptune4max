#!/bin/sh
# Laptop test of the Neptune 4 Max's Wi-Fi from the boot partition
# (buildroot/package/neptune4max-system/rootfs/etc/init.d/S39neptune-wifi,
# docs/neptune4max/wifi.md): WIFI_SSID, WIFI_PSK and
# WIFI_COUNTRY in neptune/neptune.conf; the network saved in
# wpa_supplicant.conf by the real ad5x_network.py; the password taken out
# of neptune.conf in place once it is saved. No printer: every path is in
# a temp folder (the script's test overrides), the boot partition is a
# folder that the fake mount links to the mount point, and iw, mount,
# umount and sync are fakes that write down their calls.
# TEST_SH=PROGRAM: the shell that runs the script (default: dash, else sh).
# usage: sh tools/test_neptune_wifi.sh
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
S39=$HERE/buildroot/package/neptune4max-system/rootfs/etc/init.d/S39neptune-wifi
COMMON=$HERE/buildroot/package/neptune4max-system/rootfs/usr/lib/neptune/common.sh
LIB=$HERE/buildroot/package/kiln-system/lib
SH=${TEST_SH:-$(command -v dash || echo sh)}
command -v python3 > /dev/null || { echo "test_neptune_wifi: needs python3"; exit 2; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fails=0
fail() { echo "FAIL $T_NAME: $*"; fails=$((fails + 1)); return 1; }

mkdir -p "$T/bin"
# mount ... DEV DIR: the "partition" folder linked to the mount point;
# refused while $T/no-mount is there
cat > "$T/bin/mount" <<EOF
#!/bin/sh
echo "mount \$*" >> "$T/calls"
[ -f "$T/no-mount" ] && exit 32
for a; do dir=\$a; done
rmdir "\$dir" && ln -s "$T/part" "\$dir"
EOF
cat > "$T/bin/umount" <<EOF
#!/bin/sh
echo "umount \$*" >> "$T/calls"
[ -L "\$1" ] && rm "\$1"
EOF
cat > "$T/bin/iw" <<EOF
#!/bin/sh
echo "iw \$*" >> "$T/calls"
[ ! -f "$T/iw-fails" ]
EOF
printf '#!/bin/sh\nexit 0\n' > "$T/bin/sync"
chmod 755 "$T/bin"/*

FAT=$T/part/neptune/neptune.conf
WPA=$T/data/wpa_supplicant.conf
LOG=$T/data/printer_data/logs/wifi-setup.log

# setup: a printer with the given neptune.conf text on its boot partition
# (\n in the text is a line end), as the preinit leaves it: copied to RAM
setup() {
	rm -rf "$T/part" "$T/run" "$T/data" "$T/calls" "$T/out" "$T/no-mount" "$T/iw-fails"
	mkdir -p "$T/part/neptune" "$T/run/boot" "$T/data"
	: > "$T/calls"
	echo /dev/fake1 > "$T/run/bootpart"
	# shellcheck disable=SC2059
	printf "$1" > "$FAT"
	cp "$FAT" "$T/run/boot/neptune.conf"
}

# One start of the printer: the preinit's copy is the partition's file
# again, then the script
start() {
	cp "$FAT" "$T/run/boot/neptune.conf"
	PATH=$T/bin:$PATH NEPTUNE_COMMON=$COMMON NEPTUNE_WIFI_RUN=$T/run \
		NEPTUNE_WIFI_DATA=$T/data AD5X_LIB=$LIB "$SH" "$S39" start >> "$T/out" 2>&1
}

has() { grep -qF -- "$1" "$2" 2>/dev/null; }
# no_secret WORD: not in the log, the script's output, the partition's
# file, the copy in RAM or a leftover temp file
no_secret() {
	for f in "$LOG" "$T/out" "$FAT" "$T/run/boot/neptune.conf" "$T/run"/neptune.conf.*; do
		[ -f "$f" ] || continue
		has "$1" "$f" && { fail "the password is in ${f#"$T"/}"; return 1; }
	done
	return 0
}
inode() { stat -c %i "$1"; }

BASE='# my printer\nHOSTNAME=max\nKLIPPY_CPU=3\n'

test_no_keys_nothing_done() {
	setup "$BASE"
	before=$(cat "$FAT")
	start || fail "exit status"
	[ ! -e "$WPA" ] || fail "wpa_supplicant.conf made"
	[ ! -e "$LOG" ] || fail "a log written"
	[ ! -s "$T/calls" ] || fail "something was called: $(cat "$T/calls")"
	[ ! -s "$T/out" ] || fail "output: $(cat "$T/out")"
	[ "$(cat "$FAT")" = "$before" ] || fail "neptune.conf changed"
}

test_network_saved_password_removed() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=hunter2-secret\nBOOTLIMIT=3\n"
	ino=$(inode "$FAT"); size=$(wc -c < "$FAT")
	start || fail "exit status"
	has 'ssid="Home"' "$WPA" || fail "no block for the network"
	has 'psk="hunter2-secret"' "$WPA" || fail "the password isn't saved"
	[ "$(stat -c %a "$WPA")" = 600 ] || fail "wpa_supplicant.conf is $(stat -c %a "$WPA")"
	no_secret hunter2-secret
	has '#WIFI_SSID=Home' "$FAT" || fail "WIFI_SSID isn't a comment now"
	grep -qx 'WIFI_PSK=' "$FAT" || fail "no empty WIFI_PSK line"
	grep -q '^WIFI_SSID=' "$FAT" && fail "WIFI_SSID still set"
	for l in '# my printer' 'HOSTNAME=max' 'KLIPPY_CPU=3' 'BOOTLIMIT=3'; do
		grep -qx -- "$l" "$FAT" || fail "line lost: $l"
	done
	[ "$(inode "$FAT")" = "$ino" ] || fail "neptune.conf is a new file (not written in place)"
	[ "$(wc -c < "$FAT")" -ge "$size" ] || fail "neptune.conf got shorter (old bytes left behind)"
	cmp -s "$FAT" "$T/run/boot/neptune.conf" || fail "the copy in RAM isn't the scrubbed file"
	has "mount -t vfat -o rw,iocharset=cp437,flush /dev/fake1" "$T/calls" || fail "no mount of the boot partition"
	has "umount" "$T/calls" || fail "not unmounted"
	[ ! -e "$T/run/bootfs-wifi" ] || fail "the mount point is left"
	has "iw " "$T/calls" && fail "iw called without WIFI_COUNTRY"
	has 'Wi-Fi network "Home" (with a password)' "$LOG" || fail "log: $(cat "$LOG")"
	has "the password is out of neptune/neptune.conf" "$LOG" || fail "log doesn't say the password is out"
	[ "$(ls "$T/data")" = "$(printf 'printer_data\nwpa_supplicant.conf')" ] || fail "other files in the data folder: $(ls "$T/data")"
}

test_next_start_changes_nothing() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=hunter2-secret\n"
	start
	touch -d '2020-01-01' "$WPA" "$FAT" "$LOG"
	: > "$T/calls"
	start || fail "exit status"
	[ "$(stat -c %Y "$WPA")" = "$(date -d 2020-01-01 +%s)" ] || fail "wpa_supplicant.conf written again"
	[ "$(stat -c %Y "$FAT")" = "$(date -d 2020-01-01 +%s)" ] || fail "neptune.conf written again"
	[ "$(stat -c %Y "$LOG")" = "$(date -d 2020-01-01 +%s)" ] || fail "the log written again"
	[ ! -s "$T/calls" ] || fail "something was called: $(cat "$T/calls")"
}

# A network forgotten later (its block gone) doesn't come back as an open
# one from the WIFI_SSID that is left as a comment
test_forgotten_network_stays_gone() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=hunter2-secret\n"
	start
	rm -f "$WPA"
	start
	[ ! -e "$WPA" ] || fail "the network was saved again"
}

test_open_network() {
	setup "${BASE}WIFI_SSID=Cafe guests\n"
	start || fail "exit status"
	has 'ssid="Cafe guests"' "$WPA" || fail "no block"
	has 'key_mgmt=NONE' "$WPA" || fail "not an open network"
	has '#WIFI_SSID=Cafe guests' "$FAT" || fail "WIFI_SSID isn't a comment now"
	has 'Wi-Fi network "Cafe guests" (open)' "$LOG" || fail "log: $(cat "$LOG")"
}

test_odd_characters_and_crlf() {
	# shellcheck disable=SC2016
	setup 'HOSTNAME=max\r\nWIFI_SSID=" My $HOME `net` '"'"'1'"'"' "\r\nWIFI_PSK=" p@ss w\\rd;$(reboot) #x "\r\nKLIPPY_CPU=3\r\n'
	start || fail "exit status"
	# shellcheck disable=SC2016
	has 'ssid=" My $HOME `net` '"'"'1'"'"' "' "$WPA" || fail "the name isn't saved as written: $(grep ssid "$WPA")"
	# shellcheck disable=SC2016
	has 'psk=" p@ss w\rd;$(reboot) #x "' "$WPA" || fail "the password isn't saved as written"
	no_secret 'p@ss w'
	[ "$(grep -c "$(printf '\r')\$" "$FAT")" = 5 ] || fail "CR line ends not kept: $(od -c "$FAT" | head -5)"
	grep -q "^HOSTNAME=max$(printf '\r')\$" "$FAT" || fail "HOSTNAME line changed"
	[ ! -e "$T/reboot" ] || fail "the password was run as a command"
}

test_utf8_name() {
	setup "WIFI_SSID=Caf\303\251 \342\230\225\nWIFI_PSK=p\303\244ssw\303\266rd\n"
	start || fail "exit status"
	has 'ssid=436166c3a920e29895' "$WPA" || fail "the name isn't saved as its bytes: $(grep ssid "$WPA")"
	no_secret "$(printf 'p\303\244ssw')"
}

test_country() {
	setup "${BASE}WIFI_COUNTRY=de\n"
	start || fail "exit status"
	[ "$(cat "$T/calls")" = "iw reg set DE" ] || fail "calls: $(cat "$T/calls")"
	has "country DE set" "$LOG" || fail "log: $(cat "$LOG")"
	[ ! -e "$WPA" ] || fail "a network saved"
	grep -qx 'WIFI_COUNTRY=de' "$FAT" || fail "WIFI_COUNTRY didn't stay"
	# stays through the scrub, and is set at every start
	setup "${BASE}WIFI_COUNTRY=US\nWIFI_SSID=Home\nWIFI_PSK=hunter2-secret\n"
	start; start
	[ "$(grep -c '^iw reg set US$' "$T/calls")" = 2 ] || fail "not set at every start: $(cat "$T/calls")"
	grep -qx 'WIFI_COUNTRY=US' "$FAT" || fail "WIFI_COUNTRY lost in the scrub"
}

test_bad_country() {
	setup "${BASE}WIFI_COUNTRY=Germany\n"
	start || fail "exit status"
	has "iw " "$T/calls" && fail "iw called"
	has "not a two-letter country code" "$LOG" || fail "log: $(cat "$LOG")"
	setup "${BASE}WIFI_COUNTRY=DE\n"
	: > "$T/iw-fails"
	start || fail "exit status when iw fails"
	has "country DE not set" "$LOG" || fail "log: $(cat "$LOG")"
}

test_mount_fails_then_works() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=hunter2-secret\n"
	: > "$T/no-mount"
	start || fail "exit status"
	has 'psk="hunter2-secret"' "$WPA" || fail "the network isn't saved"
	has 'WIFI_PSK=hunter2-secret' "$FAT" || fail "neptune.conf changed without a mount"
	has "could NOT be taken out" "$LOG" || fail "log: $(cat "$LOG")"
	has hunter2-secret "$LOG" && fail "the password is in the log"
	has hunter2-secret "$T/out" && fail "the password is in the output"
	rm -f "$T/no-mount"
	start || fail "exit status"
	has "already saved" "$LOG" || fail "log: $(cat "$LOG")"
	no_secret hunter2-secret
	[ "$(grep -c 'network={' "$WPA")" = 1 ] || fail "the network is in wpa_supplicant.conf twice"
}

test_bad_password_nothing_saved() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=short\n"
	before=$(cat "$FAT")
	start || fail "exit status"
	[ ! -e "$WPA" ] || fail "saved"
	[ "$(cat "$FAT")" = "$before" ] || fail "neptune.conf changed"
	has "mount" "$T/calls" && fail "the boot partition was mounted"
	has "8 to 63 characters" "$LOG" || fail "log: $(cat "$LOG")"
	has "was not saved" "$LOG" || fail "log: $(cat "$LOG")"
}

test_password_without_name() {
	setup "${BASE}WIFI_PSK=hunter2-secret\n"
	before=$(cat "$FAT")
	start || fail "exit status"
	[ ! -e "$WPA" ] || fail "saved"
	[ "$(cat "$FAT")" = "$before" ] || fail "neptune.conf changed"
	has "WIFI_PSK without WIFI_SSID" "$LOG" || fail "log: $(cat "$LOG")"
	has hunter2-secret "$LOG" && fail "the password is in the log"
	return 0
}

test_data_in_ram_keeps_the_file() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=hunter2-secret\n"
	: > "$T/run/data.degraded"
	start || fail "exit status"
	has 'psk="hunter2-secret"' "$WPA" || fail "not saved for this start"
	has 'WIFI_PSK=hunter2-secret' "$FAT" || fail "the password was taken out though /data is in RAM"
	has "mount" "$T/calls" && fail "the boot partition was mounted"
	return 0
}

test_wifi_off_is_said() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=hunter2-secret\n"
	: > "$T/data/wifi.disable"
	start || fail "exit status"
	has "Wi-Fi is off" "$LOG" || fail "log: $(cat "$LOG")"
	has 'ssid="Home"' "$WPA" || fail "not saved"
}

test_password_of_a_saved_network_changed() {
	setup "${BASE}WIFI_SSID=Home\nWIFI_PSK=new-password\n"
	printf 'ctrl_interface=/var/run/wpa_supplicant\nupdate_config=1\n\nnetwork={\n\tssid="Other"\n\tpsk="other-pass"\n}\n\nnetwork={\n\tssid="Home"\n\tpsk="old-password"\n\tpriority=3\n}\n' > "$WPA"
	echo 'MODE=static' > "$T/data/network.conf"
	start || fail "exit status"
	has 'psk="new-password"' "$WPA" || fail "the password isn't changed"
	has old-password "$WPA" && fail "the old password is still there"
	has 'psk="other-pass"' "$WPA" || fail "the other network changed"
	has 'priority=3' "$WPA" || fail "the block's other lines are lost"
	[ "$(grep -c 'network={' "$WPA")" = 2 ] || fail "a block was added"
	[ "$(cat "$T/data/network.conf")" = 'MODE=static' ] || fail "the Ethernet settings changed"
	no_secret new-password
}

test_usage() {
	NEPTUNE_COMMON=$COMMON "$SH" "$S39" > "$T/out" 2>&1 && fail "no argument accepted"
	NEPTUNE_COMMON=$COMMON "$SH" "$S39" stop || fail "stop"
}

for t in test_no_keys_nothing_done test_network_saved_password_removed \
	test_next_start_changes_nothing test_forgotten_network_stays_gone \
	test_open_network test_odd_characters_and_crlf test_utf8_name \
	test_country test_bad_country test_mount_fails_then_works \
	test_bad_password_nothing_saved test_password_without_name \
	test_data_in_ram_keeps_the_file test_wifi_off_is_said \
	test_password_of_a_saved_network_changed test_usage; do
	T_NAME=$t
	before_fails=$fails
	$t
	[ $fails = $before_fails ] && echo "ok   $t"
done
echo "Neptune 4 Max Wi-Fi setup tests: $fails failed"
[ $fails = 0 ]
