**English** | [中文](README.md)

# Xiaomi 13 (`fuxi`)

[UniXNU](https://unixnu.com/) device repository (format 2) for the Xiaomi 13 (`fuxi`, SM8550 / Snapdragon 8 Gen 2): board DTS, peripherals, component selection, partitions and packaging. The phone runs iOS 27.0.1 (`24A446`, arm64e) of the iPhone 17 (`iPhone18,3` / `V57AP`).

| Related repository | Content |
| --- | --- |
| [Kerfand/UniXNU](https://github.com/Kerfand/UniXNU) | Build tool and shared components; local changes are in [upstream-patches/](upstream-patches/) |
| [Mrioosts/uefi-fuxi](https://github.com/Mrioosts/uefi-fuxi) | UEFI firmware |
| [Kerfand/NativeMetal (branch `fuxi-ios27`)](https://github.com/Kerfand/NativeMetal/tree/fuxi-ios27) | iOS 27 port of the GPU driver |
| [UniXNU-sm8550-common](https://github.com/UniXNU/UniXNU-sm8550-common) | Shared SM8550 support, pinned in [feeds.toml](feeds.toml) |

## Current build · rounds 556–559

Round 556 reached the lock screen on a Xiaomi 13. Round 559 uses the same kernel and GPU bundle with Apple USB enabled. The NativeMetal update tested in rounds 557–558 was reverted. The [NativeMetal patch](upstream-patches/NativeMetal.patch) targets FoXLinne commit `3ecd503b`.

| Area | Changes |
| --- | --- |
| Display and power | Updated display wake and brightness handling, added PSCI idle support and temperature limits for CPU boost, and bounded GPU touch boost. The frame probe counts display latches. A 105 FPS average across UI gestures remains unverified. |
| Wireless | Updated Wi-Fi and Bluetooth coexistence during BLE scans. Discovery counts and pairing still need device testing. |
| Storage and boot | Rebased the DarwinBoot cache maintenance patch and retained runtime root partition selection with a [ShengUfs patch](patches/components/ShengUfs-fuxi-root.patch). |

For serial diagnostics, keep `qcom-usb-debug=1` in [board.toml](board.toml). For Apple USB, replace that argument with `usb=1` and rebuild the payload and boot image. Apple USB disables serial screenshots, touch commands and remote reboot.

| Component | Revision | Component | Revision |
| --- | --- | --- | --- |
| ArmCpu | `1e2da726` | Ath12kWifi | `b5c542ab` |
| QcaBluetooth | `f61266ce` | XnuPrelink | `6f4a567b` |
| DarwinBoot | `f4fda813` | RamBlock | `847e7207` |
| ShengUfs | `31f953f4` | ShengHidInput | `d2830921` |
| UniXNU-sm8550-common | `507be685` | GopFramebuffer | `46de7847` |

## Status

| Feature | State | Notes |
| --- | --- | --- |
| Touch | ✅ | Tap, drag, multi-touch |
| Buttons | ✅ | Power, volume up, volume down |
| Sound | ✅ | Playback and volume |
| Storage | ✅ | User data survives a restart and 128G |
| Battery | ✅ | Level and charging state |
| Charging | ✅ | Fast charging: PD/PPS/MiPPS |
| Brightness | ✅ | Brightness control works. |
| Haptics | ✅ | Vibration feels like the stock Xiaomi firmware. |
| Bluetooth | ✅ | Scanning works; paired with Xiaomi earbuds and plays music normally. |
| Microphone | ✅ | Voice Memos records audio. |
| Flashlight | ✅ | Works; turns on normally from the Lock Screen. |
| Sensors | ✅ | Auto-rotation, compass, and auto-brightness work. |
| Hardware video decoding | ✅ | Hardware-accelerated video playback works. |
| Apple ID, App Store and APNs | ✅ | Apple ID sign-in, App Store downloads, app unpacking and push notifications work. |
| Wi-Fi | ✅ | Normal internet usage, connected to 5G Wi-Fi: 972.80 Mbps download, 60.25 Mbps upload. |
| USB | ✅ | Serial mode supports logging, rebooting, screenshots and simulated touch input. Apple USB mode connects to 3uTools. |
| GPU | ✅ | Supports frequency scaling up to the maximum GPU clock and display refresh rates up to 120 Hz. |
| Weather app | ⚠️ | Can freeze or crash since switching to NativeMetal. |
| Camera | ⚠️ | All four cameras have saved HEIC photos on the device. See [camera status](#camera-status). |
| Baseband / SIM | ❌ | Experimental modem support has been removed from this branch. See [yigezhong011-ops/ios-fuxi](https://github.com/yigezhong011-ops/ios-fuxi) for details. |
| GPS | ❌ |  |

✅ works · ⚠️ works in part · ❌ does not work

Other known issues: no randomized Wi-Fi MAC, so Settings shows a privacy warning; the Files app crashes.

### Camera status

On a Xiaomi 13 running iOS 27.0.1, the rear ultrawide (0.5×), main, telephoto and front cameras each saved HEIC photos. The ultrawide produced the most natural-looking images. Orientation and color still vary by camera, and autofocus is unfinished.

In one 1080p recording test, the camera delivered about 7.7 fps. Neither 1080p nor 4K has been verified at 30 or 60 fps.

The [camera HAL](camera/FuxiIspCapture.m) and [sensor driver](package/FuxiCamSensorProbe.cpp) are available as source. To build the HAL separately, run the following from the device repository with the iPhoneOS SDK installed. This command does not install the HAL on the phone.

```sh
python3 scripts/build-camera-hal.py ../out/fuxi-camera ios27
```

## Build

A full build needs **macOS + Xcode**. General guides: [requirements](https://unixnu.com/guide/requirements), [building and booting](https://unixnu.com/building).

> These commands come from the build this port uses every day; the patch script of step 2 and the check of step 3 were run on their own. **The whole sequence has not been run end to end on a clean Mac yet**; please open an issue if a step fails.

### 1. Tools and inputs

```bash
brew install python@3.12 git cmake ninja unifdef llvm lld mtools dtc openssl@3 meson bison blacktop/tap/ipsw
brew install --cask android-platform-tools
brew install rustup && rustup toolchain install 1.98.0 --profile minimal --component rust-src
```

You also need the following (none of it is in this repository; do not commit it):

| Input | Source |
| --- | --- |
| `iPhone18,3_27.0.1_24A446_Restore.ipsw` | Apple restore image; point `UNIXNU_IPSW` at the local file |
| `a740_zap.mbn` | The TrustZone-signed GPU ZAP of the Xiaomi 13 stock firmware, given by `FUXI_A740_ZAP_MBN`; the build checks SHA-256 `4d6dc27c…` |
| Platform seed | Any hexadecimal number of your own, given by `UNIXNU_UNIQUE_CHIP_ID`; keep it the same from then on |

```bash
export UNIXNU_IPSW=~/Downloads/iPhone18,3_27.0.1_24A446_Restore.ipsw
export FUXI_A740_ZAP_MBN=~/firmware/a740_zap.mbn
export UNIXNU_UNIQUE_CHIP_ID=12345678
export OS=ios-27.0.1-24A446-v57ap
export CMAKE_POLICY_VERSION_MINIMUM=3.5
```

### 2. Get the sources and apply the patches

```bash
mkdir -p ~/unixnu && cd ~/unixnu
git clone https://github.com/Kerfand/UniXNU.git
git clone https://github.com/Kerfand/UniXNU-fuxi.git
git clone --recurse-submodules https://github.com/Mrioosts/uefi-fuxi.git
UniXNU-fuxi/scripts/apply-upstream-patches.sh
ln -sfn ../../../UniXNU-fuxi/os-profiles/$OS UniXNU/profiles/os/$OS
```

The script pins DarwinBoot and RamBlock directly. Other patched components use the revision in each patch header. Build NativeMetal separately using the [driver instructions](scripts/nativemetal/).

### 3. Select the configuration and check it

```bash
cd ~/unixnu/UniXNU
./unixnu defconfig fuxi_defconfig -D ../UniXNU-fuxi
./unixnu fetch -D ../UniXNU-fuxi
../UniXNU-fuxi/scripts/package.sh --os $OS --check --no-deps
```

### 4. Trust cache, Data seed and system image

```bash
cd ~/unixnu/UniXNU-fuxi && mkdir -p ../work
static=$(python3 ../UniXNU/unixnu ipsw fetch --os $OS -D . StaticTrustCache | tail -n 1)
systemos=$(python3 ../UniXNU/unixnu ipsw fetch --os $OS -D . "Cryptex1,SystemTrustCache" | tail -n 1)
python3 ../UniXNU/scripts/bundle-ipsw-trust.py ../work/apple-trust.bundle "$static" "$systemos"

# The 119 GiB Data seed; a new seed has a new volume UUID, which goes into the defconfig
python3 scripts/prepare-fuxi-data-seed.py --os $OS --gib 119 --reuse --skip-setup \
  --output ../work/fuxi-data.dbr --update-defconfig configs/fuxi_defconfig

# The system image (about 16 GB) and its hash tables
python3 scripts/prepare-fuxi-root-policies.py --os $OS --build-tables --keep-dmg
R=../UniXNU/out/fuxi/$OS/fuxi/fuxi-root
python3 ../UniXNU/unixnu build userdata -D . --os $OS \
  --object OS.vroot=$R/OS.vroot --object SystemOS.vroot=$R/SystemOS.vroot
```

### 5. Build the GPU and user-space add-on, then the boot image

```bash
python3 scripts/build-fuxi-gpu-addon.py --unixnu ../UniXNU --apple-trust ../work/apple-trust.bundle \
  --output-addon ../work/gpuaddon.bin --output-trust ../work/owner-trust.bundle --target ios27 --wifi

scripts/package.sh --os $OS --uefi ../uefi-fuxi --edk2 ../uefi-fuxi/Mu_Basecore \
  --owner-trust-cache ../work/owner-trust.bundle --gpu-addon ../work/gpuaddon.bin \
  --data-ramdisk ../work/fuxi-data.dbr
```

The output is in `UniXNU/out/fuxi/$OS/fuxi/`:

- `userdata/userdata-root.img`: the system image, used for the first installation only
- `boot/boot.img`: the boot image, used for every start

This is the base image with the `metal2vulkan` GPU driver, which needs `gpu-nm=0` in `kernel_args` of `board.toml`. The NativeMetal driver (the current default), the sensor service and the Apple ID parts are added separately: [scripts/nativemetal/](scripts/nativemetal/), [scripts/pack-sensord.sh](scripts/pack-sensord.sh), [HANDOFF-fuxi-ios27.md](HANDOFF-fuxi-ios27.md) sections 5 and 6 (Chinese).

### When only the kernel changed

```bash
cd ~/unixnu/UniXNU && python3 unixnu build kernel -D ../UniXNU-fuxi --os $OS -j 8     # about 10-15 minutes
O=out/fuxi/$OS/fuxi; cp $O/kernel/kernel.macho $O/payload/stage/EFI/UniXNU/Payloads/
python3 ../UniXNU-fuxi/scripts/repack-bootimg-v4-payload.py --boot OLD_WORKING_BOOT.img \
  --stage $O/payload/stage --output new-boot.img
```

## Boot

### First installation

> ⚠️ **The current configuration keeps the iOS system and its data in the Android `userdata` partition. The first installation erases all Android data on the phone: back it up first.**
> To keep Android, first create a separate `unixnu` partition with the experimental [dual-system partition guide](https://unixnu.com/porting/dual-system-partition), write the image there and add the boot argument `vermeer-root-partition=unixnu`.

1. Unlock the bootloader (this erases the data as well).
2. Power off, hold **volume down + power** to enter fastboot, connect the phone and check that it is listed:
   ```bash
   fastboot devices
   ```
3. Write the system image. This is the only step that flashes anything, and it is done once:
   ```bash
   fastboot flash userdata ~/unixnu/UniXNU/out/fuxi/$OS/fuxi/userdata/userdata-root.img
   fastboot reboot bootloader
   ```
4. Start the phone as described below.

### Every start

```bash
fastboot boot ~/unixnu/UniXNU/out/fuxi/$OS/fuxi/boot/boot.img
```

On Windows: `fastboot.exe boot "C:\path\boot.img"`.

- The image is only loaded into memory. **Do not `fastboot flash boot`**; a restart returns to the stock boot image or to fastboot.
- The boot menu starts iOS after 3 seconds. With the UEFI that has the key driver, **volume** moves and **power** selects.
- **Install and boot** in the menu erases the iOS user data and starts over; do not pick it for a normal start.
- If the kernel hangs, the watchdog returns the phone to fastboot after about 20 seconds; run the command again.

### Logs and control

```bash
cd ~/unixnu/UniXNU-fuxi/scripts
python3 fuxi-serial.py ~/fuxi.log &                             # append the USB serial log to a file
python3 fuxi-ctl.py --log ~/fuxi.log status                     # status
python3 fuxi-ctl.py --log ~/fuxi.log shot --out screen.png      # screenshot
python3 fuxi-ctl.py --log ~/fuxi.log reboot-fastboot            # back to fastboot
```

## Documentation

- [porting.toml](porting.toml): porting record, one area per hardware block
- [HANDOFF-fuxi-ios27.md](HANDOFF-fuxi-ios27.md): implementation details, packaging, debugging (Chinese)
- [AGENTS.md](AGENTS.md): read before working on the port
- UniXNU guides: [device repository](https://unixnu.com/porting/device-repository) · [porting steps](https://unixnu.com/porting/steps) · [boot image](https://unixnu.com/guide/boot) · [repository rules](https://unixnu.com/contributing/repository)

Commit subjects use the prefixes `feat(<area>)`, `fix(<area>)`, `docs`, `build(<area>)` and `chore`. Do not commit images, firmware, Apple binaries, certificates or a phone's calibration files.
