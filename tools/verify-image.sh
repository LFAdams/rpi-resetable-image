#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # chk() evaluates its test strings later, on purpose
#
# verify-image.sh -- inspect a built image BEFORE flashing it.
#
# Opens the image read-only (nothing in it is changed) and checks that every
# piece the build is supposed to add is really there: the partition layout,
# both recovery snapshots (root and boot), the hostname, the wired sensor-net
# profile, that no leftovers (package cache, Rust build cache, sensor repo) are
# baked in, and that the SSH keys are intact.
#
# Each check prints one line starting with PASS, FAIL or INFO; the last line
# is a "stat:" summary. A copy of everything goes to a log file in /tmp,
# which is opened in the file manager at the end so it is easy to share.
#
# Usage (as root, from the repo checkout):
#   sudo tools/verify-image.sh [--full] [--hostname NAME] [IMAGE]
#     IMAGE       default: rpi-recovery-build/rpios-recovery.img
#     --hostname  expected hostname (default: sensor-array)
#     --full      also decompress both snapshots and compare them byte-for-byte
#                 with the root and boot partitions (a few minutes; strongest)
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG="rpi-recovery-build/rpios-recovery.img"
WANT_HOST="sensor-array"
FULL=0
while [ $# -gt 0 ]; do
    case "$1" in
        --full) FULL=1 ;;
        --hostname) WANT_HOST="$2"; shift ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) IMG="$1" ;;
    esac
    shift
done

LOG="/tmp/$(date +%F)-verify-image-$(date +%H%M%S).log"
: > "$LOG" && chmod 644 "$LOG"
exec > >(tee -a "$LOG") 2>&1

NP=0; NF=0; NI=0
pass() { echo "PASS: $*"; NP=$((NP + 1)); }
fail() { echo "FAIL: $*"; NF=$((NF + 1)); }
info() { echo "INFO: $*"; NI=$((NI + 1)); }
chk()  { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

# Open the log in the desktop's own file manager (as the desktop user, not
# root). Falls back to just printing the path when there is no desktop.
open_log() {
    local u="${SUDO_USER:-$(id -un)}" uid rt
    uid="$(id -u "$u" 2>/dev/null)" || { echo "INFO: log is at $LOG"; return; }
    rt="/run/user/$uid"
    if [ ! -S "$rt/bus" ]; then echo "INFO: no desktop session; log is at $LOG"; return; fi
    as_user() {
        if [ "$(id -u)" = "$uid" ]; then "$@"
        else sudo -u "$u" env XDG_RUNTIME_DIR="$rt" DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus" \
             DISPLAY="${DISPLAY:-:0}" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}" "$@"; fi
    }
    if as_user timeout 10 gdbus call --session --dest org.freedesktop.FileManager1 \
         --object-path /org/freedesktop/FileManager1 \
         --method org.freedesktop.FileManager1.ShowItems "['file://$LOG']" "" >/dev/null 2>&1; then
        echo "INFO: opened $LOG in the file manager"
    elif as_user timeout 10 xdg-open "$(dirname "$LOG")" >/dev/null 2>&1; then
        echo "INFO: opened $(dirname "$LOG") in the file manager ($LOG)"
    else
        echo "INFO: could not open a file manager; log is at $LOG"
    fi
}

LOOP=""; MNT=""
cleanup() {
    for m in "$MNT/boot" "$MNT/rec" "$MNT/root"; do mountpoint -q "$m" 2>/dev/null && umount "$m"; done
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
    [ -n "$MNT" ] && rm -rf "$MNT"
    LOOP=""; MNT=""
}
finish() {
    cleanup
    echo "stat: $NP passed, $NF failed, $NI info  (image: $IMG)"
    echo "stat: log $LOG"
    # NO_OPEN_LOG=1: a calling script opens its own log instead.
    [ "${NO_OPEN_LOG:-0}" = 1 ] || open_log
    [ "$NF" -eq 0 ]; exit $?
}
trap cleanup EXIT

echo "== verify-image  $(date -Is)  image=$IMG"
[ "$(id -u)" -eq 0 ] || { fail "run as root (sudo)"; finish; }
[ -f "$IMG" ] || { fail "image not found: $IMG"; finish; }
for t in losetup sfdisk blkid zstd sha256sum lsattr findmnt; do
    command -v "$t" >/dev/null || { fail "missing tool $t"; finish; }
done

# ---- layout -------------------------------------------------------------------
IMG_MIB=$(( $(stat -c %s "$IMG") / 1048576 ))
info "image size ${IMG_MIB} MiB"
NPARTS="$(sfdisk -d "$IMG" 2>/dev/null | grep -c '^/.*start=')"
chk "image has exactly 3 partitions" '[ "$NPARTS" = 3 ]'

LOOP="$(losetup -rfP --show "$IMG")" || { fail "cannot attach image"; finish; }
blockdev --rereadpt "$LOOP" 2>/dev/null || true
[ -e "${LOOP}p1" ] || partx -a "$LOOP" 2>/dev/null || true
command -v udevadm >/dev/null && udevadm settle 2>/dev/null
for n in 1 2 3; do
    want=$(case $n in 1) echo bootfs;; 2) echo rootfs;; 3) echo recovery;; esac)
    got="$(blkid -s LABEL -o value "${LOOP}p$n" 2>/dev/null)"
    chk "p$n label is $want" '[ "$got" = "$want" ]'
done
P2MIB=$(( $(cat "/sys/block/${LOOP#/dev/}/${LOOP#/dev/}p2/size") / 2048 ))
P3MIB=$(( $(cat "/sys/block/${LOOP#/dev/}/${LOOP#/dev/}p3/size") / 2048 ))
info "root partition ${P2MIB} MiB, recovery partition ${P3MIB} MiB"

MNT="$(mktemp -d /tmp/verify-image.XXXXXX)"; mkdir -p "$MNT/root" "$MNT/boot" "$MNT/rec"
mount -o ro,noload "${LOOP}p2" "$MNT/root" || { fail "cannot mount root"; finish; }
mount -o ro "${LOOP}p1" "$MNT/boot" || { fail "cannot mount boot"; finish; }
mount -o ro,noload "${LOOP}p3" "$MNT/rec" || { fail "cannot mount recovery"; finish; }
R="$MNT/root"; B="$MNT/boot"

# ---- boot + recovery ----------------------------------------------------------
chk "cmdline.txt boots root=LABEL=rootfs" 'grep -q "root=LABEL=rootfs" "$B/cmdline.txt"'
chk "cmdline.txt has no first-boot auto-resize" '! grep -Eq "init_resize|sys-mods/firstboot" "$B/cmdline.txt"'
chk "config.txt loads the initramfs (auto_initramfs=1)" 'grep -q "^auto_initramfs=1" "$B/config.txt"'
HOOK="$R/etc/initramfs-tools/scripts/init-premount/zz-recovery"
chk "recovery hook present in root" '[ -x "$HOOK" ]'
for f in initramfs_2712 initramfs8; do
    if [ -f "$B/$f" ]; then
        chk "$f is newer than the recovery hook" '[ "$B/$f" -nt "$HOOK" ]'
        if command -v lsinitramfs >/dev/null; then
            chk "$f contains the recovery hook" 'lsinitramfs "$B/$f" 2>/dev/null | grep -q "init-premount/zz-recovery"'
        fi
    fi
done
chk "CM5 initramfs (initramfs_2712) exists" '[ -f "$B/initramfs_2712" ]'
chk "recovery holds root.img.zst" '[ -s "$MNT/rec/root.img.zst" ]'
chk "root snapshot passes its integrity check (zstd -t)" 'zstd -qt "$MNT/rec/root.img.zst"'
if [ -f "$MNT/rec/boot.img.zst" ]; then
    pass "recovery holds a whole-boot-partition snapshot (reset restores all of p1)"
    chk "boot snapshot passes its integrity check (zstd -t)" 'zstd -qt "$MNT/rec/boot.img.zst"'
    P1BYTES="$(blockdev --getsize64 "${LOOP}p1")"
    chk "boot snapshot size record matches p1 (${P1BYTES} bytes)" '[ "$(cat "$MNT/rec/boot.img.size" 2>/dev/null)" = "$P1BYTES" ]'
else
    info "no whole-boot snapshot: this image resets only the files in recovery:/boot on p1"
fi
if [ "$FULL" = 1 ]; then
    echo "INFO: comparing snapshots with the partitions byte-for-byte (takes a few minutes)..."
    chk "root snapshot is identical to the shipped root partition" 'zstd -dc "$MNT/rec/root.img.zst" | cmp -s - "${LOOP}p2"'
    if [ -f "$MNT/rec/boot.img.zst" ]; then
        chk "boot snapshot is identical to the shipped boot partition" 'zstd -dc "$MNT/rec/boot.img.zst" | cmp -s - "${LOOP}p1"'
    fi
else
    info "byte-for-byte snapshot comparison skipped (add --full)"
fi

# ---- identity -----------------------------------------------------------------
HN="$(cat "$R/etc/hostname" 2>/dev/null)"
chk "hostname is '$WANT_HOST' (it is the array name in the data)" '[ "$HN" = "$WANT_HOST" ]'
chk "/etc/hosts maps 127.0.1.1 to the hostname" 'grep -Eq "^127\.0\.1\.1[[:space:]]+$WANT_HOST\$" "$R/etc/hosts"'
USERS="$(awk -F: '$3>=1000 && $3<60000 {print $1}' "$R/etc/passwd" | tr '\n' ' ')"
info "login users in image: ${USERS:-none}"
chk "timezone is America/New_York (display only; logger stays UTC)" '[ "$(readlink "$R/etc/localtime")" = /usr/share/zoneinfo/America/New_York ]'

# ---- stock-like: nothing extra baked in ---------------------------------------
NDEB="$(find "$R/var/cache/apt/archives" -maxdepth 1 -name '*.deb' 2>/dev/null | wc -l)"
chk "no leftover .deb files in the apt cache" '[ "$NDEB" = 0 ]'
chk "no Rust build cache in /root/.cargo" '[ ! -e "$R/root/.cargo" ]'
chk "no Rust toolchain left in the image" '[ ! -e "$R/usr/bin/rustc" ] && [ ! -e "$R/usr/bin/cargo" ]'
for x in var/lib/sensorarray var/lib/grafana etc/grafana etc/mosquitto etc/sensorarray; do
    chk "no /$x (the installer under test creates it)" '[ ! -e "$R/$x" ]'
done
REPO_FOUND="$(find "$R/home" -maxdepth 2 -name feed_bin_sensor_array 2>/dev/null | head -n1)"
chk "image ships WITHOUT the sensor repo (always cloned fresh)" '[ -z "$REPO_FOUND" ]'
chk "config.txt has no extra I2C buses (installer adds them)" '! grep -q "i2c-gpio" "$B/config.txt"'

# ---- wired sensor-net (test convenience) -----------------------------------
NMF="$R/etc/NetworkManager/system-connections/sensornet-lan.nmconnection"
if [ ! -f "$NMF" ]; then
    info "no sensornet-lan profile (built with SENSORNET_LAN=0: stock wired behaviour)"
else
    pass "sensornet-lan profile present"
    chk "sensornet-lan profile is mode 600, owned by root" '[ "$(stat -c "%a %u %g" "$NMF")" = "600 0 0" ]'
    chk "sensornet-lan: IPv4 never the default route" 'awk "/^\[ipv4\]/{s=1;next} /^\[/{s=0} s" "$NMF" | grep -q "^never-default=true"'
    chk "sensornet-lan: IPv4 ignores the router DNS" 'awk "/^\[ipv4\]/{s=1;next} /^\[/{s=0} s" "$NMF" | grep -q "^ignore-auto-dns=true"'
    chk "sensornet-lan: IPv6 never the default route" 'awk "/^\[ipv6\]/{s=1;next} /^\[/{s=0} s" "$NMF" | grep -q "^never-default=true"'
    info "sensornet-lan: $(grep -E '^(interface-name|method|address1)=' "$NMF" | tr '\n' ' ')"
    chk "no auto 'Wired connection 1' for the sensor-net port" 'grep -q "^no-auto-default=" "$R/etc/NetworkManager/conf.d/90-sensornet-no-auto-default.conf"'
fi
if [ -f "$R/etc/NetworkManager/system-connections/preconfigured.nmconnection" ]; then
    info "Wi-Fi profile 'preconfigured' present"
else
    info "no Wi-Fi profile baked in"
fi

# ---- SSH keys -----------------------------------------------------------------
for h in "$R"/home/* "$R/root"; do
    [ -d "$h/.ssh" ] || continue
    while IFS= read -r -d '' k; do
        rel="${k#"$R"}"
        if [ -s "$k" ] && [ -z "$(tr -d '\000' < "$k" | head -c 1)" ]; then
            fail "$rel is all zero bytes (damaged key)"
        elif grep -q 'PRIVATE KEY-----' "$k" 2>/dev/null; then
            if command -v ssh-keygen >/dev/null && ssh-keygen -l -f "$k" </dev/null >/dev/null 2>&1; then
                pass "$rel is a readable private key"
            elif grep -q ENCRYPTED "$k"; then
                info "$rel is passphrase-protected (not checked)"
            else
                fail "$rel looks like a private key but cannot be read"
            fi
        fi
    done < <(find "$h/.ssh" -type f -print0)
done

finish
