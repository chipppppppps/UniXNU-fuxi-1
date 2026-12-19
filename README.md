**中文** | [English](README_EN.md)

# 小米 13（`fuxi`）

小米 13（`fuxi`，SM8550 / 骁龙 8 Gen 2）的 [UniXNU](https://unixnu.com/zh/) 设备仓库（格式 2）：板级 DTS、外设、组件选择、分区和打包。在手机上运行 iPhone 17（`iPhone18,3` / `V57AP`）的 iOS 27.0.1（`24A446`，arm64e）。

| 相关仓库 | 内容 |
| --- | --- |
| [Kerfand/UniXNU](https://github.com/Kerfand/UniXNU) | 构建工具和共享组件，本地改动见 [upstream-patches/](upstream-patches/) |
| [Mrioosts/uefi-fuxi](https://github.com/Mrioosts/uefi-fuxi) | UEFI 固件 |
| [Kerfand/NativeMetal（`fuxi-ios27` 分支）](https://github.com/Kerfand/NativeMetal/tree/fuxi-ios27) | GPU 驱动的 iOS 27 移植 |
| [UniXNU-sm8550-common](https://github.com/UniXNU/UniXNU-sm8550-common) | SM8550 共享支持，版本固定在 [feeds.toml](feeds.toml) |

## 近期更新 · 第 556–559 轮

第 556 轮已在小米 13 上进入锁屏。第 559 轮沿用同一份内核和 GPU 驱动，切换为 Apple USB。第 557–558 轮试用的新版 NativeMetal 已撤回，当前 [NativeMetal 补丁](upstream-patches/NativeMetal.patch) 基于 FoXLinne 的 `3ecd503b`。

| 模块 | 变化 |
| --- | --- |
| 显示与功耗 | 调整亮屏时的亮度恢复逻辑，加入 PSCI 空闲支持、CPU 高温限频和 GPU 触摸升频时长限制。帧率探针统计屏幕实际提交显示的帧数，尚未验证各项桌面操作平均达到 105 FPS。 |
| 无线 | 更新 Wi-Fi 与蓝牙共存策略，调整 2.4 GHz 网络下的低功耗蓝牙扫描节奏。发现设备数量和配对仍需实测。 |
| 启动与存储 | 适配 DarwinBoot 缓存清理逻辑，通过 [ShengUfs 补丁](patches/components/ShengUfs-fuxi-root.patch) 保留启动时选择根分区的能力。 |

串口调试默认使用 [board.toml](board.toml) 中的 `qcom-usb-debug=1`。要使用 Apple USB，请将该参数替换为 `usb=1`，再重新打包载荷和启动镜像。Apple USB 模式下无法通过串口截图、模拟触摸或远程重启。

| 组件 | 提交 | 组件 | 提交 |
| --- | --- | --- | --- |
| ArmCpu | `1e2da726` | Ath12kWifi | `b5c542ab` |
| QcaBluetooth | `f61266ce` | XnuPrelink | `6f4a567b` |
| DarwinBoot | `f4fda813` | RamBlock | `847e7207` |
| ShengUfs | `31f953f4` | ShengHidInput | `d2830921` |
| UniXNU-sm8550-common | `507be685` | GopFramebuffer | `46de7847` |

## 状态

| 功能 | 状态 | 说明 |
| --- | --- | --- |
| 触摸 | ✅ | 工作正常、点击、拖动、多指触摸 |
| 按键 | ✅ | 工作正常、电源按键、音量上按键、音量下按键 |
| 声音 | ✅ | 工作正常、播放声音、调节音量 |
| 存储 | ✅ | 工作正常、重启保留用户数据、128G |
| 电池 | ✅ | 工作正常、电量显示、充电状态 |
| 充电 | ✅ | 工作正常、快充:PD/PPS/MiPPS |
| 亮度 | ✅ | 工作正常、亮度控制 |
| 震动 | ✅ | 工作正常、官方手感 |
| 蓝牙 | ✅ | 工作正常、扫描、配对小米耳机并正常播放音乐 |
| 麦克风 | ✅ | 工作正常、备忘录录音 |
| 手电筒 | ✅ | 工作正常、锁屏界面正常电亮 |
| 传感器 | ✅ | 工作正常、自动旋转、指南针可用、自动亮度 |
| 视频硬解 | ✅ | 工作正常、播放视频 |
| Apple id和App store及APNs消息推送 | ✅ | 工作正常、Apple id登录、App store安装应用、应用脱壳、消息推送 |
| Wi-Fi | ✅ | 正常上网、连接5G Wifi、下载972.80Mbps、上传60.25Mbps |
| USB | ✅ | 工作正常、串口:日志、重启、截图、触摸 AppleUSB:连接爱思助手 |
| GPU | ✅ | 工作正常、最高频率、支持调频、最高120hz |
| 天气 App | ⚠️ | 换用 NativeMetal 后会卡死或闪退 |
| 相机 | ⚠️ | 四颗摄像头均已在真机上保存 HEIC 照片，详见[相机进展](#相机进展) |
| 基带 / SIM | ❌ | 当前分支已移除实验性基带支持，具体见 https://github.com/yigezhong011-ops/ios-fuxi  |
| GPS | ❌ |  |

✅ 可工作 · ⚠️ 不完全工作 · ❌ 不工作

其他已知问题：未实现 Wi-Fi 随机 MAC，设置里会显示“隐私警告”；文件 App 会闪退。

### 相机进展

在运行 iOS 27.0.1 的小米 13 上，后置超广角（0.5×）、主摄、长焦和前摄均已实测保存 HEIC 照片。超广角画面相对自然，其他镜头仍有方向或偏色问题，自动对焦尚未完成。

一次 1080p 录像测试的实测帧率约为 7.7 fps。1080p 和 4K 均未通过 30 或 60 fps 验证。

仓库包含[相机 HAL](camera/FuxiIspCapture.m) 和[传感器驱动](package/FuxiCamSensorProbe.cpp)源码。安装 iPhoneOS SDK 后，可在本设备仓库根目录运行以下命令单独编译 HAL。该命令不会将 HAL 安装到手机上。

```sh
python3 scripts/build-camera-hal.py ../out/fuxi-camera ios27
```

## 构建

完整构建需要 **macOS + Xcode**。通用说明见 [构建环境](https://unixnu.com/zh/guide/requirements)、[构建与启动](https://unixnu.com/zh/building)。

> 下面的命令来自本机日常使用的构建流程；第 2 步的补丁脚本和第 3 步的检查单独跑通过。**还没有在一台全新的 Mac 上从头到尾完整走过一遍**，遇到问题请提 issue。

### 1. 准备工具和输入

```bash
brew install python@3.12 git cmake ninja unifdef llvm lld mtools dtc openssl@3 meson bison blacktop/tap/ipsw
brew install --cask android-platform-tools
brew install rustup && rustup toolchain install 1.98.0 --profile minimal --component rust-src
```

还要准备（都不在本仓库里，也不要提交）：

| 输入 | 来源 |
| --- | --- |
| `iPhone18,3_27.0.1_24A446_Restore.ipsw` | 苹果官方固件，用 `UNIXNU_IPSW` 指定本地文件 |
| `a740_zap.mbn` | 小米 13 官方固件里由 TrustZone 签名的 GPU ZAP，用 `FUXI_A740_ZAP_MBN` 指定；构建时核对 SHA-256 `4d6dc27c…` |
| 平台种子 | 自己选一个固定的十六进制数，用 `UNIXNU_UNIQUE_CHIP_ID` 指定，以后保持不变 |

```bash
export UNIXNU_IPSW=~/Downloads/iPhone18,3_27.0.1_24A446_Restore.ipsw
export FUXI_A740_ZAP_MBN=~/firmware/a740_zap.mbn
export UNIXNU_UNIQUE_CHIP_ID=12345678
export OS=ios-27.0.1-24A446-v57ap
export CMAKE_POLICY_VERSION_MINIMUM=3.5
```

### 2. 下载源码并打补丁

```bash
mkdir -p ~/unixnu && cd ~/unixnu
git clone https://github.com/Kerfand/UniXNU.git
git clone https://github.com/Kerfand/UniXNU-fuxi.git
git clone --recurse-submodules https://github.com/Mrioosts/uefi-fuxi.git
UniXNU-fuxi/scripts/apply-upstream-patches.sh
ln -sfn ../../../UniXNU-fuxi/os-profiles/$OS UniXNU/profiles/os/$OS
```

脚本直接固定 DarwinBoot 和 RamBlock 版本，其余补丁按文件头标注的提交应用。NativeMetal 需按[驱动说明](scripts/nativemetal/)单独构建。

### 3. 选择配置并检查

```bash
cd ~/unixnu/UniXNU
./unixnu defconfig fuxi_defconfig -D ../UniXNU-fuxi
./unixnu fetch -D ../UniXNU-fuxi
../UniXNU-fuxi/scripts/package.sh --os $OS --check --no-deps
```

### 4. 准备信任缓存、Data 种子和系统镜像

```bash
cd ~/unixnu/UniXNU-fuxi && mkdir -p ../work
static=$(python3 ../UniXNU/unixnu ipsw fetch --os $OS -D . StaticTrustCache | tail -n 1)
systemos=$(python3 ../UniXNU/unixnu ipsw fetch --os $OS -D . "Cryptex1,SystemTrustCache" | tail -n 1)
python3 ../UniXNU/scripts/bundle-ipsw-trust.py ../work/apple-trust.bundle "$static" "$systemos"

# 119 GiB 的 Data 种子；新种子有新的卷 UUID，会写进 defconfig
python3 scripts/prepare-fuxi-data-seed.py --os $OS --gib 119 --reuse --skip-setup \
  --output ../work/fuxi-data.dbr --update-defconfig configs/fuxi_defconfig

# 系统镜像（约 16 GB）和它的校验表
python3 scripts/prepare-fuxi-root-policies.py --os $OS --build-tables --keep-dmg
R=../UniXNU/out/fuxi/$OS/fuxi/fuxi-root
python3 ../UniXNU/unixnu build userdata -D . --os $OS \
  --object OS.vroot=$R/OS.vroot --object SystemOS.vroot=$R/SystemOS.vroot
```

### 5. 构建 GPU 与用户态组件包，再生成启动镜像

```bash
python3 scripts/build-fuxi-gpu-addon.py --unixnu ../UniXNU --apple-trust ../work/apple-trust.bundle \
  --output-addon ../work/gpuaddon.bin --output-trust ../work/owner-trust.bundle --target ios27 --wifi

scripts/package.sh --os $OS --uefi ../uefi-fuxi --edk2 ../uefi-fuxi/Mu_Basecore \
  --owner-trust-cache ../work/owner-trust.bundle --gpu-addon ../work/gpuaddon.bin \
  --data-ramdisk ../work/fuxi-data.dbr
```

产物在 `UniXNU/out/fuxi/$OS/fuxi/`：

- `userdata/userdata-root.img`：系统镜像，只在首次安装时用
- `boot/boot.img`：启动镜像，每次启动都用

这样得到的是基础镜像，GPU 用 `metal2vulkan` 驱动，需要在 `board.toml` 的 `kernel_args` 里加 `gpu-nm=0`。现在默认的 NativeMetal 驱动、传感器服务和 Apple ID 组件要再单独加进去： [scripts/nativemetal/](scripts/nativemetal/)、[scripts/pack-sensord.sh](scripts/pack-sensord.sh)、[HANDOFF-fuxi-ios27.md](HANDOFF-fuxi-ios27.md) 第 5、6 节。

### 只改了内核时

```bash
cd ~/unixnu/UniXNU && python3 unixnu build kernel -D ../UniXNU-fuxi --os $OS -j 8     # 约 10～15 分钟
O=out/fuxi/$OS/fuxi; cp $O/kernel/kernel.macho $O/payload/stage/EFI/UniXNU/Payloads/
python3 ../UniXNU-fuxi/scripts/repack-bootimg-v4-payload.py --boot 能正常启动的旧镜像.img \
  --stage $O/payload/stage --output new-boot.img
```

## 启动

### 首次安装

> ⚠️ **当前配置把 iOS 系统和数据都放在安卓的 `userdata` 分区，首次安装会清空手机里的全部安卓数据，请先备份。**
> 想保留安卓，要先按 [双系统分区指南](https://unixnu.com/zh/porting/dual-system-partition)（实验性）建独立的 `unixnu` 分区，把镜像写到那个分区，并加启动参数 `vermeer-root-partition=unixnu`。

1. 解锁 bootloader（解锁本身也会清空数据）。
2. 关机后按住 **音量下 + 电源** 进入 fastboot，连接电脑，确认能看到设备：
   ```bash
   fastboot devices
   ```
3. 写入系统镜像。这是唯一需要刷写的一步，只做一次：
   ```bash
   fastboot flash userdata ~/unixnu/UniXNU/out/fuxi/$OS/fuxi/userdata/userdata-root.img
   fastboot reboot bootloader
   ```
4. 按下面的方法启动。

### 每次启动

```bash
fastboot boot ~/unixnu/UniXNU/out/fuxi/$OS/fuxi/boot/boot.img
```

Windows 用 `fastboot.exe boot "C:\路径\boot.img"`。

- 镜像只加载到内存，**不要 `fastboot flash boot`**；重启手机就回到原来的系统或 fastboot。
- 启动菜单 3 秒后自动进入 iOS。带按键驱动的 UEFI 可以用 **音量键** 选择、**电源键** 确认。
- 菜单里的 **Install and boot** 会清空 iOS 的用户数据并重新初始化，平时不要选。
- 内核卡死时，看门狗约 20 秒后会让手机自动回到 fastboot，再执行一次上面的命令即可。

### 看日志和控制手机

```bash
cd ~/unixnu/UniXNU-fuxi/scripts
python3 fuxi-serial.py ~/fuxi.log &                             # 把 USB 串口日志写到文件
python3 fuxi-ctl.py --log ~/fuxi.log status                     # 状态
python3 fuxi-ctl.py --log ~/fuxi.log shot --out screen.png      # 截图
python3 fuxi-ctl.py --log ~/fuxi.log reboot-fastboot            # 回到 fastboot
```

## 文档

- [porting.toml](porting.toml)：按硬件部分整理的移植记录
- [HANDOFF-fuxi-ios27.md](HANDOFF-fuxi-ios27.md)：实现细节、打包、调试与排查
- [AGENTS.md](AGENTS.md)：参与开发前先读
- UniXNU 指南：[设备仓库](https://unixnu.com/zh/porting/device-repository) · [移植步骤](https://unixnu.com/zh/porting/steps) · [启动镜像](https://unixnu.com/zh/guide/boot) · [仓库规范](https://unixnu.com/zh/contributing/repository)

提交信息按规范使用 `feat(<area>)`、`fix(<area>)`、`docs`、`build(<area>)`、`chore` 前缀。不要提交镜像、固件、苹果二进制、证书或手机的校准文件。
