#!/usr/bin/env bash
#
# build-recovery-image.sh
#
# Downloads the latest Raspberry Pi OS (desktop, arm64 by default) and produces
# a new image with a third "recovery" partition. The recovery partition holds
# pristine, compressed snapshots of the boot and root partitions. A single
# command on the running system -- `reset-to-stock` -- reboots into the
# initramfs, restores both from those snapshots, and boots back into a
# factory-fresh install.
#
# PURPOSE: a TEST BENCH. The Pi is meant to look like a freshly installed
# Raspberry Pi OS (plus a few conveniences for testing), so installers such as
# the sensor array's initialize.sh can be run, checked, and wiped again as many
# times as needed. Nothing is kept across a reset -- that is the point.
#
# Layout of the produced image (defaults):
#   p1  bootfs    FAT32   boot + recovery initramfs   512 MiB (restored target)
#   p2  rootfs    ext4    the OS                      16 GiB  (restored target)
#   p3  recovery  ext4    root.img.zst + boot.img.zst 4 GiB   (read-only source)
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
RPIOS_VARIANT="${RPIOS_VARIANT:-raspios_arm64}"

# Size of the root (OS) partition. Auto-resize is disabled (it would grow root
# over the recovery partition), so root is set to a fixed size here.
#   ROOT_SIZE_MB  -- the root partition's final size in MiB. Default 16384
#                    (16 GiB): a desktop install plus Grafana, Mosquitto and
#                    the Python libraries uses about 9 GB. Bigger is fine, but
#                    the image file (and flashing time) grows with it.
#   ROOT_GROW_MB  -- OLD style: MiB to ADD to the stock root. Still accepted,
#                    but give one or the other, not both.
ROOT_SIZE_MB="${ROOT_SIZE_MB:-}"
ROOT_GROW_MB="${ROOT_GROW_MB:-}"
if [ -n "$ROOT_SIZE_MB" ] && [ -n "$ROOT_GROW_MB" ]; then
    echo "Set ROOT_SIZE_MB or ROOT_GROW_MB, not both." >&2; exit 1
fi
[ -z "$ROOT_SIZE_MB" ] && [ -z "$ROOT_GROW_MB" ] && ROOT_SIZE_MB=16384

# Size of the recovery partition. Must comfortably hold both compressed
# snapshots (desktop root ~1.5 GB, boot well under 100 MB).
RECOVERY_SIZE_MB="${RECOVERY_SIZE_MB:-4096}"

# Wired sensor-net LAN -- a feature of THIS TEST ENVIRONMENT, not of any
# software being tested (see README). 1 -> the Ethernet port gets a profile
# that never becomes the default route and never supplies DNS, so the Pi keeps
# its internet on Wi-Fi while talking to the sensors over the no-internet
# router on Ethernet. 0 -> stock NetworkManager behaviour.
SENSORNET_LAN="${SENSORNET_LAN:-1}"
SENSORNET_IFACE="${SENSORNET_IFACE:-eth0}"
# Optional fixed wired address, e.g. 192.168.1.2/24. Empty (default) = DHCP
# from the sensor-net router (set a reservation there -- see README).
SENSORNET_ADDRESS="${SENSORNET_ADDRESS:-}"

# zstd compression level for the snapshot (1-19). Higher = smaller + slower.
ZSTD_LEVEL="${ZSTD_LEVEL:-15}"

# How reset-to-stock treats the BOOT partition (p1).
#   full  -- (default) restore ALL of p1 from a snapshot taken at build time,
#            exactly like root. Needed for a true "stock" reset: installers edit
#            config.txt and leave files there (initialize.sh writes
#            config.txt.bak.<date> copies), and a kernel update writes a new
#            kernel + initramfs to p1 that would no longer match the restored
#            root's kernel modules. The reset runs from the initramfs already
#            in memory, so rewriting p1 underneath it is safe. (A power cut
#            DURING the few seconds of that write would need a re-flash.)
#   files -- older behaviour: put back only the files in RESTORE_BOOT_FILES.
#   none  -- leave p1 completely alone.
RESTORE_BOOT_MODE="${RESTORE_BOOT_MODE:-full}"
# For RESTORE_BOOT_MODE=files only: space-separated, relative to p1's root.
RESTORE_BOOT_FILES="${RESTORE_BOOT_FILES-config.txt cmdline.txt}"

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

# --- New provisioning inputs (all optional; prompted on a terminal) --------
# Contents of this host directory are copied into the created user's ~/.ssh
# (so you can pull from GitHub / use SSH straight away). Baked in -> survives
# reset-to-stock. Give an absolute path, e.g. /home/me/keys-for-pi.
SSH_IMPORT_DIR="${SSH_IMPORT_DIR:-}"

# Git identity written to the user's ~/.gitconfig (survives reset).
GIT_USERNAME="${GIT_USERNAME:-}"
GIT_EMAIL="${GIT_EMAIL:-}"

# Vaultwarden is the (self-hosted, Bitwarden-compatible) SERVER. Two separate
# clients are configured against it:
#   * rbw          -- the CLI (unofficial Rust client; keeps keys in an agent,
#                     so you unlock once instead of juggling BW_SESSION)
#   * Bitwarden    -- the official Firefox extension
# The master password is NEVER stored -- you type it once on the Pi to unlock.
# URL must be https:// for the browser extension to accept it.
VW_SERVER_URL="${VW_SERVER_URL:-}"       # e.g. https://vault.example.com
VW_EMAIL="${VW_EMAIL:-}"                 # account email (used at login only)
INSTALL_RBW="${INSTALL_RBW:-1}"          # 1 -> rbw CLI + ~/.config/rbw/config.json
INSTALL_BW_EXT="${INSTALL_BW_EXT:-1}"    # 1 -> Bitwarden Firefox extension

# How to obtain rbw. It is NOT in Debian stable (it entered unstable after
# trixie froze), so `apt install rbw` only works on newer/testing-based images.
#   firstboot -- (default) install on the Pi the first time it boots online,
#                natively on real arm64 hardware. A systemd unit tries apt then
#                cargo, is baked into the snapshot (so it survives reset), and
#                marks itself done. Best for cross-builds, where every
#                build-time route to an arm64 binary is slow or fragile.
#   apt   -- apt only, at build time; warn if unavailable.
#   cargo -- build from source at build time (SLOW, pathological under qemu).
#   auto  -- try apt at build time; fall back to cargo ONLY on a native arm64
#            host; otherwise fall back to the firstboot unit.
#   none  -- do not install a binary and do not schedule one; just write config.
# The rbw config is written in every case, so a later install needs no setup.
RBW_INSTALL_METHOD="${RBW_INSTALL_METHOD:-firstboot}"

# pinentry program rbw uses to prompt for the master password. rbw passes
# --ttyname (and forwards DISPLAY), so a curses prompt works over SSH and in
# any terminal -- which is why it is the default rather than a GUI one.
# Use pinentry-gnome3 if you want a graphical prompt on the desktop.
RBW_PINENTRY="${RBW_PINENTRY:-pinentry-curses}"

# Seconds rbw keeps the master key in memory before asking again (rbw default
# is 3600). Raise for fewer prompts, lower for tighter security.
RBW_LOCK_TIMEOUT="${RBW_LOCK_TIMEOUT:-3600}"

# Firefox add-ons (uBlock Origin + Dark Reader) plus the bookmark set. These
# only apply to DESKTOP images (raspios_arm64 / raspios_full_arm64); Lite has
# no browser.
INSTALL_FF_ADDONS="${INSTALL_FF_ADDONS:-1}"

# Bake the extension .xpi files INTO the image at build time (downloaded here on
# the build host, which has reliable internet) instead of having Firefox fetch
# them from addons.mozilla.org at first launch. This makes the add-ons immune to
# the Pi's network at boot -- captive portals, filtered guest Wi-Fi, or Firefox
# simply launching before the network is up (all of which cause a silent
# ERROR_NETWORK_FAILURE and no add-ons). Strongly recommended. The XPIs live on
# the root filesystem, so they survive reset-to-stock too.
#   1 -> download + bake in (fall back to AMO URL for any that fail to download)
#   0 -> old behaviour: policy points Firefox at AMO, fetched at first launch
FF_ADDONS_BAKE="${FF_ADDONS_BAKE:-1}"

# Apply a dark theme on desktop images. Uses PiXnoir -- Raspberry Pi OS's OWN
# dark theme (the dark counterpart to the default PiXflat) -- set through the
# desktop's native channel (a dconf/gsettings system default, the same thing the
# Appearance Settings GUI writes). This is the *compatible* route: PiXnoir is a
# complete theme designed for the Pi desktop, so context menus and popovers
# render correctly. (The old GTK_THEME=Adwaita-dark env-var approach forced a
# foreign theme globally and broke context-menu styling.) DESKTOP images only.
#   1 -> PiXnoir dark theme, 0 -> leave the stock (light) theme.
DARK_THEME="${DARK_THEME:-1}"

# Default Wi-Fi network (NetworkManager keyfile, baked in -> survives reset).
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASSWORD="${WIFI_PASSWORD:-}"
WIFI_COUNTRY="${WIFI_COUNTRY:-US}"       # regulatory domain; Wi-Fi is blocked until set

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
case "$RESTORE_BOOT_MODE" in
    full|files|none) : ;;
    *) die "RESTORE_BOOT_MODE must be full, files or none (got '$RESTORE_BOOT_MODE')" ;;
esac
[ "$RESTORE_BOOT_MODE" = files ] || RESTORE_BOOT_FILES=""

for t in curl xz zstd parted mkfs.ext4 e2fsck resize2fs zerofree losetup blkid blockdev sha256sum; do
    command -v "$t" >/dev/null 2>&1 || die "Missing required tool: $t"
done
# Baking Firefox add-ons in needs unzip + python3 on the BUILD host to read each
# XPI's extension ID. If either is missing, fall back to fetch-at-launch rather
# than failing the whole build.
if [ "$FF_ADDONS_BAKE" = "1" ]; then
    if ! command -v unzip >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        warn "FF_ADDONS_BAKE=1 needs unzip+python3 on the host; not found -> add-ons will fetch from AMO at first launch instead."
        FF_ADDONS_BAKE=0
    fi
fi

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

    # --- New: SSH keys, git identity, Vaultwarden, Wi-Fi -------------------
    if [ -z "$SSH_IMPORT_DIR" ]; then
        read -rp "Folder whose contents go into ~/.ssh [Enter to skip]: " SSH_IMPORT_DIR
    fi
    if [ -z "$GIT_USERNAME" ]; then
        read -rp "Git user.name [Enter to skip]: " GIT_USERNAME
    fi
    if [ -z "$GIT_EMAIL" ]; then
        read -rp "Git user.email [Enter to skip]: " GIT_EMAIL
    fi
    if { [ "$INSTALL_RBW" = "1" ] || [ "$INSTALL_BW_EXT" = "1" ]; } && [ -z "$VW_SERVER_URL" ]; then
        read -rp "Vaultwarden server URL (https://...) [Enter to skip]: " VW_SERVER_URL
    fi
    if { [ "$INSTALL_RBW" = "1" ] || [ "$INSTALL_BW_EXT" = "1" ]; } && [ -z "$VW_EMAIL" ]; then
        read -rp "Vaultwarden account email [Enter to skip]: " VW_EMAIL
    fi
    if [ -z "$WIFI_SSID" ]; then
        read -rp "Default Wi-Fi SSID [Enter to skip]: " WIFI_SSID
    fi
    if [ -n "$WIFI_SSID" ] && [ -z "$WIFI_PASSWORD" ]; then
        while :; do
            read -rsp "Wi-Fi password for '$WIFI_SSID' [Enter for open network]: " WIFI_PASSWORD; echo
            [ -z "$WIFI_PASSWORD" ] && break
            read -rsp "Confirm Wi-Fi password: " _wpw2; echo
            [ "$WIFI_PASSWORD" = "$_wpw2" ] && break
            echo "  Passwords did not match, try again."
        done
        unset _wpw2 2>/dev/null || true
    fi
    if [ -n "$WIFI_SSID" ]; then
        read -rp "Wi-Fi country code [$WIFI_COUNTRY]: " _v; WIFI_COUNTRY="${_v:-$WIFI_COUNTRY}"; unset _v
    fi
fi

# Validate the SSH import dir (host-side) and normalise the Vaultwarden URL.
if [ -n "$SSH_IMPORT_DIR" ]; then
    SSH_IMPORT_DIR="${SSH_IMPORT_DIR/#\~/$HOME}"          # expand a leading ~/
    [ -d "$SSH_IMPORT_DIR" ] || die "SSH_IMPORT_DIR is not a directory: $SSH_IMPORT_DIR"
    # Check every file BEFORE baking it in. A key that is zero-filled or
    # unreadable here would be copied into the snapshot and come back after
    # every reset-to-stock, so refuse to build with one.
    while IFS= read -r -d '' _k; do
        if [ ! -s "$_k" ]; then
            warn "SSH_IMPORT_DIR: $_k is empty."
            continue
        fi
        if [ -z "$(tr -d '\000' < "$_k" | head -c 1)" ]; then
            die "SSH_IMPORT_DIR: $_k is all zero bytes (a damaged key). Replace it before building."
        fi
        if grep -q 'PRIVATE KEY-----' "$_k" && command -v ssh-keygen >/dev/null 2>&1; then
            if ! ssh-keygen -l -f "$_k" </dev/null >/dev/null 2>&1; then
                if grep -q 'ENCRYPTED' "$_k"; then
                    warn "SSH_IMPORT_DIR: $_k is passphrase-protected (old PEM format); cannot check it."
                else
                    die "SSH_IMPORT_DIR: $_k looks like a private key but ssh-keygen cannot read it."
                fi
            fi
        fi
    done < <(find "$SSH_IMPORT_DIR" -type f -print0)
    unset _k
fi
if [ -n "$VW_SERVER_URL" ]; then
    case "$VW_SERVER_URL" in
        https://*) : ;;
        http://*)  warn "Vaultwarden URL is http://; the Firefox extension requires https:// and will reject it (the CLI is fine with http)." ;;
        *)         VW_SERVER_URL="https://$VW_SERVER_URL"; warn "Vaultwarden URL had no scheme; using $VW_SERVER_URL" ;;
    esac
fi
if [ -n "$WIFI_SSID" ] && [ -z "$WIFI_PASSWORD" ]; then
    warn "Wi-Fi '$WIFI_SSID' will be configured as an OPEN network (no password)."
fi
case "$RBW_INSTALL_METHOD" in
    firstboot|auto|apt|cargo|none) : ;;
    *) die "RBW_INSTALL_METHOD must be one of: firstboot, auto, apt, cargo, none (got '$RBW_INSTALL_METHOD')" ;;
esac
if [ "$INSTALL_RBW" = "1" ] && [ -z "$VW_EMAIL" ]; then
    warn "No Vaultwarden email given; rbw will need 'rbw config set email <you>' on the Pi before first use."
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

    # Fetch the checksum FIRST, so we can tell a good cached image from a stale
    # or truncated one. A previous interrupted run can leave a tiny stub (even
    # an HTML error page) on disk; without this check, every later run would
    # skip the download because the file "exists" and then fail the hash. To a
    # temp file so a failed fetch never clobbers a good checksum.
    HAVE_SUM=0
    if curl -fSL -o "${XZ_NAME}.sha256.tmp" "${REAL_URL}.sha256"; then
        mv "${XZ_NAME}.sha256.tmp" "${XZ_NAME}.sha256"
        EXPECTED="$(awk '{print $1}' "${XZ_NAME}.sha256")"
        HAVE_SUM=1
    else
        rm -f "${XZ_NAME}.sha256.tmp"
        warn "Could not fetch checksum; will download without verification."
    fi

    # Decide whether the on-disk image (if any) is actually usable.
    NEED_DOWNLOAD=1
    if [ -f "$XZ_NAME" ]; then
        if [ "$HAVE_SUM" -eq 1 ]; then
            log "Found cached $XZ_NAME; verifying against checksum..."
            ACTUAL="$(sha256sum "$XZ_NAME" | awk '{print $1}')"
            if [ "$EXPECTED" = "$ACTUAL" ]; then
                log "Cached image is complete and valid; skipping download."
                NEED_DOWNLOAD=0
            else
                warn "Cached image is stale/incomplete ($(stat -c %s "$XZ_NAME") bytes); re-downloading."
                rm -f "$XZ_NAME"
            fi
        else
            # No checksum to judge by: a resume is risky (could extend a stub),
            # so only trust a plausibly-large existing file, else start fresh.
            _sz="$(stat -c %s "$XZ_NAME" 2>/dev/null || echo 0)"
            if [ "$_sz" -lt 104857600 ]; then
                warn "Cached image is only ${_sz} bytes and no checksum to verify; re-downloading."
                rm -f "$XZ_NAME"
            else
                warn "Using cached ${XZ_NAME} (${_sz} bytes) without verification."
                NEED_DOWNLOAD=0
            fi
            unset _sz
        fi
    fi

    if [ "$NEED_DOWNLOAD" -eq 1 ]; then
        log "Downloading image (~1 GB, slow links may take a while)..."
        # -C - resumes a partial file. Safe here because we only keep a
        # pre-existing file when it either matched the checksum (and we skip
        # download entirely) or was large with no checksum; a mismatched or
        # tiny file was already removed above, so there's no stub to extend.
        curl -fSL -C - -o "$XZ_NAME" "$REAL_URL" \
            || { rm -f "$XZ_NAME"; die "Image download failed."; }
    fi

    # Final verification of whatever we now have on disk.
    if [ "$HAVE_SUM" -eq 1 ]; then
        log "Verifying sha256..."
        ACTUAL="$(sha256sum "$XZ_NAME" | awk '{print $1}')"
        if [ "$EXPECTED" != "$ACTUAL" ]; then
            rm -f "$XZ_NAME"
            die "sha256 mismatch: expected $EXPECTED got $ACTUAL (removed the bad file; just re-run)."
        fi
        log "Checksum OK."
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

p2_start_mib="$(parted -sm "$OUTPUT" unit MiB print \
    | awk -F: '$1=="2"{gsub(/MiB/,"",$2); print int($2)}')"
if [ -n "$ROOT_SIZE_MB" ]; then
    new_p2_end=$(( p2_start_mib + ROOT_SIZE_MB ))
    [ "$new_p2_end" -ge "$p2_end_mib" ] \
        || die "ROOT_SIZE_MB=$ROOT_SIZE_MB is smaller than the stock root ($(( p2_end_mib - p2_start_mib )) MiB)."
else
    new_p2_end=$(( p2_end_mib + ROOT_GROW_MB ))
fi
new_p3_end=$(( new_p2_end + RECOVERY_SIZE_MB ))
log "Layout: root $(( new_p2_end - p2_start_mib )) MiB, recovery ${RECOVERY_SIZE_MB} MiB, image $(( new_p3_end + 8 )) MiB"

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
This will WIPE the current system and restore the factory snapshot.
All changes, installed packages, services and data on / will be lost.
The boot partition is reverted too (config.txt, cmdline.txt, kernel), so
interfaces you enabled later -- I2C, SPI, 1-Wire, serial, overclocks --
go back to stock.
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

# Verify the snapshots BEFORE touching anything. A corrupt snapshot must never
# be streamed over a working partition. On failure we clear the flag and let
# the existing (old) system boot -- reset failed loudly, but the box still works.
_fail_keep() {
    log_failure_msg "RECOVERY: $1 -- aborting, keeping current system"
    echo "FAIL: $1" >> /rec-boot/.recovery-ran 2>/dev/null || true
    rm -f /rec-boot/.restore-stock
    sync
    umount /rec 2>/dev/null || true
    umount /rec-boot 2>/dev/null || true
    exit 0
}
log_begin_msg "RECOVERY: verifying snapshot integrity"
zstd -t /rec/root.img.zst >/dev/null 2>&1 || _fail_keep "root snapshot FAILED integrity check"

# Whole-boot-partition snapshot (RESTORE_BOOT_MODE=full). Check it too, and
# check it is exactly the size of this boot partition, before touching root.
BOOT_FULL=0
if [ -f /rec/boot.img.zst ]; then
    zstd -t /rec/boot.img.zst >/dev/null 2>&1 || _fail_keep "boot snapshot FAILED integrity check"
    _want="$(cat /rec/boot.img.size 2>/dev/null)"
    _have="$(( $(cat "/sys/class/block/${BOOTDEV##*/}/size" 2>/dev/null || echo 0) * 512 ))"
    [ -n "$_want" ] && [ "$_want" = "$_have" ] \
        || _fail_keep "boot snapshot size [$_want] does not match boot partition [$_have]"
    BOOT_FULL=1
fi
log_end_msg

# Stream the pristine image straight onto the (unmounted) root block device.
zstd -dc /rec/root.img.zst > "$ROOTDEV"
sync
e2fsck -fy "$ROOTDEV" || true
resize2fs "$ROOTDEV" || true   # grow restored fs to fill the partition
sync

if [ "$BOOT_FULL" = 1 ]; then
    # Put back the WHOLE boot partition: config.txt, cmdline.txt, kernel,
    # firmware, overlays, initramfs -- and drop anything added since (e.g.
    # config.txt.bak.* copies, a newer kernel that would not match the restored
    # root's modules). We are running from the initramfs already in memory, so
    # overwriting p1 is safe; it takes a few seconds.
    log_begin_msg "RECOVERY: restoring boot partition"
    umount /rec-boot 2>/dev/null || true
    zstd -dc /rec/boot.img.zst > "$BOOTDEV"
    sync
    log_end_msg
    # The fresh boot partition has no flag file, so the reset will not repeat.
    if mount -t vfat -o rw "$BOOTDEV" /rec-boot 2>/dev/null; then
        echo "zz-recovery ran: $(cat /proc/uptime 2>/dev/null) -- restored root + whole boot partition" \
            > /rec-boot/.recovery-ran 2>/dev/null || true
        rm -f /rec-boot/.restore-stock
        sync
    fi
else
    # RESTORE_BOOT_MODE=files: put back only the pristine boot files staged at
    # build time (normally config.txt + cmdline.txt). `cat` is used
    # deliberately: the initramfs hook already pulls it in, so this needs no
    # extra binaries.
    _restored=""
    for _f in /rec/boot/*; do
        [ -f "$_f" ] || continue
        _b="${_f##*/}"
        if cat "$_f" > "/rec-boot/$_b" 2>/dev/null; then
            _restored="$_restored $_b"
        else
            log_failure_msg "RECOVERY: could not restore boot file $_b"
        fi
    done
    if [ -n "$_restored" ]; then
        sync
        log_begin_msg "RECOVERY: restored boot files:$_restored"
        log_end_msg
    fi
    rm -f /rec-boot/.restore-stock
    sync
fi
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

# 5e2. Wired sensor-net LAN (SENSORNET_LAN=1). Part of recreating the TEST
#      ENVIRONMENT: internet over Wi-Fi, sensors over an Ethernet router with no
#      internet. Without this, NetworkManager makes Ethernet the default route
#      and DNS source and the Pi loses internet. It belongs to the OS image, not
#      to the software under test -- that software must not change the Pi's
#      networking. This profile is a file on root, so it is in the snapshot and
#      survives reset-to-stock -- unlike the runtime-created "Wired connection 1".
if [ "$SENSORNET_LAN" = "1" ]; then
    if [ -d "$MNT_ROOT/etc/NetworkManager" ]; then
        log "Adding wired sensor-net profile ($SENSORNET_IFACE, never the default route)..."
        install -d -m 0755 "$MNT_ROOT/etc/NetworkManager/system-connections" \
                           "$MNT_ROOT/etc/NetworkManager/conf.d"
        _nm="$MNT_ROOT/etc/NetworkManager/system-connections/sensornet-lan.nmconnection"
        _uuid="$(cat /proc/sys/kernel/random/uuid)"
        if [ -n "$SENSORNET_ADDRESS" ]; then
            _v4="method=manual
address1=$SENSORNET_ADDRESS"
        else
            _v4="method=auto"
        fi
        cat > "$_nm" <<NMC
# Wired link to the sensor-net router (no internet there). Image build.
# never-default: never route internet traffic this way.
# ignore-auto-dns: never use that router's DNS.
[connection]
id=sensornet-lan
uuid=$_uuid
type=ethernet
interface-name=$SENSORNET_IFACE
autoconnect=true
autoconnect-priority=10

[ethernet]

[ipv4]
$_v4
never-default=true
ignore-auto-dns=true
may-fail=true

[ipv6]
method=auto
addr-gen-mode=default
never-default=true
ignore-auto-dns=true
may-fail=true
NMC
        chmod 0600 "$_nm"; chown root:root "$_nm"
        # Stop NetworkManager inventing "Wired connection 1" for this port.
        cat > "$MNT_ROOT/etc/NetworkManager/conf.d/90-sensornet-no-auto-default.conf" <<NMCONF
# Image build: $SENSORNET_IFACE uses the sensornet-lan profile only.
[main]
no-auto-default=interface-name:$SENSORNET_IFACE
NMCONF
        chmod 0644 "$MNT_ROOT/etc/NetworkManager/conf.d/90-sensornet-no-auto-default.conf"
        unset _nm _uuid _v4
    else
        warn "No /etc/NetworkManager in the image; sensor-net profile skipped."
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

# Stage the SSH key folder into the image so the chroot can drop it into the
# target user's ~/.ssh once that user exists (the source lives on the host, so
# it has to be copied in before we chroot).
if [ -n "$SSH_IMPORT_DIR" ]; then
    rm -rf "$MNT_ROOT/tmp/.ssh-import"
    install -d -m 0700 "$MNT_ROOT/tmp/.ssh-import"
    cp -a "$SSH_IMPORT_DIR/." "$MNT_ROOT/tmp/.ssh-import/" \
        || die "Could not copy $SSH_IMPORT_DIR into the image."
    log "Staged SSH key material from $SSH_IMPORT_DIR"
fi

# Bake Firefox extensions into the image (build host has reliable internet).
# For each add-on we download the .xpi HERE, read its real extension ID from the
# XPI's own manifest.json (the policy key MUST match that ID, or Firefox refuses
# it), and stage both. The chroot then writes a policy that installs from a
# local file:// path -- no dependency on the Pi reaching AMO at boot. Anything
# that fails to download is simply left to the AMO URL as a fallback.
#
# We download whenever baking is enabled; if the image turns out to be Lite (no
# desktop), the chroot just won't write a Firefox policy and the staged files
# are harmless. Deciding desktop-ness here would need to inspect the rootfs, and
# a few MB of unused XPIs on a headless image isn't worth that complexity.
FF_XPI_STAGE="$MNT_ROOT/usr/local/share/firefox-addons"
rm -rf "$FF_XPI_STAGE"
: > "$WORKDIR/ff-xpi-map.txt"   # lines: <extension-id>\t<filename>
if [ "$FF_ADDONS_BAKE" = "1" ] \
   && { [ "$INSTALL_FF_ADDONS" = "1" ] || [ "$INSTALL_BW_EXT" = "1" ]; }; then
    # slug<TAB>enabled-flag: uBlock/DarkReader gated on INSTALL_FF_ADDONS,
    # Bitwarden on INSTALL_BW_EXT.
    _amo="https://addons.mozilla.org/firefox/downloads/latest"
    _want=""
    [ "$INSTALL_FF_ADDONS" = "1" ] && _want="$_want ublock-origin darkreader"
    [ "$INSTALL_BW_EXT" = "1" ]    && _want="$_want bitwarden-password-manager"
    if [ -n "$_want" ]; then
        install -d -m 0755 "$FF_XPI_STAGE"
        for _slug in $_want; do
            _xpi="$FF_XPI_STAGE/${_slug}.xpi"
            if curl -fSL -o "$_xpi" "${_amo}/${_slug}/latest.xpi"; then
                # Extract the extension's real ID from its manifest.
                _id="$(unzip -p "$_xpi" manifest.json 2>/dev/null | python3 -c '
import json,sys
try: m=json.load(sys.stdin)
except Exception: sys.exit(1)
for k in ("browser_specific_settings","applications"):
    i=(m.get(k) or {}).get("gecko",{}).get("id")
    if i: print(i); break
' 2>/dev/null)"
                if [ -n "$_id" ]; then
                    printf '%s\t%s\n' "$_id" "${_slug}.xpi" >> "$WORKDIR/ff-xpi-map.txt"
                    chmod 0644 "$_xpi"
                    log "Baked Firefox add-on: $_slug ($_id)"
                else
                    warn "Could not read ID from $_slug.xpi; will fall back to AMO URL."
                    rm -f "$_xpi"
                fi
            else
                warn "Failed to download $_slug.xpi; will fall back to AMO URL."
            fi
        done
        # Hand the ID->file map to the chroot.
        install -d -m 1777 "$MNT_ROOT/tmp"
        cp "$WORKDIR/ff-xpi-map.txt" "$MNT_ROOT/tmp/.ff-xpi-map.txt" 2>/dev/null || true
    fi
    unset _amo _want _slug _xpi _id
fi

# These are read inside the chroot (chroot inherits the exported environment).
export USERNAME PASSWORD ENABLE_SSH LOCALE TIMEZONE KEYMAP
export GIT_USERNAME GIT_EMAIL VW_SERVER_URL VW_EMAIL INSTALL_FF_ADDONS FF_ADDONS_BAKE DARK_THEME
export INSTALL_RBW INSTALL_BW_EXT RBW_INSTALL_METHOD RBW_PINENTRY RBW_LOCK_TIMEOUT
export WIFI_SSID WIFI_PASSWORD WIFI_COUNTRY
export NEED_QEMU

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

# Is this a desktop image? (Trixie desktop uses wayfire/labwc, so an lxsession
# check alone would miss it.) Decided early: the rbw section below needs it.
IS_DESKTOP=0
if dpkg -s raspberrypi-ui-mods >/dev/null 2>&1 || [ -d /etc/lightdm ] \
   || command -v wayfire >/dev/null 2>&1 || [ -d /etc/xdg/lxsession ]; then
    IS_DESKTOP=1
fi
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

# --- Provisioning target: the created user, or root if none ----------------
if [ -n "${USERNAME:-}" ]; then
    PUSER="$USERNAME"
    PHOME="$(getent passwd "$USERNAME" | cut -d: -f6)"; PHOME="${PHOME:-/home/$USERNAME}"
else
    PUSER="root"; PHOME="/root"
fi

# git is needed to "pull from github" -- make sure it's installed.
# git is the point of importing SSH keys, so ensure it regardless.
command -v git >/dev/null 2>&1 || apt-get install -y --no-install-recommends git >/dev/null 2>&1 || true

# --- Git identity (baked in; survives reset) -------------------------------
# Make sure the home directory exists first: the chroot runs under `bash -e`,
# so a redirect into a missing directory would abort the entire build.
if [ ! -d "$PHOME" ]; then
    install -d -m 0755 "$PHOME"
    chown "$PUSER:$PUSER" "$PHOME" 2>/dev/null || true
fi
if [ -n "${GIT_USERNAME:-}" ] || [ -n "${GIT_EMAIL:-}" ]; then
    {
        echo "[user]"
        [ -n "${GIT_USERNAME:-}" ] && printf '\tname = %s\n'  "$GIT_USERNAME"
        [ -n "${GIT_EMAIL:-}" ]    && printf '\temail = %s\n' "$GIT_EMAIL"
        echo "[init]"
        printf '\tdefaultBranch = main\n'
    } > "$PHOME/.gitconfig"
    chown "$PUSER:$PUSER" "$PHOME/.gitconfig" 2>/dev/null || true
    echo "Git identity: ${GIT_USERNAME:-<unset>} <${GIT_EMAIL:-unset}>"
fi

# --- SSH key material import (baked in; survives reset) ---------------------
# The host copied the chosen folder's contents to /tmp/.ssh-import.
if [ -d /tmp/.ssh-import ]; then
    install -d -m 0700 "$PHOME/.ssh"
    cp -a /tmp/.ssh-import/. "$PHOME/.ssh/" \
        || { echo "FATAL: could not copy SSH keys into $PHOME/.ssh" >&2; exit 1; }
    # Lock down perms: 700 dir(s), 600 everything, 644 for *.pub only.
    chmod 700 "$PHOME/.ssh"
    find "$PHOME/.ssh" -mindepth 1 -type d -exec chmod 700 {} + 2>/dev/null || true
    find "$PHOME/.ssh" -mindepth 1 -type f -exec chmod 600 {} + 2>/dev/null || true
    find "$PHOME/.ssh" -type f -name '*.pub' -exec chmod 644 {} + 2>/dev/null || true
    chown -R "$PUSER:$PUSER" "$PHOME/.ssh" 2>/dev/null || true
    rm -rf /tmp/.ssh-import
    echo "SSH keys imported into $PHOME/.ssh"
fi

# --- rbw: the CLI client for Vaultwarden -----------------------------------
# rbw is an unofficial Rust Bitwarden client. Unlike the official `bw`, it keeps
# the master key in a background agent (like ssh-agent), so there is no
# BW_SESSION to pass around -- `rbw get foo` just prompts if it needs to.
#
# Packaging reality: rbw entered Debian AFTER trixie froze, so it lives in
# testing/unstable only. `apt install rbw` therefore fails on a current
# Raspberry Pi OS. We try apt, then optionally fall back to building it.
if [ "${INSTALL_RBW:-1}" = "1" ]; then
    RBW_METHOD="${RBW_INSTALL_METHOD:-firstboot}"

    # pinentry is how rbw asks for the master password; without one it cannot
    # unlock at all. rbw passes --ttyname, so the curses prompt works over SSH.
    # These ARE installable at build time (they're in the base apt repo), so we
    # bake them in regardless of how rbw itself arrives.
    if ! command -v "${RBW_PINENTRY:-pinentry-curses}" >/dev/null 2>&1; then
        apt-get install -y --no-install-recommends pinentry-curses >/dev/null 2>&1 || true
    fi
    # On a desktop image also offer a graphical prompt the user can switch to.
    if [ "${IS_DESKTOP:-0}" = "1" ]; then
        apt-get install -y --no-install-recommends pinentry-gnome3 >/dev/null 2>&1 \
            || apt-get install -y --no-install-recommends pinentry-gtk2 >/dev/null 2>&1 || true
    fi

    if ! command -v rbw >/dev/null 2>&1 && [ "$RBW_METHOD" != "none" ]; then
        RBW_OK=0
        # --- build-time install attempts (apt / cargo) --------------------
        if [ "$RBW_METHOD" = "auto" ] || [ "$RBW_METHOD" = "apt" ]; then
            if apt-get install -y --no-install-recommends rbw >/dev/null 2>&1; then
                RBW_OK=1
                echo "rbw installed from apt"
            fi
        fi
        if [ "$RBW_OK" -eq 0 ] && { [ "$RBW_METHOD" = "cargo" ] || \
             { [ "$RBW_METHOD" = "auto" ] && [ "${NEED_QEMU:-0}" != "1" ]; }; }; then
            # Building rbw needs a Rust toolchain; upstream requires rustc
            # >= 1.82, which trixie satisfies. This is SLOW -- and pathological
            # under qemu, which is why 'auto' only gets here on a native build.
            echo "rbw not in apt; building from source with cargo (this takes a while)..."
            _had_cargo=0; command -v cargo >/dev/null 2>&1 && _had_cargo=1
            apt-get install -y --no-install-recommends cargo rustc pkg-config >/dev/null 2>&1 || true
            if command -v cargo >/dev/null 2>&1; then
                # Build cache in a throw-away folder, not /root/.cargo.
                if CARGO_HOME=/var/tmp/rbw-cargo cargo install --locked --root /usr/local rbw >/dev/null 2>&1; then
                    RBW_OK=1
                    echo "rbw built and installed to /usr/local/bin"
                else
                    echo "WARNING: 'cargo install rbw' failed at build time" >&2
                fi
            else
                echo "WARNING: no cargo available to build rbw" >&2
            fi
            rm -rf /var/tmp/rbw-cargo
            # The Rust toolchain is only needed to build rbw; remove it again
            # so the image stays close to stock.
            if [ "$_had_cargo" = 0 ]; then
                apt-get purge -y cargo rustc >/dev/null 2>&1 || true
                apt-get autoremove -y --purge >/dev/null 2>&1 || true
            fi
        fi

        # --- first-boot install unit (the reliable path for cross-builds) --
        # If we still have no binary, schedule a native install on the Pi. This
        # runs online, on real arm64 hardware, and is baked into the snapshot so
        # it also re-runs after a reset-to-stock if rbw ever goes missing. This
        # fires for method 'firstboot', and as auto's last resort.
        if [ "$RBW_OK" -eq 0 ] && { [ "$RBW_METHOD" = "firstboot" ] || [ "$RBW_METHOD" = "auto" ]; }; then
            install -d -m 0755 /usr/local/sbin
            cat > /usr/local/sbin/install-rbw <<'RBWINSTALL'
#!/bin/sh
# Install rbw on first boot: apt first (works if the image is testing-based),
# then cargo from source. Idempotent -- exits immediately once rbw is present.
# Runs from a TIMER, after boot completes, so it never blocks reaching a login.
set -u
export DEBIAN_FRONTEND=noninteractive
STAMP=/var/lib/.rbw-installed

command -v rbw >/dev/null 2>&1 && { touch "$STAMP" 2>/dev/null || true; exit 0; }

# On first boot the OS runs its own apt jobs (apt-daily, unattended-upgrades)
# that hold the dpkg lock. Rather than a fragile fuser loop, ask apt itself to
# wait for the frontend lock (built in; no extra tools). 'update' can still trip
# on the lists lock, so it stays non-fatal; the install commands do the waiting.
APTWAIT="-o DPkg::Lock::Timeout=300"

# shellcheck disable=SC2086
apt-get $APTWAIT update -qq 2>/dev/null || true
# shellcheck disable=SC2086
if apt-get $APTWAIT install -y --no-install-recommends rbw >/dev/null 2>&1 \
     && command -v rbw >/dev/null 2>&1; then
    echo "install-rbw: installed rbw from apt"
    touch "$STAMP" 2>/dev/null || true
    exit 0
fi

# Fall back to building from source, natively (fast on the Pi vs. under qemu).
# The Rust toolchain (~1 GB) and the build cache are only needed for this one
# build, so both are removed afterwards -- they used to stay behind in /usr and
# /root/.cargo, making the test Pi less like a stock one (and fuller).
HAD_CARGO=0; command -v cargo >/dev/null 2>&1 && HAD_CARGO=1
export CARGO_HOME=/var/tmp/install-rbw-cargo
tidy() {
    rm -rf "$CARGO_HOME"
    if [ "$HAD_CARGO" = 0 ]; then
        # shellcheck disable=SC2086
        apt-get $APTWAIT purge -y cargo rustc >/dev/null 2>&1 || true
        # shellcheck disable=SC2086
        apt-get $APTWAIT autoremove -y --purge >/dev/null 2>&1 || true
    fi
    apt-get clean >/dev/null 2>&1 || true
}
# shellcheck disable=SC2086
apt-get $APTWAIT install -y --no-install-recommends cargo rustc pkg-config >/dev/null 2>&1 || true
if command -v cargo >/dev/null 2>&1; then
    # Install to /usr/local so it lands on the root filesystem.
    if cargo install --locked --root /usr/local rbw >/dev/null 2>&1; then
        echo "install-rbw: built rbw from source"
        touch "$STAMP" 2>/dev/null || true
        tidy
        exit 0
    fi
fi
tidy
echo "install-rbw: FAILED to install rbw; will retry on next boot" >&2
exit 1
RBWINSTALL
            chmod 0755 /usr/local/sbin/install-rbw

            # A TIMER drives the install, not multi-user.target -- so it runs
            # AFTER boot finishes and never holds up the login prompt (the old
            # oneshot-on-multi-user.target design blocked boot for the whole
            # build; that was the hang). The service is Type=simple + a hard
            # timeout, so systemd tracks it in the background and kills it if it
            # ever wedges. The timer re-fires until the stamp file exists.
            cat > /etc/systemd/system/install-rbw.service <<'RBWUNIT'
[Unit]
Description=Install rbw (Bitwarden/Vaultwarden CLI) in the background
After=network-online.target
Wants=network-online.target
ConditionPathExists=!/var/lib/.rbw-installed

[Service]
Type=simple
# Never occupy the boot path and never wedge: hard cap the whole attempt. A
# source build is minutes on a Pi; 45 min is generous and self-terminating.
ExecStart=/usr/bin/timeout 2700 /usr/local/sbin/install-rbw
# Low priority so a source build doesn't fight foreground work.
Nice=10
IOSchedulingClass=idle
RBWUNIT

            cat > /etc/systemd/system/install-rbw.timer <<'RBWTIMER'
[Unit]
Description=Install rbw shortly after boot, retry until it succeeds
# Stop firing once rbw is installed.
ConditionPathExists=!/var/lib/.rbw-installed

[Timer]
# First tick a minute after boot (out of the boot path); retry every 10 min if
# it failed (no network yet, dpkg busy, etc.).
OnBootSec=1min
OnUnitInactiveSec=10min
AccuracySec=30s
Persistent=false

[Install]
WantedBy=timers.target
RBWTIMER

            # Enable the TIMER (not the service) so nothing blocks boot.
            systemctl enable install-rbw.timer >/dev/null 2>&1 || true
            RBW_OK=1   # a plan is in place; not a failure
            echo "rbw will be installed by a background timer after first boot (install-rbw.timer)"
        fi

        if [ "$RBW_OK" -eq 0 ]; then
            echo "WARNING: rbw was not installed and no first-boot install was scheduled." >&2
            echo "         Its config is still written, so on the Pi you only need to" >&2
            echo "         install the binary -- e.g. 'cargo install --locked rbw'." >&2
        fi
    fi

    # Write ~/.config/rbw/config.json directly rather than shelling out to
    # `rbw config set`: that needs a runtime dir for the agent socket, which a
    # chroot does not have. Writing the file is exactly what rbw itself does,
    # and it works whether or not the binary made it into the image.
    # base_url is the plain Vaultwarden URL -- rbw appends /api and /identity.
    if command -v python3 >/dev/null 2>&1; then
        install -d -m 0700 "$PHOME/.config" "$PHOME/.config/rbw"
        python3 - "$PHOME/.config/rbw/config.json" <<'PYRBW'
import json, os, sys
out = sys.argv[1]
email   = os.environ.get("VW_EMAIL", "").strip()
base    = os.environ.get("VW_SERVER_URL", "").strip().rstrip("/")
pinentry= os.environ.get("RBW_PINENTRY", "").strip() or "pinentry-curses"
try:
    lock = int(os.environ.get("RBW_LOCK_TIMEOUT", "3600"))
except ValueError:
    lock = 3600
if lock <= 0:
    lock = 3600
cfg = {
    "email": email or None,
    "sso_id": None,
    "base_url": base or None,
    "identity_url": None,
    "ui_url": None,
    "notifications_url": None,
    "lock_timeout": lock,
    "sync_interval": 3600,
    "pinentry": pinentry,
    "client_cert_path": None,
}
with open(out, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
PYRBW
        chmod 600 "$PHOME/.config/rbw/config.json"
        chown -R "$PUSER:$PUSER" "$PHOME/.config" 2>/dev/null || true
        echo "rbw configured: server=${VW_SERVER_URL:-<unset>} email=${VW_EMAIL:-<unset>} pinentry=${RBW_PINENTRY:-pinentry-curses}"
    else
        echo "WARNING: python3 missing; could not write rbw config" >&2
    fi
fi

# Enable SSH inside the image (survives reset).
if [ "${ENABLE_SSH:-1}" = "1" ]; then
    if ! systemctl enable ssh 2>/dev/null; then
        apt-get install -y openssh-server >/dev/null 2>&1 && systemctl enable ssh || true
    fi
fi

# --- Default Wi-Fi (baked in; survives reset) ------------------------------
# Bookworm/Trixie use NetworkManager, so this is a keyfile in
# /etc/NetworkManager/system-connections. It MUST be 0600 root:root or NM
# refuses to load it. Wi-Fi also stays rfkill-soft-blocked until the regulatory
# country is set, so we set that too.
if [ -n "${WIFI_SSID:-}" ]; then
    install -d -m 0755 /etc/NetworkManager/system-connections
    NMFILE=/etc/NetworkManager/system-connections/preconfigured.nmconnection
    NMUUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "$(date +%s)-0000-4000-8000-000000000000")"
    {
        echo "[connection]"
        echo "id=preconfigured"
        echo "uuid=$NMUUID"
        echo "type=wifi"
        echo "autoconnect=true"
        echo ""
        echo "[wifi]"
        echo "mode=infrastructure"
        echo "ssid=$WIFI_SSID"
        echo "hidden=false"
        echo ""
        if [ -n "${WIFI_PASSWORD:-}" ]; then
            echo "[wifi-security]"
            echo "key-mgmt=wpa-psk"
            echo "psk=$WIFI_PASSWORD"
            echo ""
        fi
        echo "[ipv4]"
        echo "method=auto"
        echo ""
        echo "[ipv6]"
        echo "addr-gen-mode=default"
        echo "method=auto"
    } > "$NMFILE"
    chmod 600 "$NMFILE"
    chown root:root "$NMFILE" 2>/dev/null || true

    # Unblock the radio and set the regulatory domain, else Wi-Fi stays dead.
    rfkill unblock wifi 2>/dev/null || true
    if command -v raspi-config >/dev/null 2>&1; then
        raspi-config nonint do_wifi_country "${WIFI_COUNTRY:-US}" 2>/dev/null || true
    fi
    echo "Wi-Fi configured: $WIFI_SSID (country ${WIFI_COUNTRY:-US})"
fi

# RPi OS's first-boot wizard reads userconf.txt from the boot partition. We
# create the user in the chroot instead (so it survives reset-to-stock), so this
# service has nothing to do and fails noisily on every boot. Turn it off.
systemctl disable userconfig.service 2>/dev/null || true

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

# --- Firefox enterprise policy: add-ons, Vaultwarden server, bookmarks ------
# policies.json is the supported way to force-install extensions, preseed the
# Bitwarden extension's self-hosted server URL (via the 3rdparty key), and pin
# bookmarks -- all of it lives in /etc, so it survives reset-to-stock.
#
# Add-on delivery: if XPIs were baked into the image at build time (see
# FF_ADDONS_BAKE), the policy installs them from local file:// paths, so nothing
# is fetched at launch. For any add-on that wasn't baked, the policy falls back
# to the addons.mozilla.org URL, which Firefox fetches at first launch (and which
# fails silently on captive/filtered/slow networks -- the reason baking exists).
if [ "$IS_DESKTOP" = "1" ] && { [ "${INSTALL_FF_ADDONS:-1}" = "1" ] || [ "${INSTALL_BW_EXT:-1}" = "1" ]; }; then
    if command -v python3 >/dev/null 2>&1; then
        # Build the JSON with python so quoting/escaping is always valid.
        POLICY_JSON="$(python3 <<'PYEOF'
import json, os

addons = os.environ.get("INSTALL_FF_ADDONS", "1") == "1"
bw      = os.environ.get("INSTALL_BW_EXT", "1") == "1"
vw_url  = os.environ.get("VW_SERVER_URL", "").strip()

AMO = "https://addons.mozilla.org/firefox/downloads/latest/%s/latest.xpi"
BW_ID = "{446900e4-71c2-419f-a6a7-df9c091e268b}"
XPI_DIR = "/usr/local/share/firefox-addons"

# Map of extension-id -> local filename for any .xpi baked in at build time.
# When present, we install from a file:// path so the Pi never has to reach
# addons.mozilla.org at launch (which fails on captive/filtered/slow networks).
baked = {}
try:
    with open("/tmp/.ff-xpi-map.txt") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if "\t" in line:
                _id, _file = line.split("\t", 1)
                if _id and _file:
                    baked[_id] = _file
except FileNotFoundError:
    pass

# Extensions are installed so they are REMOVABLE (the user can uninstall them
# and pin an older version when one breaks). Two delivery paths, both of which
# leave the user in full control:
#   * baked XPIs  -> installed as Firefox "distribution add-ons" (dropped into
#                    <firefox>/distribution/extensions/<id>.xpi by the chroot
#                    below). These install once on first-profile creation, are
#                    fully user-removable, and are NOT reinstalled after removal.
#   * not baked   -> listed under the Extensions:Install policy with the AMO URL.
#                    Install:-listed extensions are also user-removable (unlike
#                    ExtensionSettings force_installed, which locks them).
# We deliberately do NOT use ExtensionSettings force_installed anymore -- that
# was what made the add-ons impossible to remove.
install_list = []   # AMO URLs for add-ons that were NOT baked in
def want(ext_id, slug):
    if ext_id in baked:
        return          # delivered via distribution/extensions -> removable
    install_list.append(AMO % slug)

if addons:
    want("uBlock0@raymondhill.net", "ublock-origin")
    want("addon@darkreader.org", "darkreader")
if bw:
    want(BW_ID, "bitwarden-password-manager")

policies = {
    # Suppress Firefox's built-in default bookmarks AND smart bookmarks on first
    # run, so the only bookmarks are the ones defined below (removes the stock
    # Raspberry Pi / Firefox bookmark set).
    "NoDefaultBookmarks": True,
    # "always" = toolbar shown on every page, not just new tabs (the modern
    # Firefox default is "newtab", which is why this must be set explicitly).
    # Older Firefox took a boolean here; harmless if ignored, because the
    # Preferences entry below sets the underlying pref directly as well.
    "DisplayBookmarksToolbar": "always",
    "Preferences": {
        "browser.toolbars.bookmarks.visibility": {
            "Value": "always",
            # "default", not "locked", so the user can still hide it later.
            "Status": "default",
        }
    },
    "DontCheckDefaultBrowser": True,
    "OverrideFirstRunPage": "",
    # Placement "toolbar" puts each of these on the bookmarks toolbar itself
    # (rather than the bookmarks menu), with no enclosing folder.
    "Bookmarks": [
        {"Title": "Dashboard", "URL": "http://localhost:3000",       "Placement": "toolbar"},
        {"Title": "GMail",     "URL": "https://gmail.com",            "Placement": "toolbar"},
        {"Title": "GitHub",    "URL": "https://github.com",           "Placement": "toolbar"},
        {"Title": "Claude",    "URL": "https://claude.ai",            "Placement": "toolbar"},
        {"Title": "Gemini",    "URL": "https://gemini.google.com",    "Placement": "toolbar"},
        {"Title": "ChatGPT",   "URL": "https://chatgpt.com",          "Placement": "toolbar"},
    ],
}
if install_list:
    # One-time, user-removable install of any add-on that wasn't baked in.
    policies["Extensions"] = {"Install": install_list}
# Preseed the Bitwarden extension's self-hosted (Vaultwarden) server. Only the
# server URL can be set by policy -- the email + master password are typed once
# on the Pi at unlock. (Independent of how the extension is installed.)
if bw and vw_url:
    policies["3rdparty"] = {"Extensions": {BW_ID: {"environment": {"base": vw_url}}}}

print(json.dumps({"policies": policies}, indent=2))
PYEOF
)"
        if [ -n "$POLICY_JSON" ]; then
            # Deploy to every location Firefox looks in: distro dirs plus the
            # 'distribution' dir next to the binary (covers the Mozilla build).
            FFBIN="$(command -v firefox || command -v firefox-esr || true)"
            for d in /etc/firefox/policies /etc/firefox-esr/policies; do
                install -d -m 0755 "$d"
                printf '%s\n' "$POLICY_JSON" > "$d/policies.json"
                chmod 0644 "$d/policies.json"
            done
            if [ -n "$FFBIN" ]; then
                FFREAL="$(readlink -f "$FFBIN")"
                FFDIR="$(dirname "$FFREAL")/distribution"
                install -d -m 0755 "$FFDIR"
                printf '%s\n' "$POLICY_JSON" > "$FFDIR/policies.json"
                chmod 0644 "$FFDIR/policies.json"
                # Primary delivery for baked add-ons: drop each XPI into Firefox's
                # own distribution/extensions dir, named <ext-id>.xpi. Firefox
                # installs these as "distribution add-ons" on first-profile
                # creation, with NO network -- and, crucially, they are fully
                # user-removable and are NOT reinstalled after the user removes
                # them (so you can uninstall and pin an older version). This is
                # why baked add-ons are intentionally left out of the policy's
                # Install list above.
                if [ -s /tmp/.ff-xpi-map.txt ] && [ -d /usr/local/share/firefox-addons ]; then
                    install -d -m 0755 "$FFDIR/extensions"
                    while IFS="$(printf '\t')" read -r _eid _efile; do
                        [ -n "$_eid" ] && [ -f "/usr/local/share/firefox-addons/$_efile" ] || continue
                        install -m 0644 "/usr/local/share/firefox-addons/$_efile" \
                            "$FFDIR/extensions/${_eid}.xpi"
                    done < /tmp/.ff-xpi-map.txt
                fi
            fi
            echo "Firefox policies written (add-ons, bookmarks${VW_SERVER_URL:+, Vaultwarden server})"
            if [ -s /tmp/.ff-xpi-map.txt ]; then
                echo "  add-ons baked into image (installed from local files, no network needed):"
                sed 's/^/    /; s/\t/  ->  /' /tmp/.ff-xpi-map.txt
            fi
        else
            echo "WARNING: failed to build Firefox policies.json" >&2
        fi
        rm -f /tmp/.ff-xpi-map.txt
    else
        echo "WARNING: python3 not found in chroot; skipping Firefox policies" >&2
    fi
fi

# --- System-wide dark theme (desktop images only) --------------------------
# The blunt, reliable approach: force the dark GTK theme for every GTK app, for
# every user, via /etc/environment. This sidesteps the per-user Appearance
# Settings / wayfire config that is awkward to bake in headlessly. Baked into
# the snapshot, so it survives reset-to-stock.
if [ "$IS_DESKTOP" = "1" ] && [ "${DARK_THEME:-1}" = "1" ]; then
    # Undo any old GTK_THEME override -- forcing a foreign theme via the env var
    # is exactly what broke context menus. We select the theme by NAME instead.
    if [ -f /etc/environment ]; then
        sed -i '/^GTK_THEME=/d' /etc/environment
    fi

    # Prefer PiXnoir (the Pi's native dark theme) when it's present on the image;
    # fall back to just the prefer-dark hint if it isn't (still menu-safe).
    if [ -d /usr/share/themes/PiXnoir ]; then
        _THEME=PiXnoir
    else
        _THEME=""
    fi

    # 1) dconf system default -- the desktop reads
    #    org.gnome.desktop.interface gtk-theme (this is what Appearance Settings
    #    sets). A system default keeps it user-overridable later.
    install -d -m 0755 /etc/dconf/profile /etc/dconf/db/local.d
    if [ ! -f /etc/dconf/profile/user ] || ! grep -q '^system-db:local' /etc/dconf/profile/user; then
        printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
    fi
    {
        echo '[org/gnome/desktop/interface]'
        [ -n "$_THEME" ] && echo "gtk-theme='$_THEME'"
        echo "color-scheme='prefer-dark'"
    } > /etc/dconf/db/local.d/00-dark-theme
    dconf update 2>/dev/null || true

    # 2) GTK settings.ini (system-wide) for apps that read it directly rather
    #    than via gsettings -- theme name + prefer-dark hint.
    for _g in /etc/gtk-3.0 /etc/gtk-4.0; do
        install -d -m 0755 "$_g"
        _s="$_g/settings.ini"
        [ -f "$_s" ] || printf '[Settings]\n' > "$_s"
        grep -q '^\[Settings\]' "$_s" || printf '[Settings]\n' >> "$_s"
        if [ -n "$_THEME" ]; then
            if grep -q '^gtk-theme-name' "$_s"; then
                sed -i "s|^gtk-theme-name.*|gtk-theme-name=$_THEME|" "$_s"
            else
                sed -i "/^\[Settings\]/a gtk-theme-name=$_THEME" "$_s"
            fi
        fi
        if grep -q '^gtk-application-prefer-dark-theme' "$_s"; then
            sed -i 's|^gtk-application-prefer-dark-theme.*|gtk-application-prefer-dark-theme=1|' "$_s"
        else
            sed -i '/^\[Settings\]/a gtk-application-prefer-dark-theme=1' "$_s"
        fi
    done
    unset _g _s
    echo "Dark theme: ${_THEME:-prefer-dark} set via dconf + GTK settings (menu-compatible)"
    unset _THEME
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

# Empty the package download cache, as a stock image ships it.
apt-get clean >/dev/null 2>&1 || true
CHROOT

umount "$MNT_ROOT/run"  2>/dev/null || true
umount "$MNT_ROOT/sys"  2>/dev/null || true
umount "$MNT_ROOT/proc" 2>/dev/null || true
umount "$MNT_ROOT/dev"  2>/dev/null || true
if [ "$NEED_QEMU" -eq 1 ]; then rm -f "$MNT_ROOT/usr/bin/qemu-aarch64-static" 2>/dev/null || true; fi

# Prove the SSH keys in the image are byte-for-byte what was supplied (a
# damaged key in the snapshot would come back after every reset).
if [ -n "$SSH_IMPORT_DIR" ]; then
    if [ -n "$USERNAME" ]; then
        _sshdst="$MNT_ROOT$(awk -F: -v u="$USERNAME" '$1==u{print $6}' "$MNT_ROOT/etc/passwd")/.ssh"
    else
        _sshdst="$MNT_ROOT/root/.ssh"
    fi
    sync
    ( cd "$SSH_IMPORT_DIR" && find . -type f -exec sha256sum {} + ) \
        | ( cd "$_sshdst" && sha256sum -c --quiet ) \
        || die "SSH keys in the image do not match $SSH_IMPORT_DIR."
    log "SSH keys verified in image: $(find "$SSH_IMPORT_DIR" -type f | wc -l) file(s) match."
    unset _sshdst
fi

# ------------------- 6. snapshot pristine root -> recovery ------------------
# Stage the pristine boot-partition files BEFORE unmounting p1 -- these are what
# reset-to-stock puts back so hardware config (I2C/SPI/overlays) reverts too.
BOOT_STAGE="$WORKDIR/boot-pristine"
rm -rf "$BOOT_STAGE"; mkdir -p "$BOOT_STAGE"
if [ -n "$RESTORE_BOOT_FILES" ]; then
    read -r -a _rbf <<< "$RESTORE_BOOT_FILES"
    for _f in "${_rbf[@]}"; do
        if [ -f "$MNT_ROOT/boot/firmware/$_f" ]; then
            cp -a "$MNT_ROOT/boot/firmware/$_f" "$BOOT_STAGE/$_f"
            log "Staged pristine boot file: $_f"
        else
            warn "RESTORE_BOOT_FILES: '$_f' not present in bootfs; skipping."
        fi
    done
    unset _rbf _f
fi

log "Unmounting root and zeroing free space for a small snapshot..."
umount "$MNT_ROOT/boot/firmware"
umount "$MNT_ROOT"
e2fsck -fy "$P2" || true
zerofree "$P2"
if command -v fsck.vfat >/dev/null 2>&1; then
    fsck.vfat -a "$P1" >/dev/null 2>&1 || true   # tidy the FAT before snapshotting it
fi

log "Snapshotting root (zstd -${ZSTD_LEVEL})..."
MNT_REC="$WORKDIR/mnt-rec"
mkdir -p "$MNT_REC"
mount "$P3" "$MNT_REC"

# Pristine boot files travel in the recovery partition alongside the snapshot,
# so the initramfs can put them back during a reset.
if [ -n "$(ls -A "$BOOT_STAGE" 2>/dev/null)" ]; then
    mkdir -p "$MNT_REC/boot"
    cp -a "$BOOT_STAGE/." "$MNT_REC/boot/"
    sync
    log "Recovery partition carries pristine: $(ls "$MNT_REC/boot" | tr '\n' ' ')"
fi
# -f is REQUIRED: zstd refuses to read a block device ("not a regular file --
# ignored") without it, and would silently write an empty snapshot.
zstd -f --check -"${ZSTD_LEVEL}" -T0 -c "$P2" > "$MNT_REC/root.img.zst"
sync

# Whole boot partition (RESTORE_BOOT_MODE=full), taken now that it is
# unmounted and final. Its exact size is stored next to it; the reset refuses
# to write it onto a boot partition of any other size.
if [ "$RESTORE_BOOT_MODE" = full ]; then
    log "Snapshotting boot partition (p1)..."
    zstd -f --check -"${ZSTD_LEVEL}" -T0 -c "$P1" > "$MNT_REC/boot.img.zst"
    blockdev --getsize64 "$P1" > "$MNT_REC/boot.img.size"
    sync
    zstd -t "$MNT_REC/boot.img.zst" || die "Boot snapshot failed its own integrity check."
    [ "$(zstd -dc "$MNT_REC/boot.img.zst" | wc -c)" = "$(cat "$MNT_REC/boot.img.size")" ] \
        || die "Boot snapshot size does not match the boot partition."
    log "Boot snapshot written: $(du -h "$MNT_REC/boot.img.zst" | awk '{print $1}')"
fi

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
echo "  SSH keys: ${SSH_IMPORT_DIR:-<none imported>}"
echo "  Git:      ${GIT_USERNAME:-<unset>} <${GIT_EMAIL:-unset}>"
echo "  Vault:    ${VW_SERVER_URL:-<server not set>}  (account ${VW_EMAIL:-<not set>})"
echo "            master password is NOT stored anywhere in the image"
if [ "$INSTALL_RBW" = "1" ]; then
    echo "  rbw CLI:  configured (pinentry $RBW_PINENTRY, lock timeout ${RBW_LOCK_TIMEOUT}s)"
    if [ "$RBW_INSTALL_METHOD" = "firstboot" ]; then
        echo "            binary installs via background timer after boot (survives reset)"
    else
        echo "            install method: $RBW_INSTALL_METHOD; config written regardless"
    fi
else
    echo "  rbw CLI:  skipped"
fi
echo "  BW addon: $([ "$INSTALL_BW_EXT" = "1" ] && echo "Firefox extension, server preset" || echo "skipped")"
echo "  Firefox:  $([ "$INSTALL_FF_ADDONS" = "1" ] && echo "uBlock Origin + Dark Reader + bookmarks" || echo "bookmarks only")"
echo "            add-ons user-removable (distribution add-ons); default Pi bookmarks removed"
echo "            $([ "$FF_ADDONS_BAKE" = "1" ] && echo "add-ons baked into image (no network needed at boot)" || echo "add-ons fetched from AMO at first launch")"
echo "  Theme:    $([ "$DARK_THEME" = "1" ] && echo "dark (PiXnoir, via dconf -- menu-compatible)" || echo "stock/light") -- desktop only"
if [ -n "$WIFI_SSID" ]; then
    echo "  Wi-Fi:    $WIFI_SSID ($([ -n "$WIFI_PASSWORD" ] && echo "WPA-PSK" || echo "open"), country $WIFI_COUNTRY)"
else
    echo "  Wi-Fi:    <none configured>"
fi
if [ "$SENSORNET_LAN" = "1" ]; then
    echo "  Wired:    sensornet-lan on $SENSORNET_IFACE (${SENSORNET_ADDRESS:-DHCP}), never default route, no DNS"
fi
echo "  Recovery: on-device command  ->  sudo reset-to-stock"
case "$RESTORE_BOOT_MODE" in
    full)  echo "            reverts root + the WHOLE boot partition" ;;
    files) echo "            reverts root + boot files: ${RESTORE_BOOT_FILES:-<none>}" ;;
    none)  echo "            reverts root only (boot partition left untouched)" ;;
esac
echo "            (user, hostname and SSH are baked in, so they survive a reset)"
echo
echo "  Optional: compress for storage/transfer:"
echo "      xz -T0 -9 '$OUTPUT'      # -> ${OUTPUT}.xz"
