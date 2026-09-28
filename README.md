# Raspberry Pi OS Recovery Image Builder

Build a Raspberry Pi OS image with a built-in **recovery partition**. A single
command on the running Pi — `sudo reset-to-stock` — wipes the OS and restores it
to a pristine, pre-configured state, with no re-flashing and no host machine
needed.

**What it is for: a test bench.** The Pi should look like a freshly installed
Raspberry Pi OS, plus a few conveniences for testing (your user, locale,
SSH, Wi-Fi, browser setup). You run an installer on it, such as the sensor
array's `initialize.sh`, check the result, then `reset-to-stock` and do it
again. **Nothing survives a reset:** databases, services, packages, boot-config
edits and files on the boot partition all go. The image knows nothing about
the software being tested; it is never used with real data.

- **`build-recovery-image.sh`** — builds the image.
- **`tools/verify-image.sh`** — checks a built image before you flash it.
- **`README.md`** — this file.
- **`DEVELOPMENT-REPORT.md`** — the issues hit during development and their fixes.

---

## What it produces

A `.img` with three partitions (default sizes):

| Part | Label | Size | Contents | On reset |
|------|-------|------|----------|----------|
| p1 | `bootfs` | 512 MiB | firmware, kernel, config.txt, recovery initramfs | **wiped & restored** |
| p2 | `rootfs` | 16 GiB | the running OS | **wiped & restored** |
| p3 | `recovery` | 4 GiB | compressed pristine snapshots of p1 and p2 | read-only source |

The image file is about 20.5 GiB, mostly empty space, so it compresses very
well. The rest of a 64 GB eMMC is left unused. To use more of it, raise
`ROOT_SIZE_MB`; the image and the flashing time grow to match.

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
        USERNAME=feedlab PASSWORD='yourpass' NEW_HOSTNAME=sensor-array \
        ./build-recovery-image.sh
```
For the sensor array, keep the hostname `sensor-array`: the logger stamps it
on every reading as the array's name.

Watch the end of the build for these confirmation lines — if any are missing,
something didn't apply and you should not flash:
```
Locale: en_US.UTF-8
Keyboard (console): us
Keyboard (desktop): us seeded (wayfire/labwc/X11)
Created user: feedlab
Desktop autologin set to: feedlab (wizard removed)     # desktop variant only
Boot snapshot written: <size>
Snapshot written: <size>
```

The output image is `rpi-recovery-build/rpios-recovery.img`. Check it before
flashing. The check is read-only, prints PASS/FAIL per item and opens its log
at the end:
```bash
sudo tools/verify-image.sh --full
```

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
| `RPIOS_VARIANT` | `raspios_arm64` | desktop; or `raspios_lite_arm64` / `raspios_full_arm64` |
| `ROOT_SIZE_MB` | `16384` | Final root partition size (auto-resize is disabled) |
| `ROOT_GROW_MB` | — | Old style: MiB to *add* to the stock root. Use this or `ROOT_SIZE_MB`, not both |
| `RECOVERY_SIZE_MB` | `4096` | Recovery partition size. **Must exceed both snapshots** (desktop root ~1.5 GB) |
| `RESTORE_BOOT_MODE` | `full` | `full`: reset restores all of p1. `files`: only `RESTORE_BOOT_FILES`. `none`: p1 untouched |
| `SENSORNET_LAN` | `1` | Wired profile that never takes the default route (see below). `0` = stock behaviour |
| `SENSORNET_IFACE` | `eth0` | Ethernet interface for that profile |
| `SENSORNET_ADDRESS` | — | Fixed wired address, e.g. `192.168.1.2/24`. Empty = DHCP |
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

**3. Flash — always with `nocreat`** (about 20.5 GiB, so allow 4–7 minutes):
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
cat /boot/firmware/.recovery-ran    # "restored root + whole boot partition", no FAIL: line
whoami ; hostname                   # your user + hostname, intact
```

`.recovery-ran` is a breadcrumb the initramfs writes when the recovery hook runs.
If it's absent, the hook didn't fire; if it has a `FAIL:` line, it ran but
couldn't resolve a device (the line names which). Both point at
[troubleshooting](#troubleshooting).

---

## Testing an installer (e.g. the sensor array's `initialize.sh`)

One cycle. Repeat it as often as you like; step 6 makes the next run start
from stock again.

1. **Start from stock.** Flash, or `sudo reset-to-stock` (type `STOCK`).
   Confirm `cat /boot/firmware/.recovery-ran` shows no `FAIL:`.
2. **Confirm the Pi is stock.** Nothing from the software under test should
   exist yet: no repo, no `/var/lib/sensorarray`, no Grafana or Mosquitto, and
   no extra I2C lines in `/boot/firmware/config.txt`.
3. **Install exactly as a new user would.** Clone the repo fresh, then run
   `control_scripts/initialize.sh`.
4. **Reboot.** Run the installer a second time if it asks you to; for example,
   the `i2c` group only exists after the first reboot.
5. **Check the result.** The services are running, the ports answer (Grafana
   3000, Mosquitto 1883), and the SQLite database and Grafana's database were
   created from scratch.
6. **Reset.** `sudo reset-to-stock` wipes all of it, including the
   `config.txt` edits and the `config.txt.bak.*` copies on the boot partition.

---

## Wired sensor-net LAN (part of the test environment)

Internet comes over Wi-Fi. Ethernet goes to a router with no internet, where
the ESP32 nodes publish MQTT to this Pi's broker. By default NetworkManager
makes Ethernet the default route and uses its DNS, so the Pi loses internet.

With `SENSORNET_LAN=1` (the default), the image carries its own profile,
`/etc/NetworkManager/system-connections/sensornet-lan.nmconnection` (mode 600,
root). It sets `never-default=true` and `ignore-auto-dns=true` for IPv4 and
IPv6. A `conf.d` setting stops NetworkManager creating "Wired connection 1" for
that port. The profile is on root, so it is in the snapshot and survives a reset.

**This belongs to the test environment, not to the software under test.** It
exists because this bench has internet on one router (Wi-Fi) and the sensors
on another with no internet (Ethernet), which a normal deployment does not.
The software being tested must not change the Pi's networking; this setting
lives only in the image. Build with `SENSORNET_LAN=0` for stock network
behaviour.

**Keep the Pi's wired address fixed.** The nodes' `secrets.yaml` holds the
broker address. Either reserve an address for the Pi's Ethernet MAC address in
the sensor-net router (`ip link show eth0`, the `link/ether` value, which is
fixed on a CM5), or build with `SENSORNET_ADDRESS=192.168.1.2/24`. Either way,
pick an address outside the router's DHCP pool.

**Watch for a subnet clash:** if the Wi-Fi network also uses 192.168.1.x, the
Pi has two routes to the same addresses and traffic can leave through the wrong
port. If so, move the sensor-net router to another range.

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

`reset-to-stock` doesn't wipe anything itself, because it can't safely
overwrite the system it's running from. It drops a flag file
(`/boot/firmware/.restore-stock`) and reboots. On the next boot, a script in the
**initramfs** (a small system loaded into memory) runs *before* root is mounted:

1. It checks both snapshots (`zstd -t`) and that the boot snapshot is exactly
   the size of the boot partition.
2. It streams the root snapshot onto the root partition and runs
   `e2fsck`/`resize2fs`.
3. It streams the boot snapshot onto the boot partition. This is safe because
   the initramfs is already in memory.
4. It continues booting into the restored system. The fresh boot partition
   has no flag file, so the reset doesn't repeat.

If either snapshot fails its check, it aborts before writing anything and
keeps the current system, so a corrupt snapshot can't brick the box. A power
cut *during* the few seconds of the boot-partition write would need a re-flash.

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
| Internet drops when Ethernet is plugged in | `nmcli -f NAME,DEVICE connection show --active` should show `sensornet-lan` on `eth0`. If `ip link` names the port differently, rebuild with `SENSORNET_IFACE=<name>`. |
| `.recovery-ran` says `FAIL: boot snapshot ...` | The boot snapshot was damaged or doesn't match p1; nothing was changed. Re-flash the image. |
| Build: `SSH_IMPORT_DIR: ... all zero bytes` | That key file is damaged on the build host. Replace it; the build refuses to bake it in. |
| Build: `umount: target is busy` | Leftover mounts: `sudo umount -l rpi-recovery-build/mnt-root/{run,sys,proc,dev,boot/firmware}; sudo umount -l rpi-recovery-build/mnt-root; sudo losetup -D` |

See `DEVELOPMENT-REPORT.md` for the full account of each of these.
