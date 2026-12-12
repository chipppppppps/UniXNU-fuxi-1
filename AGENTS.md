# Device agent guide

This repository owns the board DTS, peripheral wiring, component selections,
firmware inputs, partition layout, and packaging.

## Read first

Read this README and the following UniXNU documentation before changing the port:

| Task | Required reading |
| --- | --- |
| Every port | [Porting](https://unixnu.com/porting/), [device repository](https://unixnu.com/porting/device-repository), [component catalog](https://unixnu.com/reference/components), UniXNU `components.toml` |
| Hardware | [Device tree](https://unixnu.com/porting/device-tree), [matching](https://unixnu.com/drivers/device-tree-matching), selected SoC README, AGENTS, soc.toml and DTSI |
| Component | Its site page, README, catalog build command, dependencies and source |
| Kernel | [Source and patches](https://unixnu.com/xnu/source-and-patches), [patch reference](https://unixnu.com/xnu/patch-reference), selected OS profile |
| Images | [Prelink](https://unixnu.com/concepts/prelink), [payload](https://unixnu.com/concepts/payload), [UEFI](https://unixnu.com/porting/uefi-firmware) |
| Verification | [Building](https://unixnu.com/building), [bring-up](https://unixnu.com/porting/bring-up) |
| Migration | [Migration](https://unixnu.com/porting/migration) |

## Work

Search the catalog and inspect existing component interfaces before adding code.
Match hardware scope, OS ABI, and board dependencies. Shared SoC resources and
operations belong in the selected SoC repository. Reusable drivers and libraries
belong in their component repositories. Use canonical component IDs and preserve
runtime identifiers recorded in the catalog.

Replace every `REQUIRED_` value, set the board name and firmware paths, and select
the complete dependency set. Verify memory ranges, CPU affinities, interrupts,
firmware hashes, and partition geometry from board evidence. Set `example = false`
after completing the inputs. Pin the SoC commit and inspect resolved profiles.

Build with the packaging script from the device repository; every value it needs
comes from board.toml ([package], [os_overrides], the sections the steps read):

```sh
scripts/package.sh --check --os <profile>              # deps, preflight, patches; stops before building
scripts/package.sh --os <profile> --uefi ../uefi-example
```

The platform seed (`UNIXNU_UNIQUE_CHIP_ID`) and the firmware checkout are not in
any repository. `.github/workflows/package.yml` runs the same script on a macOS
runner: run it in a fork, set the seed as the fork's secret, download the images,
then delete the run.

For a Mu-Silicium initrd payload, include `UniXNURamDiskDxe`, DiskIoDxe and
FAT support in the firmware DSC and FDF. Follow
[required firmware integration](https://unixnu.com/porting/uefi-firmware#required-integration)
before building the firmware and boot image.

Record commands, revisions, output paths, results, and unresolved inputs.
Report hardware boot, storage, display, input, and GPU results separately.
Finish both new ports and migrations with the same
[repository checklist](https://unixnu.com/porting/device-repository#completion).
Follow [publication](https://unixnu.com/porting/device-repository#publish), add
the `unixnu` GitHub topic, and update the device revision in UniXNU's
`devices.toml`. Keep this README concise.

## Porting record

Read the device's `porting.toml` and the
[record guide](https://unixnu.com/porting/records) before implementation.
For storage, also read the [UFS guide](https://unixnu.com/porting/ufs).
Update each affected area's findings or evidence with its code change.
The documentation site renders this same record. Follow its schema and
completion levels for both maintainer and agent work.

## Local builds and boot diagnosis

Copy `unixnu.example.toml` to `unixnu.local.toml` in the main checkout and fill
in device inputs using the [configuration reference](https://unixnu.com/reference/configuration#local-build-inputs).
Read [boot arguments](https://unixnu.com/xnu/boot-arguments#apply-arguments)
before changing the command line. Rebuild the payload and boot image after
argument changes. Use the [green-bar diagnosis](https://unixnu.com/guide/debugging#green-bar)
for stalls at loader handoff. Record the last confirmed stage and relevant logs.

## Hardware adaptation

Follow [Port a device](https://unixnu.com/porting/) in order. Read the
[driver adaptation checklist](https://unixnu.com/porting/drivers) before selecting
components. Follow each subsystem guide for board inputs, implementation paths,
archive integration and expected results. Include board-package services such as
brightness, buttons, Wi-Fi, DSP, battery and CPU frequency in the porting record.

## Packaging & CI pitfalls (fuxi)

Always run `python3 scripts/pre-push-check.py` after committing and before pushing. Keep these CI-verified constraints in mind:

1. **Coupled `bsd/kern/kern_exec.c` XNU patches**: `zzyb-native-cryptex-os-view` → `fuxi-staged-apps-union` → `fuxi-wifi-launchd-cache` → `fuxi-audio-hal-mount` → `fuxi-bluetooth-runtime` → `fuxi-appsync-runtime` patch adjacent context around `native_ls_store_drop()` / `native_gpu_addon_prepare()`. Whenever any patch in this chain changes, verify sequential `git apply` across the entire chain (now enforced automatically by `pre-push-check.py`).
2. **Audio HAL iOS SDK headers (`hal/ShengAudioPlugIn.c`)**: `scripts/build-audio-hal.py` compiles for `arm64e-apple-ios27.0` with `-Wall -Wextra -Werror` using macOS SDK `<CoreAudio/AudioServerPlugIn.h>` / `AudioHardwareBase.h`. Selectors not declared in `AudioHardwareBase.h` (such as `kAudioDevicePropertyDataSource*`, `'cfsz'`, `'fsz#'`) must use local `kSheng*` FourCC enums instead of macOS-only macros.
3. **Prelink `__DATA` segment budget (`Native __DATA overlaps a retained segment`)**: Avoid large static global arrays or buffers in `package/` and XNU patches; allocate dynamically (`IOMalloc` / `kalloc_data`) or keep static state compact.
4. **Boot image & boot-args limits**: Xiaomi 13 `boot_a`/`boot_b` is 192 MiB, so keep `[payload].size_mib <= 185` (~188 MiB `boot.img`) and `kernel_args < 1000` bytes (with `vermeer-root-partition=unixnu` and `[userdata].first_lba >= 87630592`).
5. **Porting record area coverage**: `porting-record.py check` requires updating `findings` in every area whose `paths` match touched files (note `package/GpuPowerProbe.cpp` matches `gpu`, `power`, and `diagnostics`; `package/AudioProbe.cpp` matches `audio` and `diagnostics`; `patches/**` matches `packaging`).
6. **GitHub Actions workflow caching**: Never use `hashFiles()` on directories containing Cargo target trees (hits the 120 s Actions timeout); use explicit shell existence checks or narrow source paths in cache keys. Use `usb_debug = true` in `package.yml` when COM3 serial logging is needed; default builds use native USB (`usb=1`).
7. **Do not disable `native_ls_store_drop()` while `/System/Library/CoreServices` uses `bindfs`**: All `bindfs` mounts currently share the `/private/var` APFS Data `ATTR_VOL_UUID` and get dynamic `vfs_getnewfsid(mp)` across reboots. Reusing an old `com.apple.LaunchServices-*.csstore` causes `lsd` to fail resolving `com.apple.springboard` (`_systemAppInfo == nil`), crashing `SpringBoard` at `SBApplicationController.m:233` (`Got nil for _systemAppInfo.`) in a loop until `launchd` tears down userspace (`procs=2`).
8. **XnuPrelink `RELEASE` LTO reference leaf-function tolerance**: `build-fileset-release-reference.py --lto` compiles a `KERNEL_CONFIGS=RELEASE` comparison kernel to match Apple's RELEASE kernelcache by instruction count (`abs(orig - ref) <= 2` for leaf functions via `reference-order` in `fileset_match.py`). Modifying inlined hot-path XNU helpers (such as `speculative_timebase` / `nonspeculative_timebase`) unconditionally inflates leaf callers like `_clock_interval_to_deadline` (`0xfffffe000ab843a4`) past the 2-instruction tolerance and causes `prelink regression: stubbed com.apple.driver.AppleARMPlatform`. Guard hot-path board XNU patches with `#if DEVELOPMENT || DEBUG` so the `RELEASE` reference kernel stays bit-identical to upstream while the booted `DEVELOPMENT_ARM64_BCM2837` kernel compiles the full runtime patch.
