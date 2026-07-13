# Flashing the recovery image onto a CM5 eMMC from Arch Linux

The CM5 has no card slot for its onboard eMMC, so you expose the eMMC to the
host as a USB mass-storage device using Raspberry Pi's `usbboot`/`rpiboot`
tool, then flash it like any block device.

## 1. Build the image

```bash
# on your Arch box, as root
sudo ROOT_GROW_MB=4096 RECOVERY_SIZE_MB=2048 \
     USERNAME=weilii PASSWORD='changeme' \
     ./build-recovery-image.sh
# -> ./rpi-recovery-build/rpios-recovery.img
```

Host packages you'll need:

```bash
sudo pacman -S --needed parted e2fsprogs dosfstools zerofree \
                        util-linux curl xz zstd openssl
sudo pacman -S --needed qemu-user-static qemu-user-static-binfmt
```

`qemu-user-static-binfmt` is what lets the build chroot into the arm64 rootfs
to generate the initramfs. After installing it once:

```bash
sudo systemctl restart systemd-binfmt   # register the arm64 handler
```

## 2. Install rpiboot (usbboot)

From the AUR:

```bash
paru -S rpiboot        # or: yay -S usbboot-git
```

Or build the latest from source (recommended — CM5/BCM2712 support needs a
recent version):

```bash
sudo pacman -S --needed git make gcc pkgconf libusb
git clone --depth 1 https://github.com/raspberrypi/usbboot
cd usbboot
make
# run in place, or `sudo make install`
```

## 3. Put the CM5 into rpiboot mode

On the **CM5 IO Board**:

1. Power off. Fit the **`nRPIBOOT` jumper** (labelled *"disable eMMC boot"*,
   header `J2`). This forces the module to wait for USB boot instead of
   booting its eMMC.
2. Connect a USB-C cable from the board's **USB slave** port to your Arch host.
3. Apply power to the board.

(On a bare Compute Module IO Board the equivalent is the `nRPIBOOT`/`EN` jumper
plus the micro-USB `USB SLAVE` port.)

## 4. Enumerate the eMMC

```bash
sudo rpiboot            # if built in place: sudo ./rpiboot
```

`rpiboot` uploads the bootloader and waits; within a few seconds the eMMC
appears as a new disk. Confirm it:

```bash
lsblk -dno NAME,SIZE,MODEL
# e.g. a new /dev/sdX sized like the module's eMMC (16/32/64 GB)
```

> ⚠️ **Identify the device carefully.** Flashing the wrong disk destroys it.
> Compare `lsblk` before and after running `rpiboot`; the new entry is the eMMC.
> In the commands below replace `/dev/sdX` with that device (the whole disk,
> not a partition like `/dev/sdX1`).

## 5. Flash

```bash
sudo dd if=rpi-recovery-build/rpios-recovery.img of=/dev/sdX \
        bs=4M conv=fsync oflag=direct status=progress
sync
```

If you compressed the image with `xz`, stream it instead:

```bash
xz -dc rpios-recovery.img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

`bmaptool` is faster if you generated a `.bmap`, but plain `dd` is fine.

## 6. Boot the module

1. Power off the CM5.
2. **Remove the `nRPIBOOT` jumper** so it boots from eMMC again.
3. Disconnect the USB-C cable, apply power.

It boots straight into the (fixed-size) Raspberry Pi OS install. If you set
`USERNAME`/`PASSWORD`, SSH is enabled and you can log in over the network.

## 7. Using recovery

From the running CM5:

```bash
sudo reset-to-stock
```

It prompts for confirmation (`STOCK`), drops a flag on the boot partition, and
reboots. The initramfs restores the pristine root snapshot, expands the
filesystem, clears the flag, and boots into a factory-fresh system. Takes on
the order of a minute or two depending on eMMC speed.

Quick smoke test after first boot:

```bash
sudo touch /etc/i-was-here && ls -l /etc/i-was-here
sudo reset-to-stock
# ...after it comes back...
ls -l /etc/i-was-here   # -> No such file: the reset worked
```

## Notes, limits, and knobs

- **Recovery restores the root partition only.** The recovery machinery (the
  initramfs) lives on the boot partition, so it is deliberately left untouched.
  If you want a boot-partition reset too, snapshot it alongside root and extend
  the `init-premount` script — happy to add that.
- **Auto-resize is disabled** on purpose: the stock first-boot resize grows
  root to fill the disk, which would eat the recovery partition. Instead root is
  grown to a fixed size at build time via `ROOT_GROW_MB`. Size it for the eMMC
  you're targeting (e.g. `ROOT_GROW_MB=24576` for a comfortable root on a 32 GB
  module).
- **Recovery is armed at build time** (initramfs is generated in the chroot),
  so it works from the very first boot — no online setup step.
- The recovery snapshot is the state *before* first boot, so it includes the
  `reset-to-stock` tool and initramfs hooks but none of your later changes:
  that's what makes it "stock".
- To slim the image for archival: `xz -T0 -9 rpios-recovery.img`.
