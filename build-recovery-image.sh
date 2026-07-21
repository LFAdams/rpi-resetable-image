#!/usr/bin/env bash
#
# build-recovery-image.sh
#
# Downloads the latest Raspberry Pi OS (Lite, arm64 by default) and produces a
# new image with a third "recovery" partition. The recovery partition holds a
# pristine, compressed snapshot of the root filesystem. A single command on the
# running system --  `reset-to-stock` -- reboots into the initramfs, restores
# root from that snapshot, and boots back into a factory-fresh install.
#
# Layout of the produced image:
#   p1  bootfs    FAT32   normal boot + recovery initramfs   (NOT restored)
#   p2  rootfs    ext4    the OS (grown by ROOT_GROW_MB)      (restored target)
#   p3  recovery  ext4    root.img.zst pristine snapshot      (read-only source)
#
# Run as root. Best run on a 64-bit Raspberry Pi OS host (arm64): the initramfs
# chroot is then native and no qemu is needed. It also works on an x86_64 host
# (Arch etc.), which additionally requires qemu-aarch64-static + binfmt.
#
# ---------------------------------------------------------------------------
# Host requirements:
#   Raspberry Pi OS (64-bit) / Debian:
#     sudo apt install curl xz-utils zstd parted e2fsprogs dosfstools \
#                      zerofree util-linux openssl
#   Arch (x86_64 host, cross-build):
#     sudo pacman -S curl xz zstd parted e2fsprogs dosfstools zerofree \
#                    util-linux openssl qemu-user-static qemu-user-static-binfmt
#
# qemu-aarch64-static is ONLY needed when the host is not arm64. On a Pi it is
# not used at all.
# ---------------------------------------------------------------------------

set -euo pipefail

# ----------------------------- configuration -------------------------------
# Which Raspberry Pi OS variant to base on. Options that expose a _latest URL:
#   raspios_lite_arm64   (default, headless)
#   raspios_arm64        (with desktop)
#   raspios_full_arm64   (desktop + recommended software)
RPIOS_VARIANT="${RPIOS_VARIANT:-raspios_lite_arm64}"

# Megabytes to add to the root partition (auto-resize is disabled, so this is
# the usable headroom the OS gets). 4096 -> roughly a 6-7 GB root for Lite.
ROOT_GROW_MB="${ROOT_GROW_MB:-4096}"

# Size of the recovery partition. Must comfortably hold the compressed root
# snapshot (Lite compresses to well under 1 GB). 2048 is a safe default.
RECOVERY_SIZE_MB="${RECOVERY_SIZE_MB:-2048}"

# zstd compression level for the snapshot (1-19). Higher = smaller + slower.
ZSTD_LEVEL="${ZSTD_LEVEL:-15}"

# Account + hostname baked into the IMAGE (and therefore into the recovery
# snapshot, so they survive `reset-to-stock`). Anything left empty is prompted
# for interactively when the script runs on a terminal.
#   NOTE: use NEW_HOSTNAME, not HOSTNAME -- HOSTNAME is a shell builtin already
#   set to the build host's name, so ${HOSTNAME:-} would not be empty.
USERNAME="${USERNAME:-}"
PASSWORD="${PASSWORD:-}"              # plaintext; hashed inside the image
NEW_HOSTNAME="${NEW_HOSTNAME:-}"     # e.g. feedbin-cm5; blank keeps 'raspberrypi'
ENABLE_SSH="${ENABLE_SSH:-1}"        # 1 -> enable sshd inside the image

# Localisation baked into the image. RPi OS ships GB defaults, so on a US
# machine the console keyboard and clock are wrong until changed -- these fix
# that from first boot, and survive reset-to-stock.
LOCALE="${LOCALE:-en_US.UTF-8}"          # UTF-8 locale
TIMEZONE="${TIMEZONE:-America/New_York}" # IANA tz (Athens GA is US Eastern)
KEYMAP="${KEYMAP:-us}"                   # console/X keyboard layout

# Where to work / output.
WORKDIR="${WORKDIR:-$PWD/rpi-recovery-build}"
OUTPUT="${OUTPUT:-$WORKDIR/rpios-recovery.img}"

# Skip download by pointing at an already-downloaded .img.xz (great on a slow
# link -- fetch it once with a browser/wget, then reuse it every build):
#   IMAGE_XZ=/path/to/raspios.img.xz sudo -E bash build-recovery-image.sh
IMAGE_XZ="${IMAGE_XZ:-}"
# Or override the download URL explicitly (skips the _latest redirect):
IMAGE_URL="${IMAGE_URL:-}"

# The _latest redirect lives at the ROOT of the download host, not under the
# variant directory.
LATEST_URL="${IMAGE_URL:-https://downloads.raspberrypi.com/${RPIOS_VARIANT}_latest}"

# ------------------------------- helpers -----------------------------------
log()  { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

LOOPDEV=""
MNT_ROOT=""
MNT_REC=""
cleanup() {
    set +e
    if [ -n "$MNT_ROOT" ]; then
        # Deepest first; bind mounts must go before the rootfs itself, or the
        # rootfs unmount fails with "target is busy".
        for m in run sys proc dev boot/firmware; do
            mountpoint -q "$MNT_ROOT/$m" && umount "$MNT_ROOT/$m" 2>/dev/null
            mountpoint -q "$MNT_ROOT/$m" && umount -l "$MNT_ROOT/$m" 2>/dev/null
        done
        mountpoint -q "$MNT_ROOT" && umount "$MNT_ROOT" 2>/dev/null
        mountpoint -q "$MNT_ROOT" && umount -l "$MNT_ROOT" 2>/dev/null
    fi
    if [ -n "$MNT_REC" ]; then
        mountpoint -q "$MNT_REC" && umount "$MNT_REC" 2>/dev/null
        mountpoint -q "$MNT_REC" && umount -l "$MNT_REC" 2>/dev/null
    fi
    [ -n "$LOOPDEV" ] && losetup -d "$LOOPDEV" 2>/dev/null
}
trap cleanup EXIT

[ "$(id -u)" -eq 0 ] || die "Run as root (needs losetup, mount, chroot)."

for t in curl xz zstd parted mkfs.ext4 e2fsck resize2fs zerofree losetup blkid; do
    command -v "$t" >/dev/null 2>&1 || die "Missing required tool: $t"
done

# The target rootfs is arm64. On an arm64 host (a Pi) the chroot is native;
# on any other host we need qemu-user + binfmt registered for aarch64.
NEED_QEMU=0
if [ "$(uname -m)" != "aarch64" ]; then
    NEED_QEMU=1
    command -v qemu-aarch64-static >/dev/null 2>&1 \
        || die "Host is $(uname -m), not arm64: install qemu-user-static + qemu-user-static-binfmt."
    log "Non-arm64 host detected; will use qemu-aarch64-static for the chroot."
else
    log "arm64 host (Raspberry Pi OS) detected; native chroot, no qemu needed."
fi

# ---------------------- interactive configuration --------------------------
# Prompt for anything not passed via env, but only on a real terminal so
# automated/piped builds stay non-interactive. (Prompts use stdin, which is
# still the terminal even when stdout is piped to `tee`.)
if [ -t 0 ]; then
    if [ -z "$USERNAME" ]; then
        read -rp "Username to create [Enter for none]: " USERNAME
    fi
    if [ -n "$USERNAME" ] && [ -z "$PASSWORD" ]; then
        while :; do
            read -rsp "Password for '$USERNAME': " PASSWORD; echo
            read -rsp "Confirm password: " _pw2; echo
            if [ -z "$PASSWORD" ]; then echo "  Password cannot be empty."; continue; fi
            [ "$PASSWORD" = "$_pw2" ] && break
            echo "  Passwords did not match, try again."
        done
        unset _pw2
    fi
    if [ -z "$NEW_HOSTNAME" ]; then
        read -rp "Hostname [Enter to keep 'raspberrypi']: " NEW_HOSTNAME
    fi
    # Light sanitise: hostnames allow letters, digits and hyphens only.
    if [ -n "$NEW_HOSTNAME" ]; then
        _clean="$(printf '%s' "$NEW_HOSTNAME" | tr -cd 'A-Za-z0-9-')"
        if [ "$_clean" != "$NEW_HOSTNAME" ]; then
            warn "Hostname sanitised to '$_clean'."
            NEW_HOSTNAME="$_clean"
        fi
        unset _clean
    fi
    # Localisation: current value shown as default, Enter accepts it.
    read -rp "Locale [$LOCALE]: " _v;          LOCALE="${_v:-$LOCALE}"
    read -rp "Timezone [$TIMEZONE]: " _v;       TIMEZONE="${_v:-$TIMEZONE}"
    read -rp "Keyboard layout [$KEYMAP]: " _v;  KEYMAP="${_v:-$KEYMAP}"
    unset _v
fi

if [ "$ENABLE_SSH" = "1" ] && [ -z "$USERNAME" ]; then
    warn "SSH will be enabled but no user is being created -- you may be unable to log in."
fi

mkdir -p "$WORKDIR"
cd "$WORKDIR"

# ---------------------- 1. obtain + verify the image -----------------------
if [ -n "$IMAGE_XZ" ]; then
    [ -f "$IMAGE_XZ" ] || die "IMAGE_XZ set but file not found: $IMAGE_XZ"
    XZ_NAME="$IMAGE_XZ"
    log "Using pre-downloaded image: $XZ_NAME"
    if [ -f "${XZ_NAME}.sha256" ]; then
        EXPECTED="$(awk '{print $1}' "${XZ_NAME}.sha256")"
        ACTUAL="$(sha256sum "$XZ_NAME" | awk '{print $1}')"
        [ "$EXPECTED" = "$ACTUAL" ] || die "sha256 mismatch: expected $EXPECTED got $ACTUAL"
        log "Checksum OK."
    else
        warn "No ${XZ_NAME}.sha256 alongside the image; skipping checksum."
    fi
else
    log "Resolving latest ${RPIOS_VARIANT} image..."
    REAL_URL="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$LATEST_URL")" \
        || die "Could not resolve $LATEST_URL (network / variant name?)"
    XZ_NAME="$(basename "$REAL_URL")"
    log "Latest image: $XZ_NAME"

    if [ ! -f "$XZ_NAME" ]; then
        log "Downloading image (~1 GB, slow links may take a while)..."
        curl -fSL -C - -o "$XZ_NAME" "$REAL_URL"   # -C - resumes a partial file
    fi
    log "Fetching + checking sha256..."
    if curl -fSL -o "${XZ_NAME}.sha256" "${REAL_URL}.sha256"; then
        EXPECTED="$(awk '{print $1}' "${XZ_NAME}.sha256")"
        ACTUAL="$(sha256sum "$XZ_NAME" | awk '{print $1}')"
        [ "$EXPECTED" = "$ACTUAL" ] || die "sha256 mismatch: expected $EXPECTED got $ACTUAL"
        log "Checksum OK."
    else
        warn "Could not fetch checksum; skipping verification."
    fi
fi

# ----------------------------- 2. decompress -------------------------------
log "Decompressing to $OUTPUT ..."
xz -dc "$XZ_NAME" > "$OUTPUT"

# --------------------- 3. grow image + repartition -------------------------
# Read current p2 (root) end in MiB via parted machine-readable output.
p2_end_mib="$(parted -sm "$OUTPUT" unit MiB print \
    | awk -F: '$1=="2"{gsub(/MiB/,"",$3); print int($3)}')"
[ -n "$p2_end_mib" ] || die "Could not read partition 2 geometry."

new_p2_end=$(( p2_end_mib + ROOT_GROW_MB ))
new_p3_end=$(( new_p2_end + RECOVERY_SIZE_MB ))

log "Growing image file to $(( new_p3_end + 8 )) MiB ..."
truncate -s "$(( (new_p3_end + 8) * 1024 * 1024 ))" "$OUTPUT"

log "Resizing root (p2) -> ${new_p2_end} MiB and creating recovery (p3)..."
parted -s "$OUTPUT" unit MiB \
    resizepart 2 "${new_p2_end}" \
    mkpart primary ext4 "${new_p2_end}" "${new_p3_end}"

# ----------------------- 4. attach loop + grow fs --------------------------
LOOPDEV="$(losetup -fP --show "$OUTPUT")"
log "Loop device: $LOOPDEV"
P1="${LOOPDEV}p1"; P2="${LOOPDEV}p2"; P3="${LOOPDEV}p3"
udevadm settle 2>/dev/null || sleep 1

log "Growing root filesystem to fill p2..."
e2fsck -fy "$P2" || true
resize2fs "$P2"

log "Formatting recovery partition (p3)..."
mkfs.ext4 -q -L recovery "$P3"

# --------------------- 5. mount root + inject recovery ---------------------
MNT_ROOT="$WORKDIR/mnt-root"
mkdir -p "$MNT_ROOT"
mount "$P2" "$MNT_ROOT"
mount "$P1" "$MNT_ROOT/boot/firmware"

log "Injecting recovery machinery into root filesystem..."

# 5a. The one-command reset tool.
install -d -m 0755 "$MNT_ROOT/usr/local/sbin"
cat > "$MNT_ROOT/usr/local/sbin/reset-to-stock" <<'EOS'
#!/usr/bin/env bash
# Flag the initramfs to restore the pristine root snapshot on next boot.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo."; exit 1; }
BOOT=/boot/firmware
[ -d "$BOOT" ] || BOOT=/boot
cat <<'MSG'
This will WIPE the current root filesystem and restore the factory snapshot.
All changes, installed packages, and data on / will be lost.
MSG
read -rp "Type STOCK to continue: " ans
[ "$ans" = "STOCK" ] || { echo "Aborted."; exit 1; }
touch "$BOOT/.restore-stock"
sync
echo "Rebooting into recovery..."
systemctl reboot
EOS
chmod 0755 "$MNT_ROOT/usr/local/sbin/reset-to-stock"

# 5b. initramfs hook: pull the tools we need into the initramfs image.
install -d -m 0755 "$MNT_ROOT/etc/initramfs-tools/hooks"
cat > "$MNT_ROOT/etc/initramfs-tools/hooks/zz-recovery" <<'EOS'
#!/bin/sh
set -e
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac
. /usr/share/initramfs-tools/hook-functions
copy_exec /usr/bin/zstd     /usr/bin
copy_exec /sbin/e2fsck      /sbin
copy_exec /sbin/resize2fs   /sbin
# real coreutils dd/cat/sync so we do not depend on busybox quirks
for b in dd cat sync sleep; do
    p="$(command -v "$b" || true)"
    [ -n "$p" ] && copy_exec "$p" /bin || true
done
EOS
chmod 0755 "$MNT_ROOT/etc/initramfs-tools/hooks/zz-recovery"

# 5c. init-premount script: the actual restore, run before root is mounted.
install -d -m 0755 "$MNT_ROOT/etc/initramfs-tools/scripts/init-premount"
cat > "$MNT_ROOT/etc/initramfs-tools/scripts/init-premount/zz-recovery" <<'EOS'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac
. /scripts/functions

# Give udev time to populate /dev and blkid's view of labels; early initramfs
# often has neither ready, which made label lookups silently return nothing.
wait_for_udev 10 2>/dev/null || sleep 3

# Find a device by label robustly: blkid -L, then a filesystem scan fallback.
find_label() {
    _d="$(blkid -L "$1" 2>/dev/null || true)"
    [ -n "$_d" ] && { echo "$_d"; return 0; }
    blkid 2>/dev/null | sed -n "s/^\([^:]*\):.*LABEL=\"$1\".*/\1/p" | head -n1
}

BOOTDEV="$(find_label bootfs)"
[ -n "$BOOTDEV" ] || exit 0
mkdir -p /rec-boot
mount -t vfat -o rw "$BOOTDEV" /rec-boot 2>/dev/null || exit 0

# Breadcrumb so we can tell from a booted system that the hook actually ran.
echo "zz-recovery ran: $(cat /proc/uptime 2>/dev/null)" > /rec-boot/.recovery-ran 2>/dev/null || true

if [ ! -f /rec-boot/.restore-stock ]; then
    umount /rec-boot 2>/dev/null || true
    exit 0
fi

log_begin_msg "RECOVERY: restoring factory root filesystem"

RECDEV="$(find_label recovery)"
ROOTDEV="$(resolve_device "${ROOT}" 2>/dev/null || true)"
# root= is now LABEL=rootfs; resolve_device may not handle LABEL= this early.
[ -n "$ROOTDEV" ] && [ -e "$ROOTDEV" ] || ROOTDEV="$(find_label rootfs)"

# Transient failure to find devices: keep the flag and retry next boot rather
# than silently giving up.
if [ -z "$RECDEV" ] || [ -z "$ROOTDEV" ] || [ ! -e "$ROOTDEV" ]; then
    log_failure_msg "RECOVERY: could not locate recovery/root devices; will retry next boot"
    echo "FAIL: RECDEV=[$RECDEV] ROOTDEV=[$ROOTDEV] ROOT=[$ROOT]" >> /rec-boot/.recovery-ran 2>/dev/null || true
    umount /rec-boot 2>/dev/null || true
    exit 0
fi

mkdir -p /rec
mount -t ext4 -o ro "$RECDEV" /rec 2>/dev/null \
    || { log_failure_msg "RECOVERY: cannot mount recovery"; umount /rec-boot 2>/dev/null || true; exit 0; }

if [ ! -f /rec/root.img.zst ]; then
    log_failure_msg "RECOVERY: snapshot missing"
    rm -f /rec-boot/.restore-stock; umount /rec /rec-boot 2>/dev/null || true
    exit 0
fi

# Verify the snapshot BEFORE touching root. A corrupt snapshot must never be
# streamed over a working root filesystem. On failure we clear the flag and let
# the existing (old) root boot -- reset failed loudly, but the box still works.
log_begin_msg "RECOVERY: verifying snapshot integrity"
if ! zstd -t /rec/root.img.zst >/dev/null 2>&1; then
    log_failure_msg "RECOVERY: snapshot FAILED integrity check -- aborting, keeping current root"
    rm -f /rec-boot/.restore-stock
    sync
    umount /rec 2>/dev/null || true
    umount /rec-boot 2>/dev/null || true
    exit 0
fi
log_end_msg

# Stream the pristine image straight onto the (unmounted) root block device.
zstd -dc /rec/root.img.zst > "$ROOTDEV"
sync
e2fsck -fy "$ROOTDEV" || true
resize2fs "$ROOTDEV" || true   # grow restored fs to fill the partition
sync

rm -f /rec-boot/.restore-stock
sync
umount /rec 2>/dev/null || true
umount /rec-boot 2>/dev/null || true
log_end_msg
EOS
chmod 0755 "$MNT_ROOT/etc/initramfs-tools/scripts/init-premount/zz-recovery"

# 5d. Convert root/boot references from PARTUUID to LABEL, and remove the stock
#     first-boot auto-resize (it would grow p2 over our p3). Enable
#     auto_initramfs so firmware loads our initrd.
#
#     WHY LABELS: a raw-image restore carries the fstab from the BUILD host, but
#     PARTUUIDs come from the disk it was FLASHED to -- so after reset-to-stock
#     the snapshot's PARTUUIDs would not match this eMMC and boot drops to
#     emergency mode. Labels (bootfs/rootfs) are identical on every device, so
#     they survive any flash + restore. This is the fix for that bug.
CMDLINE="$MNT_ROOT/boot/firmware/cmdline.txt"
CONFIG="$MNT_ROOT/boot/firmware/config.txt"
if [ -f "$CMDLINE" ]; then
    sed -i 's# init=/usr/lib/raspberrypi-sys-mods/firstboot##g; s# init=/usr/lib/raspi-config/init_resize\.sh##g' "$CMDLINE"
    # root=PARTUUID=xxxx-02  ->  root=LABEL=rootfs
    sed -i 's#root=PARTUUID=[^ ]*#root=LABEL=rootfs#' "$CMDLINE"
fi
# /etc/fstab: swap the root/boot PARTUUID rows for label rows (match by
# mountpoint so it's robust regardless of the disk id in the image).
FSTAB="$MNT_ROOT/etc/fstab"
if [ -f "$FSTAB" ]; then
    awk '
        $2=="/boot/firmware" && $1 ~ /^PARTUUID=/ { $1="LABEL=bootfs" }
        $2=="/"              && $1 ~ /^PARTUUID=/ { $1="LABEL=rootfs" }
        { print }
    ' "$FSTAB" > "$FSTAB.tmp" && mv "$FSTAB.tmp" "$FSTAB"
fi
if [ -f "$CONFIG" ] && ! grep -q '^auto_initramfs=1' "$CONFIG"; then
    printf '\n# Load initramfs (recovery mechanism)\nauto_initramfs=1\n' >> "$CONFIG"
fi

# 5e. Hostname baked into the root filesystem (survives reset-to-stock). The
#     user account and SSH are set up in the chroot below so they also land in
#     the snapshot -- the old userconf.txt / boot 'ssh' file approach did NOT
#     survive a reset, since reset only restores root.
if [ -n "$NEW_HOSTNAME" ]; then
    log "Setting hostname to '$NEW_HOSTNAME'..."
    echo "$NEW_HOSTNAME" > "$MNT_ROOT/etc/hostname"
    if grep -q '^127\.0\.1\.1' "$MNT_ROOT/etc/hosts" 2>/dev/null; then
        sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$NEW_HOSTNAME/" "$MNT_ROOT/etc/hosts"
    else
        printf '127.0.1.1\t%s\n' "$NEW_HOSTNAME" >> "$MNT_ROOT/etc/hosts"
    fi
fi

# 5f. Preinstall tooling + generate the initramfs inside the target rootfs.
log "Preinstalling tools, provisioning user, building initramfs (chroot)..."
if [ "$NEED_QEMU" -eq 1 ]; then
    cp "$(command -v qemu-aarch64-static)" "$MNT_ROOT/usr/bin/"
fi
mount --bind /dev  "$MNT_ROOT/dev"
mount --bind /proc "$MNT_ROOT/proc"
mount --bind /sys  "$MNT_ROOT/sys"
mount --bind /run  "$MNT_ROOT/run" 2>/dev/null || true

# These are read inside the chroot (chroot inherits the exported environment).
export USERNAME PASSWORD ENABLE_SSH LOCALE TIMEZONE KEYMAP

chroot "$MNT_ROOT" /bin/bash -e <<'CHROOT'
# chroot inherits the caller's PATH, and Arch hosts often omit sbin dirs for
# non-login shells -- which makes useradd/update-initramfs "command not found".
# Pin a Debian-correct PATH explicitly.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
# initramfs-tools + zstd + busybox may already be present; ensure them.
if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq || true
    apt-get install -y --no-install-recommends initramfs-tools zstd busybox || true
fi
KVER="$(ls /lib/modules 2>/dev/null | sort -V | tail -1)"
command -v update-initramfs >/dev/null 2>&1 \
    || { echo "FATAL: update-initramfs not found in chroot (PATH/initramfs-tools problem)" >&2; exit 1; }

# Regenerate the initramfs for ALL installed kernels. CRITICAL: the CM5 (and
# any BCM2712 Pi) boots /boot/firmware/initramfs_2712, which is a DIFFERENT file
# from initramfs8. Building only one kernel (-k "$KVER") left the CM5's
# initramfs as the stale base-image version, so the recovery hook never ran.
# Delete existing initrds first so -c does a clean rebuild instead of skipping.
rm -f /boot/initrd.img-* 2>/dev/null || true
update-initramfs -c -k all 2>/dev/null || update-initramfs -u -k all || update-initramfs -u

# raspi-firmware copies /boot/initrd.img-* onto /boot/firmware/initramfs{8,_2712}
# via a post-update hook. Confirm the firmware initramfs the Pi actually loads is
# NEWER than our hook -- if any is older, it's stale and recovery would silently
# not run (this exact bug shipped once). Fail the build rather than ship it.
HOOK=/etc/initramfs-tools/scripts/init-premount/zz-recovery
for f in /boot/firmware/initramfs8 /boot/firmware/initramfs_2712; do
    [ -f "$f" ] || continue
    if [ "$f" -ot "$HOOK" ]; then
        echo "FATAL: $f is older than the recovery hook -- stale initramfs, recovery would not run" >&2
        exit 1
    fi
done
# The recovery mechanism lives in the initramfs -- no initrd, no recovery.
ls /boot/firmware/initramfs* >/dev/null 2>&1 \
    || { echo "FATAL: no firmware initramfs was produced; recovery would not work" >&2; exit 1; }

# --- Localisation (baked in, survives reset). RPi OS defaults to GB. ---------
# Locale
if [ -n "${LOCALE:-}" ]; then
    printf '%s UTF-8\n' "$LOCALE" > /etc/locale.gen
    locale-gen "$LOCALE" >/dev/null 2>&1 || locale-gen >/dev/null 2>&1 || true
    update-locale LANG="$LOCALE" LC_ALL="$LOCALE" >/dev/null 2>&1 || true
    echo "Locale: $LOCALE"
fi
# Timezone
if [ -n "${TIMEZONE:-}" ] && [ -f "/usr/share/zoneinfo/$TIMEZONE" ]; then
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    echo "$TIMEZONE" > /etc/timezone
    dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true
    echo "Timezone: $TIMEZONE"
elif [ -n "${TIMEZONE:-}" ]; then
    echo "WARNING: unknown timezone '$TIMEZONE'; leaving default" >&2
fi
# Console / X keyboard layout (system default). The DESKTOP session layout is
# seeded separately AFTER the user is created (see below) -- it lives in the
# user's home and does not inherit from /etc/default/keyboard.
if [ -n "${KEYMAP:-}" ]; then
    cat > /etc/default/keyboard <<KBD
XKBMODEL="pc105"
XKBLAYOUT="$KEYMAP"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
KBD
    dpkg-reconfigure -f noninteractive keyboard-configuration >/dev/null 2>&1 || true
    echo "Keyboard (console): $KEYMAP"
fi

# Create the primary user, baked into the snapshot so it survives reset.
if [ -n "${USERNAME:-}" ]; then
    command -v useradd >/dev/null 2>&1 \
        || { echo "FATAL: useradd not found in chroot (PATH problem)" >&2; exit 1; }
    if ! id "$USERNAME" >/dev/null 2>&1; then
        useradd -m -s /bin/bash "$USERNAME"
    fi
    if [ -n "${PASSWORD:-}" ]; then
        printf '%s:%s\n' "$USERNAME" "$PASSWORD" | chpasswd
    fi
    for g in adm dialout cdrom sudo audio video plugdev games users \
             input render netdev gpio i2c spi lpadmin; do
        if getent group "$g" >/dev/null 2>&1; then
            usermod -aG "$g" "$USERNAME" || true
        fi
    done
    echo "Created user: $USERNAME"

    # Seed the DESKTOP session keyboard layout (separate from /etc/default/
    # keyboard, and not inherited from it -- this is why the console can be 'us'
    # while the desktop types GB). Cover both Wayland stacks and X11 so it's
    # correct regardless of what Trixie's desktop uses. Runs here because the
    # user's home must exist first.
    if [ -n "${KEYMAP:-}" ]; then
        UHOME="$(getent passwd "$USERNAME" | cut -d: -f6)"
        UHOME="${UHOME:-/home/$USERNAME}"
        install -d -m 0755 "$UHOME/.config" "$UHOME/.config/labwc" "$UHOME/.config/autostart"

        # wayfire (RPi OS default desktop): [input] xkb_layout
        WF="$UHOME/.config/wayfire.ini"
        if [ -f "$WF" ] && grep -q '^\[input\]' "$WF"; then
            if grep -q '^xkb_layout' "$WF"; then
                sed -i "s/^xkb_layout.*/xkb_layout = $KEYMAP/" "$WF"
            else
                sed -i "/^\[input\]/a xkb_layout = $KEYMAP" "$WF"
            fi
        else
            printf '[input]\nxkb_layout = %s\n' "$KEYMAP" >> "$WF"
        fi

        # labwc: environment XKB_DEFAULT_LAYOUT
        LE="$UHOME/.config/labwc/environment"
        if [ -f "$LE" ] && grep -q '^XKB_DEFAULT_LAYOUT' "$LE"; then
            sed -i "s/^XKB_DEFAULT_LAYOUT=.*/XKB_DEFAULT_LAYOUT=$KEYMAP/" "$LE"
        else
            printf 'XKB_DEFAULT_LAYOUT=%s\n' "$KEYMAP" >> "$LE"
        fi

        # X11 / LXDE: setxkbmap at session start
        cat > "$UHOME/.config/autostart/keyboard-layout.desktop" <<DESK
[Desktop Entry]
Type=Application
Name=Keyboard layout
Exec=sh -c 'setxkbmap $KEYMAP || true'
X-GNOME-Autostart-enabled=true
NoDisplay=true
DESK

        chown -R "$USERNAME:$USERNAME" "$UHOME/.config" 2>/dev/null || true
        echo "Keyboard (desktop): $KEYMAP seeded (wayfire/labwc/X11)"
    fi
fi

# Enable SSH inside the image (survives reset).
if [ "${ENABLE_SSH:-1}" = "1" ]; then
    if ! systemctl enable ssh 2>/dev/null; then
        apt-get install -y openssh-server >/dev/null 2>&1 && systemctl enable ssh || true
    fi
fi

# RPi OS's first-boot wizard reads userconf.txt from the boot partition. We
# create the user in the chroot instead (so it survives reset-to-stock), so this
# service has nothing to do and fails noisily on every boot. Turn it off.
systemctl disable userconfig.service 2>/dev/null || true

# Is this a desktop image? (Trixie desktop uses wayfire/labwc, so an lxsession
# check alone would miss it.)
IS_DESKTOP=0
if dpkg -s raspberrypi-ui-mods >/dev/null 2>&1 || [ -d /etc/lightdm ] \
   || command -v wayfire >/dev/null 2>&1 || [ -d /etc/xdg/lxsession ]; then
    IS_DESKTOP=1
fi

# --- Desktop first-boot wizard (piwiz) ---
# A stock desktop image has NO user and autologins into the throwaway
# 'rpi-first-boot-wizard' account; the wizard creates the real user and repoints
# autologin when it finishes. We create the user ourselves, so we must ALSO
# repoint autologin -- otherwise the box logs into the wizard account with the
# wizard removed, giving a bare wallpaper and no panel.
if [ "$IS_DESKTOP" = "1" ] && [ -n "${USERNAME:-}" ]; then
    # Remove the wizard entirely.
    apt-get purge -y piwiz >/dev/null 2>&1 || rm -f /etc/xdg/autostart/piwiz.desktop || true
    # Desktop autologin as the real user. raspi-config picks the autologin user
    # from SUDO_USER -- set it, or it targets an empty user (blank desktop).
    if command -v raspi-config >/dev/null 2>&1; then
        SUDO_USER="$USERNAME" raspi-config nonint do_boot_behaviour B4 2>/dev/null || true
    fi
    # Belt-and-suspenders: repoint any lightdm autologin at the real user.
    for f in /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d/*.conf; do
        [ -f "$f" ] && sed -i "s/^autologin-user=.*/autologin-user=$USERNAME/" "$f" 2>/dev/null || true
    done
    echo "Desktop autologin set to: $USERNAME (wizard removed)"
fi

# Browser preference: make Firefox the default (install it if the image shipped
# only Chromium).
if [ "$IS_DESKTOP" = "1" ]; then
    if ! command -v firefox >/dev/null 2>&1; then
        apt-get install -y firefox >/dev/null 2>&1 || apt-get install -y firefox-esr >/dev/null 2>&1 || true
    fi
    FF="$(command -v firefox || command -v firefox-esr || true)"
    if [ -n "$FF" ]; then
        update-alternatives --set x-www-browser "$FF" 2>/dev/null || true
        update-alternatives --set gnome-www-browser "$FF" 2>/dev/null || true
        echo "Default browser: $FF"
    fi
fi

# Generate SSH host keys once, on first boot. Use `ssh-keygen -A` -- it creates
# any missing host keys non-interactively and exits. (Do NOT use
# `dpkg-reconfigure openssh-server` here: it goes through debconf, which can
# block waiting for input at early boot and hangs the job.)
cat > /etc/systemd/system/regen-ssh-hostkeys.service <<'UNIT'
[Unit]
Description=Generate SSH host keys if missing
ConditionPathExists=!/var/lib/.ssh-hostkeys-done
Before=ssh.service
[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A
ExecStart=/bin/touch /var/lib/.ssh-hostkeys-done
TimeoutStartSec=60
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
systemctl enable regen-ssh-hostkeys.service || true

# Ship the image WITH host keys already present, so the unit is a no-op on a
# healthy boot and SSH is never gated on key generation.
ssh-keygen -A >/dev/null 2>&1 || true
CHROOT

umount "$MNT_ROOT/run"  2>/dev/null || true
umount "$MNT_ROOT/sys"  2>/dev/null || true
umount "$MNT_ROOT/proc" 2>/dev/null || true
umount "$MNT_ROOT/dev"  2>/dev/null || true
if [ "$NEED_QEMU" -eq 1 ]; then rm -f "$MNT_ROOT/usr/bin/qemu-aarch64-static" 2>/dev/null || true; fi

# ------------------- 6. snapshot pristine root -> recovery ------------------
log "Unmounting root and zeroing free space for a small snapshot..."
umount "$MNT_ROOT/boot/firmware"
umount "$MNT_ROOT"
e2fsck -fy "$P2" || true
zerofree "$P2"

log "Snapshotting root (zstd -${ZSTD_LEVEL})..."
MNT_REC="$WORKDIR/mnt-rec"
mkdir -p "$MNT_REC"
mount "$P3" "$MNT_REC"
# -f is REQUIRED: zstd refuses to read a block device ("not a regular file --
# ignored") without it, and would silently write an empty snapshot.
zstd -f --check -"${ZSTD_LEVEL}" -T0 -c "$P2" > "$MNT_REC/root.img.zst"
sync

# A truncated/empty snapshot means recovery is dead on arrival -- fail loudly.
SNAP_BYTES="$(stat -c %s "$MNT_REC/root.img.zst")"
if [ "$SNAP_BYTES" -lt 100000000 ]; then
    die "Snapshot is only ${SNAP_BYTES} bytes -- far too small; recovery would be broken."
fi
log "Verifying snapshot integrity (zstd -t)..."
zstd -t "$MNT_REC/root.img.zst" || die "Snapshot failed its own integrity check."
SNAP_SZ="$(du -h "$MNT_REC/root.img.zst" | awk '{print $1}')"
umount "$MNT_REC"
log "Snapshot written: $SNAP_SZ"

# ------------------------------ 7. finish ----------------------------------
losetup -d "$LOOPDEV"; LOOPDEV=""
log "Done."
echo
echo "  Image:    $OUTPUT"
echo "  User:     ${USERNAME:-<none created>}"
echo "  Hostname: ${NEW_HOSTNAME:-raspberrypi (default)}"
echo "  Locale:   $LOCALE   TZ: $TIMEZONE   Keymap: $KEYMAP"
echo "  SSH:      $([ "$ENABLE_SSH" = "1" ] && echo enabled || echo disabled)"
echo "  Recovery: on-device command  ->  sudo reset-to-stock"
echo "            (user, hostname and SSH are baked in, so they survive a reset)"
echo
echo "  Optional: compress for storage/transfer:"
echo "      xz -T0 -9 '$OUTPUT'      # -> ${OUTPUT}.xz"
