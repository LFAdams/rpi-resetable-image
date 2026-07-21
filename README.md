# Raspberry Pi OS Recovery Image Builder

Build a Raspberry Pi OS image with a built-in **recovery partition**. A single
command on the running Pi — `sudo reset-to-stock` — wipes the OS and restores it
to a pristine, pre-configured state, with no re-flashing and no host machine
needed. Designed for headless/appliance deployments (e.g. a CM5 sensor node)
where you want a reliable "factory reset" in the field.

- **`build-recovery-image.sh`** — builds the image.
- **`README.md`** — this file.
- **`DEVELOPMENT-REPORT.md`** — the issues hit during development and their fixes.

---

## What it produces

A `.img` with three partitions:

| Part | Label | Contents | On reset |
|------|-------|----------|----------|
| p1 | `bootfs` | firmware, kernel, recovery initramfs | preserved |
| p2 | `rootfs` | the running OS | **wiped & restored** |
| p3 | `recovery` | compressed pristine snapshot of the OS | read-only source |

"Stock" = the state of the OS **at build time**: your user, hostname, locale,
keyboard, SSH, browser — everything baked in by the build. A reset returns the
Pi to exactly that. It does **not** include anything you install after flashing
(see [Re-baselining](#re-baselining-after-you-provision)).

---

## Requirements

Best run on a **64-bit Raspberry Pi OS** host (native — no emulation). Also runs
on x86_64 (Arch/Debian) with `qemu-user-static` for the cross-arch chroot.

**Raspberry Pi OS / Debian host:**
```bash
sudo apt install curl xz-utils zstd parted e2fsprogs dosfstools zerofree util-linux
```

**Arch host (cross-build):**
```bash
sudo pacman -S curl xz zstd parted e2fsprogs dosfstools util-linux \
               qemu-user-static qemu-user-static-binfmt
yay -S zerofree                    # AUR
sudo systemctl restart systemd-binfmt
```

You also need `rpiboot` (usbboot) on whichever machine flashes the eMMC — see
[Flashing](#flashing-a-cm5-emmc).

---

## Quick start

### 1. Build

Interactive — it prompts for user, password, hostname, locale, timezone, keyboard:
```bash
sudo ./build-recovery-image.sh
```

Non-interactive — pass everything as environment variables (`sudo -E` preserves them):
```bash
sudo -E RPIOS_VARIANT=raspios_arm64 \
        ROOT_GROW_MB=6144 RECOVERY_SIZE_MB=3072 \
        USERNAME=feedlab PASSWORD='yourpass' NEW_HOSTNAME=sensor-array \
        ./build-recovery-image.sh
```

Watch the end of the build for these confirmation lines — if any are missing,
something didn't apply and you should not flash:
```
Locale: en_US.UTF-8
Keyboard (console): us
Keyboard (desktop): us seeded (wayfire/labwc/X11)
Created user: feedlab
Desktop autologin set to: feedlab (wizard removed)     # desktop variant only
Snapshot written: <size>
```

The output image is `rpi-recovery-build/rpios-recovery.img`.

### 2. Flash

See [Flashing a CM5 eMMC](#flashing-a-cm5-emmc) below.

### 3. Use recovery

On the running Pi:
```bash
sudo reset-to-stock
```
Type `STOCK` to confirm. It reboots, the initramfs restores the snapshot over the
root filesystem, and the Pi comes back in its pristine state — same user,
hostname, and settings.

---

## Configuration (environment variables)

| Variable | Default | Purpose |
|----------|---------|---------|
| `RPIOS_VARIANT` | `raspios_lite_arm64` | `raspios_arm64` (desktop) or `raspios_full_arm64` |
| `ROOT_GROW_MB` | `4096` | Extra root space (auto-resize is disabled). Desktop wants ~6144+ |
| `RECOVERY_SIZE_MB` | `2048` | Recovery partition size. **Must exceed the snapshot** (Lite ~600 MB, desktop ~1.5 GB) |
| `ZSTD_LEVEL` | `15` | Snapshot compression (1–19). Lower = faster build, bigger snapshot |
| `USERNAME` | *(prompted)* | Account created in the image; survives reset |
| `PASSWORD` | *(prompted)* | Hashed inside the image |
| `NEW_HOSTNAME` | *(prompted)* | **Not** `HOSTNAME` (that's a shell builtin) |
| `LOCALE` | `en_US.UTF-8` | RPi OS otherwise defaults to GB |
| `TIMEZONE` | `America/New_York` | Display only; UTC-aware code is unaffected |
| `KEYMAP` | `us` | Console **and** desktop keyboard layout |
| `ENABLE_SSH` | `1` | Enable sshd in the image |
| `IMAGE_XZ` | — | Use an already-downloaded `.img.xz`, skip the download |
| `IMAGE_URL` | — | Override the download URL |

Slow connection? Download the `.img.xz` once by any means and pass
`IMAGE_XZ=/path/to/it.img.xz` so the script reuses it every build.

---

## Flashing a CM5 eMMC

The CM5's eMMC has no card slot, so you expose it over USB with `rpiboot`, then
`dd` to it. `rpiboot` needs no internet, so you can build on a fast-network Pi
and flash from any machine (copy the `.img` over your LAN).

**Install rpiboot:**
```bash
# Debian/RPi OS:  sudo apt install rpiboot
# Arch:           paru -S rpiboot
# or from source: git clone --depth 1 https://github.com/raspberrypi/usbboot
#                 cd usbboot && make
```

**1. Put the CM5 in rpiboot mode:** fit the `nRPIBOOT` / EMMC_DISABLE jumper,
connect USB-C (slave port) to the host, apply power.

**2. Enumerate — and WAIT for the real device:**
```bash
cd usbboot && sudo ./rpiboot      # or `sudo rpiboot` if installed
# "Second stage boot server done" does NOT mean ready. Wait, then:
lsblk -o NAME,SIZE,TYPE | grep sd   # wait until it says 'disk'
ls -l /dev/sda                      # MUST start with 'b' (block device)
```

> ⚠️ **Do not `dd` until `ls -l /dev/sda` shows a leading `b`.** If you write
> before the device enumerates, `dd` creates an ~8 GB *file* named `/dev/sda`
> that shadows the real device forever. See the Development Report.

**3. Flash — always with `nocreat`:**
```bash
sudo dd if=rpi-recovery-build/rpios-recovery.img of=/dev/sda \
        bs=4M conv=fsync,nocreat status=progress
sync
```
Expect **~50–100 MB/s**. If you see GB/s, you're writing to a file — Ctrl-C.
`nocreat` makes `dd` fail rather than create a shadow file if the device is absent.

**4. Verify before booting:**
```bash
sudo partprobe /dev/sda
sudo mount -o ro /dev/disk/by-label/recovery /mnt && \
  ls -lh /mnt/root.img.zst && sudo umount /mnt      # snapshot present?
```

**5. Boot:** power off, remove the `nRPIBOOT` jumper, unplug USB-C, power on.

---

## Verifying recovery works

After flashing and first boot, prove the round-trip once:
```bash
sudo touch /etc/test-canary
sudo reset-to-stock                 # type STOCK; it reboots and restores
# after it comes back:
ls /etc/test-canary                 # should be GONE
cat /boot/firmware/.recovery-ran    # should exist, with no FAIL: line
whoami ; hostname                   # your user + hostname, intact
```

`.recovery-ran` is a breadcrumb the initramfs writes when the recovery hook runs.
If it's absent, the hook didn't fire; if it has a `FAIL:` line, it ran but
couldn't resolve a device (the line names which). Both point at
[troubleshooting](#troubleshooting).

---

## Re-baselining after you provision

"Stock" is frozen at build time. Once you've installed and configured the actual
workload (sensor stack, Grafana, etc.) and want *that* to be the reset target,
**rebuild the image from the fully-provisioned system** — or script your
provisioning so a rebuild reproduces it. Otherwise a future `reset-to-stock`
discards your deployment and returns to the bare baseline.

Recommended pattern: keep your provisioning steps in a script, run it in the
build (or after first boot before you snapshot), and treat "rebuild" as the way
you cut a new baseline.

---

## How it works (short version)

`reset-to-stock` doesn't wipe anything itself — it can't safely overwrite the
root it's running from. It drops a flag file (`/boot/firmware/.restore-stock`)
and reboots. On the next boot, a script in the **initramfs** runs *before* root
is mounted: it verifies the snapshot (`zstd -t`), streams it onto the root
partition, runs `e2fsck`/`resize2fs`, clears the flag, and continues booting into
the restored system. If the snapshot fails verification it aborts and keeps the
current root, so a corrupt snapshot can't brick the box.

Full detail and the reasoning behind each design choice is in
`DEVELOPMENT-REPORT.md`.

---

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| `dd` runs at GB/s, dies "No space left" | Writing to a *file*, not the eMMC — device not enumerated. `rm -f /dev/sda`, re-run rpiboot, wait for `ls -l /dev/sda` to show `b`, use `conv=fsync,nocreat`. |
| Boots to **emergency mode** after reset | fstab/PARTUUID mismatch — fixed by the label-based build. If seen on an old image, rebuild with the current script. |
| `reset-to-stock` leaves the canary | Recovery hook didn't run. Check `cat /boot/firmware/.recovery-ran`. On a CM5, verify `initramfs_2712` (not `initramfs8`) contains the hook. Rebuild with the current script, which builds all kernels. |
| Desktop first-boot wizard appears / blank desktop | Autologin still points at the wizard user. Current script sets desktop autologin to your user and removes piwiz. |
| Keyboard is British on desktop | Desktop layout is separate from console. Current script seeds both. |
| Build: `useradd`/`update-initramfs: command not found` | `PATH` missing `sbin` in the chroot — fixed in current script. |
| Build: `zstd: ... not a regular file -- ignored` | Needs `zstd -f` — fixed in current script. |
| Build: `zerofree: command not found` (Arch) | `paru -S zerofree` (AUR). |
| Build: `umount: target is busy` | Leftover mounts: `sudo umount -l rpi-recovery-build/mnt-root/{run,sys,proc,dev,boot/firmware}; sudo umount -l rpi-recovery-build/mnt-root; sudo losetup -D` |

See `DEVELOPMENT-REPORT.md` for the full account of each of these.
