# Development Report — Raspberry Pi OS Recovery Image Builder

This documents the issues encountered while building and validating the recovery
image system, what caused each, and how it was fixed. It doubles as a design
rationale and a debugging reference for anyone maintaining the script.

The goal throughout: an image with a recovery partition that restores the OS to a
pristine, pre-configured state via a single `reset-to-stock` command, deployable
to a CM5 and resettable in the field with no host machine.

---

## Architecture summary

Three partitions: `bootfs` (p1, FAT32), `rootfs` (p2, ext4, the OS), `recovery`
(p3, ext4, holding `root.img.zst` — a zerofree'd, zstd-compressed snapshot of
the root filesystem taken at build time).

The reset is split in two because you cannot safely overwrite the root filesystem
you are currently running from:

1. **`reset-to-stock`** (userspace) — validates, drops a flag file on the boot
   partition, reboots. Does no wiping.
2. **initramfs `init-premount` hook** — runs on the next boot *before* root is
   mounted (the only safe moment to overwrite it). Checks the flag; if set,
   verifies the snapshot with `zstd -t`, streams it onto the root block device,
   runs `e2fsck` + `resize2fs`, clears the flag, and continues boot.

Everything the deployment needs (user, hostname, locale, keyboard, SSH) is baked
into the **root filesystem** in a chroot at build time, so it is captured in the
snapshot and survives a reset. This was a deliberate correction — see Issue 5.

---

## Issues and fixes

### 1. Download URL returned 404

**Symptom:** `Could not resolve .../raspios_lite_arm64/raspios_lite_arm64_latest`.

**Cause:** the `_latest` redirect lives at the **root** of the download host, not
under the variant directory. The script had nested it one level too deep.

**Fix:** point at `https://downloads.raspberrypi.com/<variant>_latest`. Also
added `IMAGE_XZ` (reuse an already-downloaded file) and `IMAGE_URL` (override),
and `curl -C -` to resume partial downloads — all valuable on a slow link.

---

### 2. `zerofree` missing on Arch

**Symptom:** build aborts, `zerofree` not found.

**Cause:** `zerofree` is not in Arch's official repos.

**Fix:** documented as an AUR package (`paru -S zerofree`). `zerofree` zeroes the
ext4 free space before snapshotting so the compressed image stays small.

---

### 3. `command not found` for `useradd` / `update-initramfs` in the chroot

**Symptom:** on an Arch host, the chroot steps failed with
`useradd: command not found` and `update-initramfs: command not found`, while
`locale-gen` and others worked. The build "completed" but produced an image with
no user and no initramfs.

**Cause:** `chroot` inherits the caller's `PATH`. Arch omits the `sbin`
directories from `PATH` for non-login shells; the failing tools live in
`/usr/sbin`, the working ones in `/usr/bin`.

**Fix:** pin a Debian-correct `PATH` inside the chroot
(`/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`). Separately,
this exposed that several steps used `|| true` and silently continued on
failure — those were changed to **fatal** checks (Issue 4).

---

### 4. Silent partial builds

**Symptom:** builds that had actually failed (no user, no initramfs) still exited
0 and produced a plausible-looking `.img`.

**Cause:** defensive `|| true` on critical steps turned hard failures into
warnings.

**Fix:** critical steps now abort the build with a `FATAL:` message —
missing `update-initramfs`, no initramfs produced, missing `useradd`, an
implausibly small snapshot, a failed snapshot integrity check, and a stale
initramfs (Issue 10). The principle: a recovery system that silently ships
broken is worse than one that fails loudly at build time.

---

### 5. Provisioning did not survive a reset (design flaw)

**Symptom:** conceptual — the original design wrote the user via `userconf.txt`
and enabled SSH via a boot-partition flag file.

**Cause:** both mechanisms live on the **boot** partition and are consumed on
first boot. A reset only restores **root**, and the snapshot is taken *before*
first boot. So after a reset, `userconf.txt` is gone, no user is recreated, and
you are locked out.

**Fix:** create the user, set the password, enable SSH, and set the hostname
**in the chroot**, so they are part of the root snapshot and survive a reset.
This is the correct place for anything that must persist through recovery.
Localisation (Issue 6) and the wizard/browser settings (Issues 8–9) follow the
same rule.

---

### 6. GB locale / keyboard / timezone

**Symptom:** console keyboard typed British; logs in UK time.

**Cause:** Raspberry Pi OS ships GB defaults.

**Fix:** set `LOCALE`, `TIMEZONE`, `KEYMAP` in the chroot (default US /
`America/New_York` / `us`), via `/etc/locale.gen` + `locale-gen`, an
`/etc/localtime` symlink + `dpkg-reconfigure tzdata`, and `/etc/default/keyboard`
+ `dpkg-reconfigure keyboard-configuration`. Note: the timezone is display-only;
timezone-aware code (e.g. `datetime.now(timezone.utc)`) is unaffected and keeps
logging UTC by design.

---

### 7. `zstd` wrote a 0-byte snapshot

**Symptom:** `zstd: /dev/loopXp2 is not a regular file -- ignored`, then an empty
`root.img.zst`. The build "finished" with a non-functional recovery partition.

**Cause:** `zstd` refuses to read a block device without `-f`.

**Fix:** `zstd -f`. Added `--check` so the snapshot carries a content checksum,
plus two guards: abort if the snapshot is implausibly small (<100 MB), and run
`zstd -t` on it immediately after writing. The same `zstd -t` runs in the
initramfs before restoring, so a corrupt snapshot aborts the restore and keeps
the working root instead of overwriting it with garbage.

---

### 8. Desktop first-boot wizard / blank desktop

**Symptom:** on the desktop variant, first boot showed the setup wizard even
though the user was pre-created. After deleting `piwiz.desktop`, boot landed on
the wizard's wallpaper with **no panel and no desktop** — a login shell running
as `rpi-first-boot-wizard`.

**Cause:** a stock desktop image ships with **no user** and autologins into the
throwaway `rpi-first-boot-wizard` account; the wizard creates the real user and
*repoints autologin at it* when it finishes. Pre-creating the user and deleting
the wizard left autologin still pointing at the (now purposeless) wizard account.

**Fix:** in the chroot, purge `piwiz`, then set desktop autologin to the real
user via `SUDO_USER=<user> raspi-config nonint do_boot_behaviour B4` (raspi-config
picks the autologin user from `SUDO_USER`; without it, it targets an empty user —
the exact blank-desktop failure), with a direct `lightdm` autologin edit as a
fallback. Uses robust desktop detection (wayfire/labwc, not just LXDE).

---

### 9. Desktop keyboard still British (console was correct)

**Symptom:** after Issue 6's fix, the *console* was `us` but the *desktop* still
typed British.

**Cause:** the graphical session carries its own keyboard layout, separate from
`/etc/default/keyboard`, and does not inherit it.

**Fix:** seed the desktop layout in all plausible locations — `wayfire.ini`
(`[input] xkb_layout`), `labwc/environment` (`XKB_DEFAULT_LAYOUT`), and an X11
autostart running `setxkbmap` — in the user's home. This required moving the seed
to *after* user creation in the script, since the home directory must exist first
(an ordering bug caught during review).

---

### 10. Recovery hook never ran on the CM5 (the core bug)

**Symptom:** `reset-to-stock` set the flag and rebooted, but the canary file
survived and no recovery messages appeared. The flag file was never cleared.

**Investigation:** the `init-premount/zz-recovery` hook was present in the
initramfs and its source on disk was current, yet a breadcrumb the current hook
writes (`/boot/firmware/.recovery-ran`) never appeared. Comparing the hook source
(had the breadcrumb) against the compiled `initramfs8` (did **not**) showed the
loaded initramfs contained an *old* version of the hook.

**Root cause (two layers):**
- The build regenerated the initramfs for a single kernel only
  (`update-initramfs -c -k "$KVER"`, where `$KVER` was the highest-versioned
  kernel).
- **A BCM2712 board (Pi 5 / CM5) boots `initramfs_2712`, a different file from
  `initramfs8`.** Building one kernel left the CM5's `initramfs_2712` as the
  stale base-image version, so the CM5 loaded an old hook that failed silently.

**Fix:** `update-initramfs -c -k all` (delete existing initrds first to force a
clean rebuild), so every kernel's initramfs — including `initramfs_2712` — is
regenerated with the current hook. Added a build-time guard that fails if either
`initramfs8` or `initramfs_2712` ends up older than the hook source (a stale
initramfs would silently break recovery). This was the bug that made recovery
appear "done but not working," and the guard is what would have caught it on day
one.

---

### 11. fstab PARTUUID mismatch → emergency mode after reset

**Symptom:** after `reset-to-stock`, the Pi dropped to emergency mode ("cannot
access console, root is locked"). Root was fully intact on disk.

**Cause:** a raw-image restore reproduces the fstab from the **build host's** loop
device, whose disk identifier differs from the **flashed eMMC's**. The restored
`/etc/fstab` referenced PARTUUIDs (`36f6e378-...`) that did not exist on the eMMC
(`1d782723-...`). The kernel found root via the correct `root=` on the cmdline and
started systemd, which then failed to mount `/boot/firmware` per the stale fstab.

**Fix:** reference root and boot by **LABEL** (`rootfs`, `bootfs`) in both
`cmdline.txt` and `/etc/fstab`. Labels are identical on every device regardless
of disk identifier, so a restored snapshot's fstab always matches. The initramfs
hook was also updated to resolve the root device by label as a fallback, since
`root=LABEL=...` may not be resolvable via `resolve_device` that early.

---

### 12. Initramfs hook hardening

Prompted by Issues 10 and 11, the `init-premount` hook was made more robust:

- **`wait_for_udev`** before device lookups — early initramfs often has neither
  `/dev` nor blkid's label cache populated, which made label lookups silently
  return nothing.
- **`find_label`** — tries `blkid -L`, then falls back to scanning `blkid`
  output, so a cold cache can't cause a silent miss.
- **Label-based root resolution** fallback (`find_label rootfs`) for the
  `root=LABEL=rootfs` cmdline.
- **Keep the flag on transient failures** (device not found) so recovery retries
  next boot instead of silently giving up; only genuine terminal conditions
  (missing/corrupt snapshot) clear it.
- **Breadcrumb** (`/boot/firmware/.recovery-ran`) written when the hook runs,
  with a `FAIL:` line recording resolved device values. This is the diagnostic
  that pinpointed Issue 10 and remains useful for future debugging.

---

### 13. Flashing dead end — `/dev/sda` was a regular file (operator-level, but instructive)

**Symptom:** `dd` ran at 1–4 GB/s and died with "No space left on device" at
exactly the same byte count every time; `lsblk`/`blockdev`/`f3probe` all reported
`/dev/sda` as "not a block device." The eMMC appeared to be a fake/undersized 8 GB
module despite advertising 64 GB.

**Cause:** an earlier `dd` had been run while the rpiboot mass-storage gadget was
**not yet enumerated**. With no device node present, `dd` *created a regular file*
named `/dev/sda` in RAM-backed devtmpfs. It filled (~8 GB) and threw ENOSPC — at
a deterministic byte count, at impossible speeds — and then shadowed the real
block device on every subsequent attempt.

**Fix / practice:**
- Always `conv=fsync,nocreat` on `dd` — `nocreat` makes it fail rather than
  create a shadow file if the device is absent.
- Wait for real enumeration and confirm `ls -l /dev/sda` shows a leading `b`
  before writing.
- Real eMMC-over-USB writes at ~50–100 MB/s; GB/s means you're writing to a file.

This was not a script bug, but it cost significant time and produced a cascade of
misleading symptoms (phantom small eMMC, "counterfeit flash," partition-outside-
disk errors), so it is documented prominently in the README.

---

## Validation status

The end-to-end recovery round-trip was confirmed on a CM5: a canary file created
in the live system was gone after `reset-to-stock`, the `.recovery-ran`
breadcrumb was written with no `FAIL:` line, and the baked-in user/hostname/
keyboard survived the reset. Locale, keyboard (console and desktop), wizard
suppression, and desktop autologin were all confirmed on the desktop variant.

## Known limitations

- **"Stock" is frozen at build time.** Software installed after flashing is not
  in the snapshot and is lost on reset. Re-baseline by rebuilding from a
  provisioned system (see README).
- **Root is a fixed size.** Auto-resize is disabled (it would grow root over the
  recovery partition), so root is sized at build via `ROOT_GROW_MB`. It does not
  auto-expand to fill a larger eMMC.
- **Recovery restores root only.** The boot partition holds the recovery
  machinery and is deliberately left untouched.
- **All devices flashed from one image share SSH host keys.** Fine for a single
  node; regenerate per-device if flashing several.
