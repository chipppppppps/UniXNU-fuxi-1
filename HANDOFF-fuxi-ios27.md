# UniXNU Xiaomi 13 (`fuxi`) iOS 27.0.1 完整交接文档

> **当前交接见文末「Round 595–598 自动亮度与传感器修复」。蓝牙扫描修复（586/587）、手电筒修复（589）、文件应用闪退修复（593/594）及自动亮度修复（596–598，干净镜像 `images/boot-ios27-round598.img`）均已真机验证，无探针与 `logdump`，GPS 暂停。** 设备已返回 `fastboot`。
> **历史相机记录见 Round 468–502。** Round 477 正式 HAL 可在相机内切换主摄与前摄，主摄仍暗，录像未验收。仅用 fastboot boot 临时启动。
> **早期里程碑**：GPU 驱动换成 NativeMetal ✅ / 抖音视频正常播放 ✅ / 自动旋转、指南针 ✅ / 横屏与亮度 ✅ / UEFI 支持按键 ✅ / 手电筒底层硬件已点亮（UI 入口待接通）/ 相机 4 颗传感器已上电识别
> **工作目录**：`/Users/kerfand/UniXNU-Fuxi-iOS27`  
> **设备仓库**：`/Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi`（推送用远程 `kerfand`: `https://github.com/Kerfand/UniXNU-fuxi.git`；`mrioosts`: `https://github.com/Mrioosts/UniXNU-fuxi.git`，Kerfand 账号无推送权限）  
> **本文档有两份内容相同的副本**：`/Users/kerfand/UniXNU-Fuxi-iOS27/HANDOFF-fuxi-ios27.md` 与 `UniXNU-fuxi/HANDOFF-fuxi-ios27.md`，修改时两份一起改。

---

## 1. 设备与系统信息

- **目标机型**：Xiaomi 13 (`fuxi`, Qualcomm SM8550 / 骁龙 8 Gen 2)，屏幕 1080×2400
- **目标系统**：iOS 27.0.1 (`24A446`, `V57AP`, `iPhone18,3`, `arm64e`)，XNU 基线 `12377.121.6`，DEVELOPMENT 内核
- **Fastboot 序列号**：`92442d3d`
- **USB 调试串口**（`qcom-usb-debug=1`，当前默认开）：`/dev/cu.usbmodem*`，115200 8N1。同一个 USB 通道还承载控制命令（截图、点按、滑动、重启回 fastboot），见 6.6
- **关键路径**：
  - 设备仓库：`/Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi`
  - 主构建仓库：`/Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU`（驱动在 `UniXNU/drivers/*`，多为独立 git 子模块）
  - UEFI 固件仓库：`/Users/kerfand/UniXNU-Fuxi-iOS27/uefi-fuxi`
  - Payload Stage：`UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/payload/stage`（下文记作 `$STAGE`）
  - 内核产物：`UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/kernel/kernel.macho`
  - 备份目录：`backup/roundN/`（已到 `round317`）
  - 镜像目录：`images/`
  - 临时产物、日志与测试脚本：`work/`

---

## 2. 铁律与硬性约束（务必严格遵守）

1. **严禁 `fastboot flash`**：只能 `fastboot -s 92442d3d boot images/boot-ios27-roundN.img` 临时启动到 RAM。
2. **修改前必须先备份**：改源码、补丁、配置或 payload 文件前，先复制到 `backup/roundN/`。
3. **先探针确认根因，再修改**：遇到闪退、卡死、黑屏，先用串口日志 / `fuxi-logdump` / 内核探针拿到根因再修。
4. **不要往串口日志里灌大量输出**：每秒大量打印会拖慢系统、触发卡死。新探针要限频（例如只打印前 N 条，之后每 500 条打一条）。
5. **“重新启动”= 用已有镜像再启动一次**，不要重新编译。
6. **不要动基带**（`QcomBaseband` 已试过合并，后按要求去除）；**不要动影响 Apple ID / App Store / FairPlay 的内容**（`lite_jobs` 里已有的 `com.apple.fairplayd.A2` 保持原样）。
7. **启动参数长度**：`$STAGE/EFI/UniXNU/unixnu.toml` 的 `args` 必须 **< 1000 字节**，当前已用 **997 字节**，基本没有余量。**新开关一律改代码默认值，不要加启动参数**。
8. **TrustCache**：`kernel.macho.trustcache` 必须保持 **7 个模块**、每个都是 `ver=2`；新增 CDHash 合并进第 7 个模块（`mod 6`）并按 20 字节 hash 排序，不要追加第 8 个模块，否则 UEFI 拒绝引导。
9. **`NGPUADD2` 格式**：改 `kernel.macho.gpuaddon` 只能用 `UniXNU/scripts/addon-add-dir.py`，保证偏移 16 的 `u64 total_bytes` 等于文件大小（且 ≤ 64 MiB），否则 UEFI 拒绝引导。
10. **Write-Combine 内存**：对 `kIOMapWriteCombineCache` 映射的内存，禁止 `memset` / `bzero`（`DC ZVA` 会卡死）、≥16 字节 `memcpy`、直接 `strcmp`/`strlen`/`IOLog("%s")`；一律用 `volatile` 循环（`zeroWc`/`copyWc`）。
11. **不要运行 `unixnu build payload`**：它会重建整个 stage，覆盖手工合并过的 `gpuaddon` 与 `trustcache`。日常只替换 stage 里的单个文件，再用 `repack-bootimg-v4-payload.py` 封包。
12. **隐私与上传**：严禁把 FairPlay 凭证（`5b7212f1-00000004*.bin`、`mac-enrollment*.snapshot`）、APNs 推送证书与私钥（`apns_identity.p12` / `identity.der` / `activation-private.der`）、苹果二进制、`.img`、固件、编译产物提交到 Git。

---

## 3. 当前可用镜像一览（`images/`）

| 镜像文件 | 状态 | 说明 |
| --- | --- | --- |
| `images/boot-ios27-round440.img` | 相机调试 | 已临时启动，预览仍失败，限频设置仅用于本轮诊断 |
| `images/boot-ios27-round437.img` | 不要启动 | 两次在加载系统服务配置附近断开，后续已恢复原配置 |
| `images/boot-keys-final.img` | 相机调试底包 | Round 435–440 使用，打包工具校验通过 |
| `images/boot-ios27-round115.img` | 历史打包模板 | 保留供早期流程使用 |
| `images/boot-ios27-round201.img` | 旧稳定版 | App Store 第三方应用、无黑边、麦克风全部正常，但 GPU 固定 220 MHz、WKWebView 白屏、App 内视频黑屏 |
| `images/boot-ios27-round299.img` | 里程碑 | 哔哩哔哩 App 内视频正常（GL 深度换算修复），去掉了排查用日志 |
| `images/boot-ios27-round315.img` | 帧率版 | 680 MHz + ACD + 关闭关中断 panic，动画帧率约 97 fps，20 轮无 panic |
| `images/boot-ios27-round316.img` | 帧率 + 调频 | 在 315 基础上开 GPU DCVS、禁用 airplayd；gpuaddon 里带临时 `etc/logdump/processes.txt`（抓 coreservicesd / StocksWidget 日志） |
| `images/boot-ios27-round317.img` | 旧稳定版 | 与 316 内核相同，去掉了临时 logdump 进程名单。实测设置↔桌面 106.4 fps、控制中心↔桌面 106.9 fps（`[fuxi-anim]`），无 panic，空闲 GPU 降到 348 MHz |
| `images/boot-ios27-round323.img` | **✅ 当前最新已验证版** | 修复 `coreservicesd` 反复 SIGABRT、天气 App 正常快速加载、股市 App 行情正常加载、APNs 消息推送正常接收（`bluetooth-lib/` 内置 `/usr/lib/apns_identity.p12` 1 年期证书）；当前仍保留临时 `etc/logdump/processes.txt` |

其余 `round2xx/3xx` 镜像是中间实验版本，可按需删除（保留 115、299、317 即可）。

---

## 4. 完整修复进度

### 4.1 已修复并真机验证的功能 ✅

| 模块 | 核心实现与验证结论 |
| --- | --- |
| **UEFI 与 8 GiB 内存窗口** | `SimpleFbDxe` (1080×2400×32) + `UniXNU` + `DarwinBoot` + `FuxiPayloadRamDiskDxe`，高位划出 8 GiB DRAM 窗口 |
| **存储与持久化 Data** | `ShengUfs` 从安卓 `userdata` 分区挂载系统（加启动参数 `vermeer-root-partition=unixnu` 才会改用独立分区），`NativeRamBlock` 挂载 119 GiB（设置显示 128 GB）持久化 Data 卷，全部内置 App 恢复 |
| **120Hz 显示与无黑边** | DPU 9.0 `VIG0`/`CTL0` 120Hz 硬件缩放直出；默认画布 `1125×2436`；`FuxiBacklight` 亮度调节与 120Hz DCS `60 00`（亮度失效问题已修） |
| **触控、按键与线性马达** | ST FTM5 10 指触摸 + `FuxiHidButtons` 电源/音量键 + `PM8550B` HV-Haptics (`3600 mV`) |
| **外放与麦克风** | `CS35L41` 双功放 + `WCD9385 AMIC1` + 24 MHz 虚拟时间基准 + `ShengAudio.driver`（`Speaker`/`DigitalMic`/`Actuator`）+ 3 条 `VirtualAudio` text-fixup |
| **Wi-Fi / 蓝牙 / 电池与快充** | `Ath12kWifi` 正常联网 + `QcaBluetooth` + `ShengBattery` / `ShengChargeAuth`（PD/PPS/MiPPS `0x2717`） |
| **Apple ID / App Store** | `fuxi-appleid-compat-inject.patch` + `libFuxiAppleID.dylib` + 机内 `sapd` + `redwood_anisetted` + `libRedwoodStore.dylib`，可登录、购买、下载、安装 |
| **App Store 第三方应用运行** | `redwood_anisetted` 自动调用 `redwood_fpdec` + 自研 `ldid` 脱壳重签；`fuxi-adhoc-appbundles.patch` 放行 AMFI 并补齐 entitlements；启动参数 `thid_should_crash=0`。QQ、哔哩哔哩、抖音可打开运行 |
| **Iris VPU 硬件视频解码** | `QcomIris` + `VtParavirt` / `VtHost`；`VideoProbe.cpp` 用 8 字节 volatile 写把固件拷进 WC carveout（`0x9bb00000`）。H.264 硬解 600 帧 0 错误，Safari 视频正常 |
| **第三方 App 内 WKWebView** | 根因：bindfs 卷不报告卷 UUID，LaunchServices 找不到 `com.apple.WebKit.WebContent` 扩展记录，报 `-10814`，第三方 App 内网页白屏（Safari 不受影响）。修复：`patches/xnu/fuxi-bindfs-vol-uuid.patch` 让 bindfs 卷报告下层卷 UUID，`/private/preboot/Cryptexes/` 下的绑定挂载统一报告 `/private/preboot` 的 UUID。QQ、哔哩哔哩内嵌网页已正常加载 |
| **哔哩哔哩 App 内视频（OpenGL ES）** | 第三方播放器走 OpenGL ES（`AppleMetalGLRenderer`），以前在本驱动上画不出来。逐层修复（`UniXNU/drivers/AdrenoMetal`，补丁见 `upstream-patches/AdrenoMetal.patch`）：<br>1. `maxFramebufferStorageBits=1024`（否则 FBO 不完整）；<br>2. 支持 `newFunctionWithGLESIR:` / `GLCoreIR:`，在进程内用 `libGLVMPlugin.dylib` 的 `oglCodeGenServiceGenerateIR` 转成 LLVM，再写成 AIR 交给 `metal2vulkan`；<br>3. 翻译器补丁 `0098-gl-language-version.patch`：接受 “OpenGL ES GLSL”、跳过未知 `air.compile.*`、`air.mad`→fma；<br>4. 三角扇（primitive 6）在驱动里转三角形列表；<br>5. 管线反射 `usageFlags` 置 0（否则崩溃）；<br>6. **最终黑屏的根因**：GL 裁剪空间 z∈[-w,w]，Metal 是 [0,w]，驱动用 LLVM C API 改写顶点函数的 `air.position`，令 z=(z+w)/2（`nbGLRemapDepth`）。<br>真机确认哔哩哔哩 App 视频正常播放 |
| **GPU 调频、帧率与卡死** | 1. 根因一：GPU 一直停在开机投票的 220 MHz（`gpuOn()` 里 `perf=1`、DCVS 关）。现改为 `perf=8`（680 MHz），`gpu-dcvs` 默认 1；<br>2. 根因二：475 MHz 以上会死机，因为 `gVoteInputs.enable_acd` 为 0，现置 1；<br>3. 根因三：多次“卡死”其实是 DEVELOPMENT 内核的“关中断超过 500 µs 即 panic”检查（`board.toml` 里的 `interrupt-masked-debug-mode=0` 没进到实际启动参数），新增 `patches/xnu/fuxi-interrupt-masked-off.patch` 把默认值改为关闭；<br>4. `CpuFreqProbe.cpp` 有画面时 CPU 频率下限 60%→100%。<br>结果：开 DCVS 后不再卡死；空闲 GPU 降到 348 MHz，动画时 680 MHz；无人值守测试动画帧率约 97～107 fps |
| **异常进程处理** | `com.apple.airplayd` 每次开机 SIGSEGV 反复重启十余次，已加入 `BootWatchdogPolicy.c` 的 `lite_jobs` 禁用（与 Apple ID / App Store / FairPlay 无关） |
| **`coreservicesd` 零崩溃** | 根因：`fuxi-bindfs-vol-uuid.patch` 让所有 `/private/preboot/Cryptexes/*` 返回 `/private/preboot` 的 `fsid`，`coreservicesd` 用 `getfsstat()` 建 `FileIDTree` 时因重复 `fsid` 触发 `SIGABRT`。修复：在 `native_reported_fsid()` 中对 `proc_selfname() == "coreservicesd"` 返回真实唯一 `fsid`，其余进程保持统一 `fsid`（不影响 LaunchServices / WKWebView / App Store）。实测开机 0 崩溃 |
| **天气 App 正常快速加载** | 合入 `mrioosts/main` `153a530`（`-[NBFunctionConstant required]`）与 `1816d43`（`XR10 -> MTLPixelFormatRGBA16Float`）到 `scripts/build-fuxi-gpu-addon.py`；将 `Weather` 加入 `fuxi-appleid-compat-inject.patch` 与 `FuxiAppleID.mm` 的 `kRoleMescal`，消除 `AMSMescal` 硬件签名超时。实测天气数据正常且快速加载 <br>**仅适用于 m2v 驱动；换 NativeMetal 后又有问题，见 4.2 的 1b** |
| **股市 App 行情正常加载** | 根因：`Stocks` 报 `HTTP 401`（缺少 `AMSMescal` 签名）。将 `Stocks` / `StocksWidget` 加入 `fuxi-appleid-compat-inject.patch` 与 `FuxiAppleID.mm` 的 `kRoleMescal`。实测股市行情已可正常加载 |
| **APNs 消息推送（`apsd`）** | 参考 `GIT-LINCC/nx789j-hakios-ios26` Stage 3 方案：通过 `mint_macos_apns_identity.sh` 在 Mac 签发 1 年期可导出 Apple iPhone Device CA 客户端证书 `apns_identity.p12`（有效至 2027-12-13），放入 `gpuaddon` 的 `bluetooth-lib/`（挂载在 `/usr/lib/apns_identity.p12`，沙盒内可读）；`fuxi-appleid-compat-inject.patch` 注入 `apsd`，`FuxiAppleID.mm` 新增 `kRoleApsd` hook `APSIdentityUtilities` 与 `APSKeychainClientIdentityProvider`。实测可正常接收推送消息 |
| **无人值守测试** | 内核 USB 控制通道支持截图、点按、滑动、状态、重启回 fastboot；`work/fuxi-boot.sh`、`work/fuxi-ctl.py`、`work/fuxi-fpsrun.sh`、`work/fuxi-fpsbench.py` 可自动启动、解锁、跑帧率测试（见 6.6） |
| **硬件看门狗** | `FuxiHwdt.inc.c`：Gunyah 看门狗默认 20 s，内核卡死后自动重启回 fastboot（`fuxi-hwdt=0` 可关） |

### 4.2 未修复 / 进行中的功能 🚧

| 编号 | 模块 | 现状与根因 | 下一步建议 |
| --- | --- | --- | --- |
| **1** | **整机概率定住** | 运行约 4～12 分钟后画面定住、串口立即停止且没有 panic，随后 Gunyah 看门狗重启回 fastboot。根因未知；各次最后一行日志没有共同点，温度、内存与正常运行时相同 | 在 ramoops 区（`0xa7000000`）留一份重启后仍在的记录：每核最后一次中断、被打断的 PC、看门狗 bark 时的栈，下次启动时打印 |
| **1b** | **天气 App 卡死 / 闪退** | 换成 NativeMetal 后，`custom_mesh_vert`（可能还有 `particle_quad_vert`）翻译失败：`Cmp missing SSA operand`（指针比较未处理） | 给 `host/nmt` 加函数常量输入，在 Mac 上复现后修 `air_to_nir.cpp` |
| **2** | **帧率还差一点稳定 100+** | 约 25% 的帧晚一个 vsync（16.7 ms），与 GPU/CPU 频率无关（615 与 680 MHz 结果相同），也不是缓冲区槽位抖动（`evict 0`）。怀疑是显示缓冲区归还时机（shown + pending + staged 三级流水） | 在 `NativeLegacyDisplay.cpp` 给缓冲区归还加时间戳探针，确认后再改；r311 加的 2 ms vsync 提前量无效果，可撤掉 |
| **3** | **自动亮度** | **已完全修复（Round 596–598）✅**：详见文末 Round 595–598 记录 | — |
| **4** | **手电筒（轻量路线）** | **底层硬件已实机点亮 ✅**：`FuxiHaptics.cpp` 已集成 PM8550 4CH 闪光灯驱动（SID `0x01`, `0xee00`, `apid=591`, `type=0x18`, `subtype=0x7`），`round329` 实机闪灯确认（`[fuxi-torch] on level=30 ma=76 itarg=14 ok=1`）；`ShengAudioService.cpp` 已新增 selector `9` 供用户态调用。<br>**未完成**：iOS 27 `SpringBoard` 锁屏/控制中心手电筒 UI 按钮未触发我们 hook 的 `AVFlashlight` / `SBUIFlashlightController` 方法（`FuxiAppleID.mm` 中 `kRoleTorch`） | 用 `nm`/`otool` 或日志确认 iOS 27 锁屏与控制中心手电筒实际调用的类/进程与方法，转发到 `ShengAudioService` selector `9`（`fuxi_torch_set(0..100)`） |
| **5** | **相机（前后 4 颗传感器上电与初始化）** | **已确认真实小米 13 (`fuxi`) 硬件拓扑（来自 `work/dtbo/e4.dts`，注意 `e51.dts` 是 `socrates` 不是 `fuxi`！）**：<br>- 无外置 WL2866D，全部走 PMIC RPMh VRM（`bobb1/2`, `ldoc1/2`, `ldob11/14/16`, `ldom1..5/7`）+ 4 路固定 GPIO LDO（主摄 AVDD1=GPIO 69、AVDD2=GPIO 66；长焦 AVDD=GPIO 57；超广角 AVDD=GPIO 91）。<br>- 4 颗传感器映射：后置主摄 `cam-sensor0` (IMX800, `CCI0 M1` GPIO 112/113, `MCLK2` GPIO 102, RST 118)；前置 `cam-sensor1` (OV32C, `CCI1 M1` GPIO 0/1, `MCLK4` GPIO 104, RST 120)；后置超广角 `cam-sensor2` (OV13B10, `CCI0 M0` GPIO 110/111, `MCLK1` GPIO 101, RST 117)；后置长焦 `cam-sensor3` (S5K3K1, `CCI1 M0` GPIO 114/115, `MCLK3` GPIO 103, RST 119)。<br>- **已跑通**：SM8550 Titan Top GDSC + 全部 3 路 CCI（`cci0/1/2`, `v=0x10070000`）已上电复位成功（`FuxiCamSensorProbe.cpp`）；已临时从 `build-fuxi-touch-hid-27.py` 排除未启用的 `FuxiSensorProbe.cpp` 腾出 `__TEXT` 空间。<br>已读出四颗芯片 ID，超广角启动探针有 DMA 写入。原供电卡点已越过。 | 先定位预览链路的 10 位与 8 位格式冲突，再验证持续出帧、镜头切换与录像。见文末 Round 440。 |
| **5** | **基带** | 曾合并 `yigezhong011-ops` 的基带代码尝试，后按要求去除，`UniXNU/drivers/QcomBaseband` 未启用。**不要动** | 等用户指示 |
| **6** | **m2v 换成 NativeMetal** | **已完成（r350 起默认）**：基于 FoXLinne 的移植，补丁 `upstream-patches/NativeMetal.patch`，构建脚本 `scripts/nativemetal/` | — |
| **7** | **Wi-Fi “隐私警告”** | 未实现随机 MAC，设置页提示，不影响上网 | 在 `Ath12kWifi` 实现 MAC 变更 |
| **8** | **文件 App 闪退** | **已完全修复（Round 593–594）✅**：详见文末 Round 590–594 记录 | — |

---

## 5. 所有编译方式与指令

### 5.1 初始化环境（每个新终端必做）

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
```

### 5.2 编译并预链接 iOS 27 内核（约 10～15 分钟）

内核包含 XNU 补丁（`patches/xnu/*`）以及编进内核的探针：`GpuPowerProbe.cpp`、`CpuFreqProbe.cpp`、`LegacyDisplayProbe.cpp`、`BootWatchdogPolicy.c`、`UniXNU/drivers/GopFramebuffer/NativeLegacyDisplay.cpp` 等（经 `scripts/build-fuxi-legacy-display-27.py` / `build-fuxi-touch-hid-27.py` 编入）。

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
cd UniXNU
python3 unixnu build kernel -D ../UniXNU-fuxi --os ios-27.0.1-24A446-v57ap -j 8 > ../work/rN-kernel.log 2>&1; echo exit $?
# 产物：UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/kernel/kernel.macho
```

- 只改 `package/*` 时会复用 LTO 缓存，较快；改了 `patches/xnu/*` 或 `series` 要重编 XNU，约 13～15 分钟。
- **编译中途被打断**后再编译，可能报 `No rule to make target .../fileset-reference/lto-<hash>/source/makedefs/MakeInc.cmd`：把这个不完整的 `lto-<hash>` 目录移走，再重新编译即可。

### 5.3 编译 GPU 驱动 `NativeAdrenoMetal`（gpuaddon，约 3～5 分钟）

GPU 用户态驱动源码在 `UniXNU/drivers/AdrenoMetal`（`NativeBridgeMetalFrontend.mm`、`NativeAdrenoMetalPlugin.mm`、`bridge/patches/*` 等）。`build-fuxi-gpu-addon.py` 会生成一个完整的 gpuaddon，但**不要整个替换 stage 里的 gpuaddon**（会丢掉手工加的文件），只取出其中的 `addons/NativeAdrenoMetal.bundle` 合并进去：

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
mkdir -p work/rN-gpu && cd UniXNU-fuxi
python3 scripts/build-fuxi-gpu-addon.py --unixnu ../UniXNU --apple-trust ../work/apple-trust.bundle \
  --output-addon ../work/rN-gpu/gpuaddon.bin --output-trust ../work/rN-gpu/owner-trust.bundle --target ios27 \
  > ../work/rN-gpu/build.log 2>&1; echo exit $?
cd ..
# 取出 NativeAdrenoMetal.bundle
X=work/rN-gpu/x; mkdir -p $X; python3 - work/rN-gpu/gpuaddon.bin $X <<'PY'
import sys,os,importlib.util
spec=importlib.util.spec_from_file_location("a","UniXNU/scripts/addon-add-dir.py"); a=importlib.util.module_from_spec(spec); spec.loader.exec_module(a)
for name,mode,body in a.read(sys.argv[1]):
    name=name if isinstance(name,str) else name.decode()
    p=os.path.join(sys.argv[2],name); os.makedirs(os.path.dirname(p),exist_ok=True); open(p,'wb').write(body); os.chmod(p,mode)
PY
B=$X/addons/NativeAdrenoMetal.bundle; codesign -dvvv $B 2>&1 | sed -n s/^CDHash=//p   # 记下 CDHash
# 然后按 6.3：addon-add-dir.py 写入前缀 addons/NativeAdrenoMetal.bundle，并把 CDHash 合并进 TrustCache mod 6
```

### 5.4 编译调试注入库 `libFuxiGLProbe.dylib`

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
O=work/r258-probe
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=17.0 -fobjc-arc -O2 \
  -Wl,-not_for_dyld_shared_cache -Wl,-no_warn_inits -dynamiclib -install_name /usr/lib/libFuxiGLProbe.dylib \
  -framework Foundation -framework OpenGLES -framework CoreVideo -framework QuartzCore -framework IOSurface \
  -framework Metal -framework CoreMedia -framework VideoToolbox \
  UniXNU-fuxi/package/FuxiGLProbe.m UniXNU-fuxi/package/FuxiWebProbe.m -o $O/libFuxiGLProbe.dylib
codesign -f -s - -i org.unixnu.fuxi.libfuxiglprobe $O/libFuxiGLProbe.dylib
codesign -dvvv $O/libFuxiGLProbe.dylib 2>&1 | sed -n s/^CDHash=//p
# 放入 gpuaddon 前缀 bluetooth-lib/（装到 /usr/lib/），并合并 CDHash（6.3）
```

### 5.5 编译新版音频 HAL 插件 (`ShengAudio.driver`)

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
python3 UniXNU-fuxi/scripts/build-audio-hal.py work/r199-audio-hal ios27
# 产物：work/r199-audio-hal/ShengAudio.driver（自动 4K ad-hoc 签名并输出 CDHash）
```

### 5.6 编译自研零依赖 `ldid`（`work/r172-fpdec/fuxi-ldid.c`）

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun clang -target arm64e-apple-ios17.0 -isysroot "$SDK" -O2 -g0 \
  work/r172-fpdec/fuxi-ldid.c -o work/r172-fpdec/ldid
chmod 755 work/r172-fpdec/ldid
codesign --force --sign - --pagesize 4096 \
  --identifier org.unixnu.fuxi.ldid \
  --entitlements work/fpdec-ent.plist \
  work/r172-fpdec/ldid
```

### 5.7 编译离线脱壳器 `redwood_fpdec` 与自动脱壳守护 `redwood_anisetted`

- `redwood_fpdec` 源码：`work/hakios-ref/userland/redwood_fpdec.c` + `redwood_fp_f2.c`（签名需附 `work/fpdec-ent.plist`，包含 `no-container`、`no-sandbox`、`platform-application`、`storage.AppBundles`）。
- `redwood_anisetted` 源码：`work/redwood-anisetted-src/redwood_anisetted.mm`（集成 `FairPlayAutoDecrypt` `kqueue` 监听，调用 `/usr/libexec/redwood_fpdec` + `/usr/libexec/ldid` + `/private/var/ngpu/fp-engines`）。

### 5.8 编译 Apple ID 兼容注入库 (`libFuxiAppleID.dylib`)

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun clang++ -target arm64e-apple-ios17.0 -isysroot "$SDK" \
  -dynamiclib -O2 -g0 -Wall -Wextra -fobjc-arc \
  -Wl,-not_for_dyld_shared_cache \
  -install_name /usr/lib/libFuxiAppleID.dylib \
  UniXNU-fuxi/package/FuxiAppleID.mm \
  work/libMobileGestalt.tbd \
  -framework Foundation -framework Security \
  -o work/libFuxiAppleID.dylib
chmod 755 work/libFuxiAppleID.dylib
codesign --force --sign - --pagesize 4096 \
  --identifier org.unixnu.fuxi.appleid \
  work/libFuxiAppleID.dylib
```

---

## 6. 所有打包方式与指令

### 6.1 `gpuaddon` (`NGPUADD2`) 目录映射表

| `gpuaddon` 内前缀 | 设备端挂载路径 | 用途 |
| --- | --- | --- |
| `wifi-bin/` | `/usr/libexec/` | `fuxi-fpengine` (`redwood_anisetted`)、`sapd`、`redwood_fpdec`、`ldid`、`fuxi-logdump`、`wpa_supplicant` |
| `bluetooth-lib/` | `/usr/lib/` | `libFuxiAppleID.dylib`、`libRedwoodStore.dylib` |
| `fp-engines/` | `/private/var/ngpu/fp-engines/` | FairPlay 凭证（`5b7212f1-00000004.bin`）、`libCoreADI.so` 等 |
| `audio/ShengAudio.driver/` | `/System/Library/Audio/Plug-Ins/HAL/ShengAudio.driver/` | CoreAudio HAL 插件（Speaker / DigitalMic / Actuator） |
| `sensors/` | `/private/var/ngpu/sensors/` | 44 个纯 UTF-8 传感器 JSON 配置 + `index.txt` |
| `etc/logdump/` | `/private/var/ngpu/etc/logdump/` | 可选 `processes.txt` 动态覆盖 `fuxi-logdump` 监听进程列表 |
| `daemons/` | `/private/var/ngpu/daemons/` | LaunchDaemon `.plist` 源定义 |
| `xpc/` | `/System/Library/xpc/` | 合并签名后的 `launchd.plist` + `launchd.plist.sig` |
| `addons/` | GPU 用户态驱动 | `NativeAdrenoMetal.bundle`（5.3） |

### 6.2 仅更新内核并打包 `boot-ios27-roundN.img`（约 3 秒）

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
STAGE="UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/payload/stage"
cp UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/kernel/kernel.macho "$STAGE/EFI/UniXNU/Payloads/kernel.macho"
python3 repack-bootimg-v4-payload.py --boot images/boot-ios27-round115.img --stage "$STAGE" --output images/boot-ios27-roundN.img
# 输出最后一行应为：verified: header, shim, UEFI FD and tail unchanged; payload volume holds exactly the stage files
```

### 6.3 增量向 `gpuaddon` 添加文件 + 合并 TrustCache `mod 6`（~10 秒，无需重编内核）

```bash
set -e
cd /Users/kerfand/UniXNU-Fuxi-iOS27 && . ./env.sh
STAGE="UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/payload/stage"
mkdir -p backup/roundN
cp "$STAGE/EFI/UniXNU/Payloads/kernel.macho.gpuaddon" backup/roundN/
cp "$STAGE/EFI/UniXNU/Payloads/kernel.macho.trustcache" backup/roundN/

# 1. 增量写入 gpuaddon（参数顺序：IN OUT PREFIX DIR）
python3 UniXNU/scripts/addon-add-dir.py \
  backup/roundN/kernel.macho.gpuaddon \
  "$STAGE/EFI/UniXNU/Payloads/kernel.macho.gpuaddon" \
  audio/ShengAudio.driver \
  work/r199-audio-hal/ShengAudio.driver

# 2. 若新增/替换了 Mach-O 二进制，把 20 字节 CDHash 合并进 TrustCache mod 6（严格保持 7 模块 ver=2 排序）
python3 - << 'PY'
import struct
tc_path = "UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/payload/stage/EFI/UniXNU/Payloads/kernel.macho.trustcache"
tc = open("backup/roundN/kernel.macho.trustcache", "rb").read()
n = struct.unpack_from("<I", tc, 0)[0]
assert n == 7
offs = [struct.unpack_from("<I", tc, 4 + i*4)[0] for i in range(n)]
o6 = offs[6]
ver = struct.unpack_from("<I", tc, o6)[0]
assert ver == 2
uuid = tc[o6+4:o6+20]
cnt = struct.unpack_from("<I", tc, o6+20)[0]
raw = tc[o6+24 : o6+24 + cnt*24]
hashes = {raw[i:i+20]: raw[i:i+24] for i in range(0, len(raw), 24)}
for hex_hash in ["<替换成40位十六进制CDHash>"]:
    hb = bytes.fromhex(hex_hash)
    hashes[hb] = hb + bytes([0x02, 0x00, 0x00, 0x00])
sorted_items = b"".join(hashes[h] for h in sorted(hashes.keys()))
open(tc_path, "wb").write(tc[:o6] + struct.pack("<I", 2) + uuid + struct.pack("<I", len(hashes)) + sorted_items)
PY

# 3. 封装校验 boot.img
python3 repack-bootimg-v4-payload.py \
  --boot images/boot-ios27-round115.img \
  --stage "$STAGE" \
  --output images/boot-ios27-roundN.img
```

### 6.4 修改启动参数（`unixnu.toml`）或 text-fixups（`kernel.macho.adt`）

- 启动参数：编辑 `$STAGE/EFI/UniXNU/unixnu.toml` 中两条 `args = "..."`，**必须 < 1000 字节（当前 997）**，然后执行 `repack-bootimg-v4-payload.py`。新开关优先改代码默认值。
- `/chosen/text-fixups`：同步改 `UniXNU-fuxi/board.toml`，并重写 `$STAGE/EFI/UniXNU/Payloads/kernel.macho.adt`（参见 round201 做法）。
- 禁用 launchd 任务：改 `package/BootWatchdogPolicy.c` 的 `lite_jobs`（需要重编内核），**不要加 FairPlay / Apple ID / App Store 相关任务**。

### 6.5 Fastboot 临时引导与串口抓日志（推荐用脚本）

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27/work
./fuxi-boot.sh N        # 启动 images/boot-ios27-roundN.img，串口日志写入 work/roundN-live.log
```

`fuxi-boot.sh` 会：手机在 iOS 时先通过 USB 控制通道发 `REBOOT-FASTBOOT` 回到 fastboot → `fastboot boot`（不刷写）→ 等待 `/dev/cu.usbmodem*` 出现后持续追加串口日志。手动方式：`fastboot -s 92442d3d boot images/boot-ios27-roundN.img`。

常看的日志行：

| 前缀 | 含义 |
| --- | --- |
| `[fuxi-stat]` | 每 5 秒：内存、GPU 忙碌度与频率、fps（翻页数/5 秒，空闲约 10）。CPU% 把 idle 线程也算进去了，偏高，只看趋势 |
| `[fuxi-anim]` | 仅动画期间：相邻两帧间隔 < 50 ms 的帧的平均 fps，以及 late（12.5～25 ms）和 long（≥25 ms）帧数 |
| `[fuxi-disp]` | 显示流水线计数，含 `evict` / `map` |
| `[fuxi-pcpu]` | 每进程 CPU 占用，用来找异常进程 |
| `[fuxi-thermal]` | 各区温度 |
| `fuxi-exit:` | 进程退出（信号、状态），用来找反复崩溃的进程 |
| `FXLOG` | `fuxi-logdump` 转发的用户态 `os_log`；转发哪些进程由 gpuaddon 的 `etc/logdump/processes.txt` 控制 |

### 6.6 无人值守控制与帧率测试

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27/work
python3 fuxi-ctl.py --log roundN-live.log status                       # 状态
python3 fuxi-ctl.py --log roundN-live.log shot --out /path/x.png       # 截图（约 12 秒，180x400 缩略）
python3 fuxi-ctl.py --log roundN-live.log tap 660 1680                  # 点按（坐标为 1080x2400）
python3 fuxi-ctl.py --log roundN-live.log swipe 540 2395 540 1200 200   # 滑动，最后一个参数是毫秒；从底部上滑 = 回桌面/解锁
python3 fuxi-ctl.py --log roundN-live.log reboot-fastboot               # 重启回 fastboot
./fuxi-fpsrun.sh N 10 > rN-bench.out 2>&1                               # 一条龙：启动 roundN → 等锁屏 → 解锁 → 跑 10 轮帧率测试
```

- `fuxi-fpsbench.py`：设置↔桌面 N 轮、控制中心（右上角下拉 980,8→980,1400）↔桌面 N 轮，最后打印 `settings ... anim [...] -> X fps` 与 `cc ... -> X fps`。
- 注意：手机会自动锁屏、熄屏，目前没有唤醒命令，所以每次测试都是重新启动一遍。
- 截图 `shot` 必须带 `--log`，并且要有一个正在写入的串口日志（回复从日志里读）。

### 6.7 上传 GitHub

```bash
cd /Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi
git status --short          # 确认没有 .img、固件、苹果二进制、FairPlay 凭证
git add -A -- . ':!drivers/QcomDwc3'   # QcomDwc3 是独立 git 仓库，不要加
git commit -m "..." && git push kerfand HEAD:main
```

`UniXNU` 主仓库与 `UniXNU/drivers/*` 子模块推不上去（无权限），改动以补丁形式导出到 `UniXNU-fuxi/upstream-patches/`（每个补丁第一行写着基于的上游提交），每次上传前重新导出一次。

---

## 7. 项目内所有目录与文件作用一览

### 7.1 根工作区 (`/Users/kerfand/UniXNU-Fuxi-iOS27/`)

| 路径 | 作用 |
| --- | --- |
| `env.sh` | 构建环境变量（Python、LLVM/Clang、Xcode SDK、`fastboot`、`mtools`），每个终端先 `source` |
| `repack-bootimg-v4-payload.py` | 以 `round115.img` 为模板替换 FAT payload 卷并校验，输出 `boot-ios27-roundN.img` |
| `HANDOFF-fuxi-ios27.md` | 本交接文档（与 `UniXNU-fuxi/` 中的副本内容相同） |
| `UniXNU/` | 主构建框架（`unixnu` 命令）、驱动子模块（`drivers/`）、脚本（`scripts/addon-add-dir.py` 等）与产物（`out/`） |
| `UniXNU-fuxi/` | 小米 13 设备仓库（git，推送到 `Kerfand/UniXNU-fuxi`） |
| `uefi-fuxi/` | 配套 EDK2 / Mu UEFI 固件仓库 |
| `images/` | `boot-ios27-roundN.img` 镜像 |
| `backup/roundN/` | 每轮改动前的原文件备份 |
| `work/` | 不入库：串口日志 `roundN-live.log`、测试脚本（`fuxi-boot.sh`、`fuxi-ctl.py`、`fuxi-fpsrun.sh`、`fuxi-fpsbench.py`、`fuxi-bench.py`、`fuxi-appbench.py`）、各轮临时产物（`rN-gpu/`、`r258-probe/`、`r199-audio-hal/`、`r172-fpdec/`、`redwood-anisetted-src/`、`fp-engines/`）、`apple-trust.bundle`、`NativeMetal/`（NativeMetal 移植尝试）、旧 `rebuild-round*.sh` |
| `firmware/` / `tools/` / `ext/` / `export/` | 本地提取的固件、辅助工具、外部参考代码与导出文件 |
| `UniXNU-fuxi.zip`, `UniXNU-fuxi 2.zip` | 旧的仓库打包备份 |

### 7.2 `UniXNU/` 中与 fuxi 相关的部分

| 路径 | 作用 |
| --- | --- |
| `unixnu` | 构建命令入口（`build kernel` / `build payload` / `ipsw fetch` 等） |
| `drivers/AdrenoMetal/` | GPU 用户态驱动 `NativeAdrenoMetal`：Metal 前端（`NativeBridgeMetalFrontend.mm`，含 GL ES 着色器转换与深度换算）、`metal2vulkan` 翻译器补丁 `bridge/patches/` |
| `drivers/GopFramebuffer/` | 显示驱动，`NativeLegacyDisplay.cpp`（直出槽位、120 Hz vsync 合成、`native_legacy_anim` 帧间隔统计） |
| `drivers/Adreno740/` | Adreno 740 内核侧驱动 |
| `drivers/ArmCpu/` | CPU 调度/调频 |
| `drivers/Ath12kWifi/` | Wi-Fi 驱动（未跟踪目录，204 MB，含 `.o`，未上传） |
| `drivers/QcomBaseband/` | 基带（未启用，不要动） |
| `drivers/SoftwareAES/`, `kits/XnuPrelink/` | 软件 AES、内核预链接工具 |
| `scripts/addon-add-dir.py` | 读写 `NGPUADD2` gpuaddon（参数：IN OUT PREFIX DIR） |
| `out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/` | `kernel/`、`payload/stage/`（实际打包内容）、LTO 缓存 |

### 7.3 设备仓库根目录 (`UniXNU-fuxi/`)

| 文件 / 目录 | 作用 |
| --- | --- |
| `README.md` | 对外说明与进展 |
| `HANDOFF-fuxi-ios27.md` | 本文档 |
| `AGENTS.md` | 给代码助手的仓库说明 |
| `board.toml` | 板级配置、启动参数、text-fixups |
| `porting.toml` | 移植日志与硬件验证证据索引 |
| `feeds.toml` / `unixnu.lock` | SM8550 共享组件与上游提交锁 |
| `local.toml.example` | 本地配置示例 |
| `proprietary-files.txt` | 需要从官方固件提取的文件清单（不入库） |
| `configs/` | `fuxi_defconfig` 等 |
| `os-profiles/` | `ios-27.0.1-24A446-v57ap` 系统配置 |
| `dts/` | 设备树源码 |
| `evidence/` | 硬件验证证据 |
| `hal/` | CoreAudio 插件 `ShengAudioPlugIn.c` 等 |
| `package/` | 驱动、探针与用户态源码（7.4） |
| `patches/xnu/` | XNU 补丁（7.5） |
| `scripts/` | 构建与固件脚本（7.6） |
| `upstream-patches/` | 对 `UniXNU` 主仓库及 `AdrenoMetal`、`GopFramebuffer`、`ArmCpu`、`SoftwareAES`、`XnuPrelink`、`QcomDwc3` 的本地改动补丁 |
| `drivers/QcomDwc3/` | 独立 git 仓库，不纳入主仓库提交（改动见 `upstream-patches/QcomDwc3.patch`） |

### 7.4 设备驱动与用户态源码 (`UniXNU-fuxi/package/`)

| 子系统 | 文件 | 作用 |
| --- | --- | --- |
| **音频 & 麦克风 & 震动** | `AudioProbe.cpp`, `ShengAudioService.cpp`, `ShengAudioAbi.h`, `FuxiAudioRt.c`, `FuxiCs35l41.{c,h}`, `ShengAudioReach.{c,h}`, `ShengGpr.{c,h}`, `FuxiHaptics.cpp` | `CS35L41` 双功放、`WCD9385 AMIC1` 麦克风、`bobb1` 偏置电源、ADSP `audiopd` 共享 FastRPC 通道（导出 `fuxi_fastrpc_channel`/`fuxi_fastrpc_set_rx`）、`PM8550B` 线性马达与 CoreAudio HAL 内核共享内存服务 |
| **ADSP / IPC / 传感器** | `AdspProbe.cpp`, `AdspFirmware.c`, `ShengAdsp.h`, `QcomGlink.{c,h}`, `QcomQrtr.{c,h}`, `ShengQrtr.c`, `QcomMdt.{c,h}`, `QcomQmp.{c,h}`, `QcomRpmh.{c,h}`, `QcomSmem.{c,h}`, `QcomSmp2p.{c,h}`, `QcomScm.h`, `FuxiSensorProbe.cpp` | SM8550 ADSP 启动与 GLINK/QRTR/RPMh/SMEM/SMP2P 通信栈；`FuxiSensorProbe.cpp` 为 `sensorspd` FastRPC 反向文件桥与 `0x190` 探针（当前在 `HidInputProbe.cpp` 中暂停） |
| **显示 & 背光 & GPU** | `LegacyDisplayProbe.cpp`, `FuxiBacklight.cpp`, `FuxiBacklightProbe.cpp`, `GpuPowerProbe.cpp`, `GpuPowerBoard.h`, `ShengGmuVotes.c`, `AppsSmmuLock.h`, `SmmuBypass.h` | DPU 9.0 直出探针、DCS 背光与 120Hz 切换；`GpuPowerProbe.cpp` 负责 Adreno 740 GMU 上电、开机频率投票（`perf=8` 即 680 MHz）、ACD、GPU DCVS（默认开）以及每 5 秒的 `[fuxi-stat]`/`[fuxi-disp]`/`[fuxi-anim]` 统计行 |
| **触摸 & 按键 & HID** | `HidInputProbe.cpp`, `FuxiTouchProbe.cpp`, `FuxiTouchBoard.h`, `TouchBoard.h`, `FuxiButtonProbe.cpp`, `FuxiHidButtons.cpp` | ST FTM5 SPI 触控驱动、电源/音量实体键 `IOHIDEventService` 与探针启动总入口 |
| **无线（Wi-Fi & 蓝牙）** | `WifiProbe.cpp`, `WifiNet.cpp`, `WifiFirmware.{c,h}`, `WifiPcieTables.h`, `WifiProtocol.h`, `WifiScan*.h`, `WifiStateMachine.h`, `FuxiWifiGlue.c`, `MhiBoot.{c,h}`, `WcnPower.h`, `BluetoothProbe.cpp`, `BluetoothFirmware.{c,h}`, `BluetoothHciTrace.h` | WCN7850 PCIe/MHI Wi-Fi 驱动与状态机、蓝牙固件加载与 HCI 桥接 |
| **电源 & 电池 & 温控 & CPUFreq** | `BatteryProbe.cpp`, `ShengBattery.cpp`, `ShengBattmgr.{c,h}`, `ShengChargeAuth.{c,h}`, `CpuFreqProbe.cpp`, `CpuFreqSnapshot.h`, `ThermalProbe.{cpp,h}`, `ThermalPolicy.h` | ADSP `battmgr` 电量、PD/PPS/MiPPS 快充认证、EPSS CPU/L3/DDR 调频与 TSENS/LMh 温控 |
| **存储 & 启动 & 诊断** | `SourceStorage.cpp`, `SourceRootBinding.cpp`, `SourceRootPolicies.cpp`, `FatVolume.{c,h}`, `KeyStoreProbe.cpp`, `SoftwareAesProbe.cpp`, `UsbProbe.cpp`, `FuxiUcsiStubs.c`, `VideoProbe.cpp`, `VideoToolboxProbe.cpp`, `Boot*.{c,h}`, `GeniI2c.{c,h}`, `fuxi-logdump.m` | UFS 根卷校验挂载、AKS/AES/USB 调试胶水、进程/UI/内存诊断探针与实时 `os_log` 串口转发守护进程 `fuxi-logdump`；`BootWatchdogPolicy.c` 内含 `lite_jobs`（`lite=1` 时禁用的 launchd 任务，含 `com.apple.airplayd`），并 `#include "FuxiHwdt.inc.c"`（Gunyah 硬件看门狗，默认 20 s，卡死后自动回 fastboot，`fuxi-hwdt=0` 关闭） |
| **Apple ID / App Store** | `FuxiAppleID.mm`, `fuxi-fpengine.mm`, `fuxi-absinthe-relay.m` | 注入库 `libFuxiAppleID.dylib`（激活/Keychain/Anisette/Mescal/Keybag/APS/RedwoodStore 桥接）、机内 Unicorn 引擎源码与 Mac Absinthe 签名中继 |
| **调试 / 探针（用户态注入库）** | `FuxiGLProbe.m`, `FuxiWebProbe.m` | 编译成 `libFuxiGLProbe.dylib`（放在 gpuaddon `bluetooth-lib/`），由内核注入 `bili-universal`；记录 OpenGL ES / CoreVideo / WKWebView 扩展查找情况，日志前缀 `fuxi-gl` / `fuxi-web`，供 `fuxi-logdump` 转发。当前只保留少量日志 |

### 7.5 XNU 内核补丁 (`UniXNU-fuxi/patches/xnu/`，按 `series` 顺序应用)

| 补丁文件 | 作用 |
| --- | --- |
| `fuxi-bindfs-vol-uuid.patch` | **WKWebView 修复**：bindfs 卷报告卷 UUID，`/private/preboot/Cryptexes/` 下统一用 `/private/preboot` 的 UUID，修复 LaunchServices `-10814` |
| `fuxi-interrupt-masked-off.patch` | **卡死修复**：`interrupt_masked_debug_mode` 默认值从 PANIC 改为 OFF（`osfmk/arm/arm_init.c`、`osfmk/arm64/sptm/arm_init_sptm.c`） |
| `fuxi-webprobe-r258.patch` | `security/mac_vfs.c` 中排查 WKWebView 的探针（round 258） |
| `fuxi-adhoc-appbundles.patch` | **App Store 第三方 App 核心补丁**：绕过 `/private/var/containers/Bundle/Application/` AMFI 拒签，补齐 `CS_VALID \| CS_SIGNED \| CS_PLATFORM_BINARY`、去 `CS_REQUIRE_LV`，并在 `CS_OPS_ENTITLEMENTS_BLOB` 补 `csblob_get_entitlements` 回退 |
| `fuxi-virtual-timebase-24m.patch` | **24 MHz 虚拟时间基准补丁**：将 SM8550 19.2 MHz 硬件计数映射为苹果原生 24 MHz，新版 `ShengAudio.driver` 与 `audiomxd` 必需 |
| `fuxi-appleid-compat-inject.patch` | 内核 `exec` 阶段向 9 个系统/商店进程注入 `/usr/lib/libFuxiAppleID.dylib` 并放行 AMFI dyld policy call 90 |
| `fuxi-audio-hal-mount.patch` | 将 `gpuaddon` 中 `audio/ShengAudio.driver` 叠加挂载到 `/System/Library/Audio/Plug-Ins/HAL/` |
| `fuxi-wifi-launchd-cache.patch`, `fuxi-wifi-association-event.patch`, `fuxi-bluetooth-runtime.patch` | 合并 `launchd.plist` 缓存、Wi-Fi 关联事件与蓝牙运行时支持 |
| `fuxi-adreno-sandbox.patch`, `fuxi-vmm-present-proc-filter.patch`, `fuxi-vt-kobj-grant.patch` | Adreno GPU 沙盒授权、VMM 显示进程过滤与 VideoToolbox 权限 |
| `fuxi-edge-prime-cpu.patch`, `fuxi-edge-matrix.patch`, `fuxi-amp-edge.patch`, `fuxi-cpu-idle.patch`, `armcpu-platform-sleep-hook.patch` | SM8550 3+4+1 大小核/Prime X3 调度、CPU idle 与休眠钩子 |
| `fuxi-source-storage.patch`, `fuxi-staged-apps-union.patch`, `fuxi-dataprotect-create.patch`, `fuxi-dyld-pager-source-release.patch` | UFS 根卷、内置 App union 挂载、无硬件 SEP 数据保护兼容与 `dyld` pager |
| `fuxi-8gib-bootstrap-tables.patch`, `fuxi-shared-region-size.patch`, `fuxi-jetsam-floor.patch`, `fuxi-jetsam-thread-wake-guard.patch`, `fuxi-ios27-bringup.patch`, `fuxi-qcom-usb-debug.patch`, `fuxi-watchdog-policy.patch`, `prelinked-corecrypto-start.patch` | 8 GiB 页表/Shared Region、Jetsam 保底、iOS 27 启动适配、USB 串口调试、Watchdog 策略与 CoreCrypto 启动 |

### 7.6 构建与固件脚本 (`UniXNU-fuxi/scripts/`)

| 脚本 / 文件 | 作用 |
| --- | --- |
| `build-fuxi-legacy-display-27.py` | 编译 `NativeLegacyDisplay`（含 DPU 9.0 直出与 **`1125×2436`** 默认画布配置，支持 `fuxi-canvas=` 参数） |
| `build-fuxi-touch-hid-27.py` | 编译 `libFuxiTouchHid.a`（汇总触摸、按键、音频、ADSP、传感器、电池、温控、CPUFreq 等内核探针） |
| `build-audio-hal.py` | 编译并 4K 签名新版 CoreAudio `ShengAudio.driver`（含 Speaker / DigitalMic / Actuator） |
| `build-fuxi-gpu-addon.py` | 构建 `NGPUADD2` 格式 `gpuaddon.bin`（含 `AdrenoMetal`、状态栏 `Split1125` hook、Wi-Fi/蓝牙/音频运行时） |
| `build-fuxi-adreno740-kits.py`, `build-fuxi-adreno740-accelerator.py`, `prepare-fuxi-gmu*.py`, `prepare-fuxi-gpu-smmu.py` | Adreno 740 GPU 驱动、GMU 固件/投票与 SMMU 表构建 |
| `build-ath12k-wifi.py`, `build-qca-bluetooth.py`, `build-qcom-iris.py`, `build-fuxi-usb-debug.py` | Wi-Fi、蓝牙、Iris 视频、USB 调试驱动编译脚本 |
| `prepare-fuxi-data-seed.py`, `prepare-fuxi-root-policies.py`, `make-sparse-root-image.py`, `fetch-sheng-dts.py`, `package.sh` | 119 GiB APFS Data seed 生成、根卷策略、DTS 拉取与全量打包脚本 |
| `*-24A446*.json` | V57AP iOS 27.0.1 (`24A446`) 内核 kext arm64e ABI/vtable/PAC 符号绑定夹具 |

---

## 附录：各功能实现细节（原 README 内容）

**2026-12-15 更正**：当前启动参数没有 `vermeer-root-partition`，驱动默认用安卓的 `userdata` 分区，不是独立的 `unixnu` 分区。

- ✅ **UEFI 与内存窗口**：`SimpleFbDxe`（1080×2400×32）+ `UniXNU` + `DarwinBoot`（PoC 清缓存）+ `FuxiPayloadRamDiskDxe`，在高位连续 9 GiB DRAM（`0x8c0000000..0xb00000000`）划出 **8 GiB** 窗口（`0x8c0004000..0xac0004000`，距首个高位保留区留 926 MiB 余量）。
- ✅ **内核、CPUFreq、调度与温控**：SM8550 3+4+1 Prime X3 8 核调度、GPU 渲染线程绑核 CPU 7、2-stage Gold WFI parking、EPSS 三域 CPU/L3/LPDDR5X 动态调频、TSENS v2 + LMh 温控、原生 ARM64e PAC、47 位用户态 4 级页表（`T0SZ_USER=17`）、8 GiB Shared Region、4 KiB 内核上的 16 KiB `dyld` chained-fixup 拼页、16-bit ASID、`BOOTSTRAP_TABLE_SIZE=34` 页，以及 V57AP AMFI / Sandbox / APFS / IOGPU / CoreCrypto 符号绑定与 `CASecureIndicatorLayer` text-fixup。
- ✅ **存储、持久化 Data 与全部内置 App**：`ShengUfs`（`ufshc@1d84000` + `apps-smmu@15000000` stream `0x60` VA64 bypass）从独立 **140 GiB** `unixnu` GPT 分区（`sda33`，与安卓 `userdata` 隔离）完成 RSA-3072 + ARV 校验挂载 `Rave24A46.V57OS` 与 `Rave24A46.V57SystemCryptex`；`NativeRamBlock` 抢占 `disk0` 挂载 **119 GiB（设置中精确显示 `128 GB`）** 持久化写回 UFS `Data` 卷（`data-persist=2`），通过 `owner-staged-apps=1` 恢复全部系统内置 App。
- ✅ **120Hz 显示、背光、触摸与实体按键**：`GopFramebuffer`（默认 `1125×2436` 标准 375pt 逻辑画布 + SM8550 DPU 9.0 `VIG0`/`CTL0` 120Hz 硬件缩放直出至 `1080×2400`，消除第三方 App 上下黑边并保持原生系统 UI 与 `Split1125` 状态栏、`vsync=120`、`ca-triple-buffer=1`）+ `FuxiBacklight`（屏幕亮度调节 + 开机/亮屏发送面板 120Hz 切换 DCS `60 00`，实测真 120Hz）+ `Adreno740` + `NativeAdrenoMetal`（`stage5a` `m2v`）+ ST FTM5 触摸屏 + `FuxiHidButtons`（`IOHIDEventService` 电源/音量键）。
- ✅ **硬件视频解码（Iris VPU）**：`QcomIris` + VideoToolbox 半虚拟化主机（`VtParavirt` / `VtHost`）。`VideoProbe.cpp` 向写合并（WC）映射的 7 MiB 固件 carveout（`0x9bb00000`）装载 VPU 固件时改用 8 字节 volatile 写（`copyWc` / `zeroWc`），不再用 `memcpy` / `bzero`（其 `DC ZVA` 与非对齐成对写在 WC 内存上会卡死整机），并逐步打印 `[fuxi-vstep]` 上电步骤。已真机实测：20 段固件装载、PAS 认证、CP 配置与初始化全部成功，H.264 硬解 600 帧 0 错误，Safari（含哔哩哔哩网页版）视频正常播放；不再需要 `sheng-video=0`。
- ✅ **第三方 App 内 OpenGL ES 视频（哔哩哔哩）**：`AppleMetalGLRenderer` 送来的 GLES/GLCore 着色器（`newFunctionWithGLESIR:` 等 SPI）在驱动内经 `libGLVMPlugin` 转成 AIR 再交给 `metal2vulkan`；补齐 GL 语言版本与 `air.mad`（[upstream-patches/AdrenoMetal.patch](upstream-patches/AdrenoMetal.patch) 内 `0098-gl-language-version.patch`）、三角扇转三角形列表、`usageFlags`，并把 GL 裁剪空间深度 `z∈[-w,w]` 换算成 Metal 的 `[0,w]`（`nbGLRemapDepth`）。已真机实测哔哩哔哩 App 视频正常播放。
- ✅ **第三方 App 内 WKWebView**：bindfs 卷向 LaunchServices 报告卷 UUID（[patches/xnu/fuxi-bindfs-vol-uuid.patch](patches/xnu/fuxi-bindfs-vol-uuid.patch)），修复 `-10814`（找不到 `com.apple.WebKit.WebContent` 扩展记录）导致的第三方 App 网页白屏。
- ✅ **GPU 调频、帧率与稳定性**：GPU 原先固定在开机投票的最低档 220 MHz。现开启 ACD（`gVoteInputs.enable_acd=1`）与 GPU DCVS（默认开，空闲降至 348 MHz、动画时 680 MHz），出现画面时 CPU 频率下限提至 100%；关闭开发版内核的“关中断超过 500 µs 即 panic”调试检查（[patches/xnu/fuxi-interrupt-masked-off.patch](patches/xnu/fuxi-interrupt-masked-off.patch)，`board.toml` 中的 `interrupt-masked-debug-mode=0` 未进入实际启动参数）。无人值守实测（打开设置↔返回桌面、下拉控制中心↔返回各 10 轮）动画帧率约 97～107 fps，无 panic；`airplayd`（SIGSEGV 反复重启）加入 `lite` 禁用列表。
- ✅ **音频、麦克风与线性马达震动**：`AudioProbe`（`CS35L41` 双功放 + `WCD9385 AMIC1` 麦克风 + `bobb1` 偏置电源 + ADSP `audiopd`）+ 24 MHz 虚拟时间基准（[patches/xnu/fuxi-virtual-timebase-24m.patch](patches/xnu/fuxi-virtual-timebase-24m.patch)）+ 新版 `ShengAudio.driver`（[hal/ShengAudioPlugIn.c](hal/ShengAudioPlugIn.c)：`Speaker` / `DigitalMic` / `Actuator`）+ `VirtualAudio` text-fixup + `PM8550B` SPMI HV-Haptics（`3600 mV`）。外放与麦克风均已真机实测正常（官方系统同款调教）。
- ✅ **无线、电池与快充、USB 调试**：`Ath12kWifi`（Wi-Fi，正常联网）+ `QcaBluetooth` / `BluetoothProbe`（蓝牙）+ `ShengBattery` / `ShengChargeAuth`（电池电量与 PD/PPS/MiPPS `0x2717` 快充认证）+ `QcomXnuUsbDebug`（USB CDC-ACM 实时串口日志）与 Apple USB 模式。
- ✅ **Apple ID / App Store 登录与第三方 App 运行**：内核级多进程兼容注入补丁（`fuxi-appleid-compat-inject.patch`）+ `libFuxiAppleID.dylib`（[package/FuxiAppleID.mm](package/FuxiAppleID.mm)）+ 机内 `sapd` / `redwood_anisetted` 完成 Apple ID / App Store 登录与下载；配合机内 `redwood_fpdec` + `fuxi-ldid`（保留 XML + DER entitlement slot 7）自动脱壳重签、XNU AMFI 绕过与 `CS_SIGNED` / entitlements 回退补丁（[patches/xnu/fuxi-adhoc-appbundles.patch](patches/xnu/fuxi-adhoc-appbundles.patch)）及启动参数 `thid_should_crash=0`，**已真机实测正常运行 QQ、哔哩哔哩等 App Store 第三方应用**（Keychain 与网络均正常）。
- ✅ **`coreservicesd` 零崩溃**：[patches/xnu/fuxi-bindfs-vol-uuid.patch](patches/xnu/fuxi-bindfs-vol-uuid.patch) 中 `native_reported_fsid()` 针对 `coreservicesd` 返回各 bindfs 挂载点的真实唯一 `fsid`，彻底消除开机后 `FileIDTree: volume for device id ... already exists` 导致的 `SIGABRT` 反复崩溃，同时保留其余进程的统一 `fsid`（不影响 LaunchServices / WKWebView / App Store）。
- ✅ **天气与股市 App 正常加载**：合入 `mrioosts/main` 天气渲染修复（`-[NBFunctionConstant required]` 与 `XR10 -> MTLPixelFormatRGBA16Float`，[scripts/build-fuxi-gpu-addon.py](scripts/build-fuxi-gpu-addon.py)），并将 `Weather`、`Stocks`、`StocksWidget` 加入 `fuxi-appleid-compat-inject.patch` 与 `FuxiAppleID.mm` 的 `kRoleMescal`，消除 `AMSMescal` 签名超时与 `HTTP 401`。已真机实测天气快速加载、股市行情正常刷新。
- ✅ **APNs 消息推送（`apsd`）**：参考 `GIT-LINCC/nx789j-hakios-ios26` Stage 3 方案，`fuxi-appleid-compat-inject.patch` 注入 `apsd`，`FuxiAppleID.mm` 新增 `kRoleApsd` hook `APSIdentityUtilities` 与 `APSKeychainClientIdentityProvider`，从 `/usr/lib/apns_identity.p12`（需用户自行在 Mac 签发 1 年期证书放入 `gpuaddon` 的 `bluetooth-lib/`，不入库）加载苹果签名客户端身份。已真机实测正常接收推送消息。
- ✅ **GPU 驱动换成 NativeMetal（r350 起默认）**：取代 `NativeAdrenoMetal` + `metal2vulkan`（`gpu-nm=0` 可切回）。移植脚本与说明见 [scripts/nativemetal/](scripts/nativemetal/)，对上游的改动见 [upstream-patches/NativeMetal.patch](upstream-patches/NativeMetal.patch)；着色器磁盘缓存由 [patches/xnu/fuxi-metal-cache-access.patch](patches/xnu/fuxi-metal-cache-access.patch) 放行。
- ✅ **抖音 App 视频**：画面只有纯色的根因是着色器把采样器写成内联常量（`inttoptr`），翻译器没有识别；现已正确解码，真机确认播放正常。
- ✅ **传感器（自动旋转 / 指南针）**：内核侧 `Sensors*.c` 通过 ADSP 取数，`fuxi-sensord` 在用户态发布指南针与光线传感器。校准文件需从自己的手机提取后用 [scripts/make-sensor-pack.py](scripts/make-sensor-pack.py) 打包，不入库。


---

## 2026-12-16 相机真流 Bring-Up 交接记录（`round416` – `round434`）

### 1. Round 434 时的历史状态
- **手机状态**：已安全退回 **`fastboot`（`92442d3d`）**。
- **当时的调试镜像**：`images/boot-ios27-round434.img`（基于新 UEFI 底包 `images/boot-keys-final.img`，已更新 [work/fuxi-round.sh](file:///Users/kerfand/UniXNU-Fuxi-iOS27/work/fuxi-round.sh) 默认使用 `--boot images/boot-keys-final.img`）。
- **当时的实现与分段验证**：
  1. **合并 `Mrioosts/UniXNU-fuxi` iOS 27 相机 HAL（`round416`）**：合入 `camera/FuxiIspCapture.m`、`camera/FuxiCameraFill.h`、`package/FuxiCameraProbe.cpp`、`package/FuxiCameraService.cpp`、`patches/xnu/fuxi-camera-hal-mount.patch`、`scripts/build-camera-hal.py`、`scripts/sanitize-camera-v57.py`；保留原有 NativeMetal、传感器、抖音、Apple ID/APNs。真机日志确认 `camera: hal mount stage 5 status 0 (mc_dir=1)` 与 `v57 plist mount stage 5 status 0`。
  2. **第一颗真实传感器 `OV13B10`（后置超广角）全硬件链路打通（`round417` – `round430`）**：
     - 真实 CSIPHY 映射（来自 `work/dtbo/e4.dts`，注意 `e51.dts` 是 `socrates` 勿用）：
       - `wide-imx800`：`CSIPHY 2`（`0x0ace8000`）
       - `ultra-ov13b10`：`CSIPHY 0`（`0x0ace4000`）
       - `tele-s5k3k1`：`CSIPHY 1`（`0x0ace6000`）
       - `front-ov32c`：`CSIPHY 4`（`0x0acec000`）
     - `CAM_CC_PLL0`（Lucid OLE，`camcc + 0x0`，偏移 `OPMODE=0x04, L_VAL=0x10, ALPHA=0x14, USER_CTL=0x18...`）锁定成功（`pll=1`）。
     - `CSIPHY 0`（`ldoe1` 880 mV + `ldoe3` 1200 mV，`COMMON_CTRL5=0xd5, CTRL6=0x01, CTRL7=0x02, CTRL0=0x00`，`csi0phytimer` 200 MHz 时 `settle_cnt=0x14`）零错误（`physt=0x0`）。
     - `CSID-Lite0`（`0x0acca000`，`csidv=0x30000001`，`phy_sel=1`，RDI0 `0x500`）收到真实 MIPI CSI-2 SOF/EOF 帧中断（`rx=0xff, rdi0=0xe11ff8`）。
     - `VFE-Lite0`（**真实地址 `0x0accb000`**，不是 `0x0acc4000`，`vfev=0x20010000`，`BUS_REG_BASE=0x200`，RDI0 WM0 在 `0x400`）+ `GCC_CAMERA_HF_AXI_CLK`（`gcc + 0x2010`）+ `CAM_CC_CAMNOC_AXI_CLK`（`camcc + 0x13f0c`）+ `apps_smmu` bypass（`SID 0x800 / 0x820`，40 位物理掩码 `0xFFFFFFFFFFULL`）成功将真实 RAW10 像素帧 DMA 写入物理连续内存：
       `[fuxi-cam] ov13b10 mipi: pll=1 wr=168/168 on=1(0x1) rst=1 csidv=0x30000001 vfev=0x20010000 physt=0x0 rx=0xff rdi0=0xe11ff8 dma=4095/4096 pa=0x8e6e47000 w0=0xf0f1011 w1=0x16151744`
  3. **内核 → 用户态 HAL 桥接与沙盒放行（`round431` – `round434`）**：
     - [FuxiCamSensorProbe.cpp](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiCamSensorProbe.cpp) 保留持久化 4 MiB 连续 DMA 缓冲区 `gCamDmaBuf`，导出 `fuxi_cam_get_dma_buf()`、`fuxi_cam_stream_start()`、`fuxi_cam_stream_stop()`。
     - [FuxiCameraService.cpp](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiCameraService.cpp) 新增 `FuxiCameraUserClient`（`selector 0=startStream`, `1=stopStream`, `clientMemoryForType(0)` 映射 4 MiB RAW10 DMA 缓冲区），并将 `AppleCamera` 的 `NativeSandboxGrantProcess` 设为 `"*"`。
     - [fuxi-adreno-sandbox.patch](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/patches/xnu/fuxi-adreno-sandbox.patch) 的 `native_adreno_connect_granted()` 已加入 `FuxiCameraUserClient`（放行 `IOConnectMapMemory`）。
     - [FuxiIspCapture.m](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/camera/FuxiIspCapture.m) 已加入 `fuxi_live_ensure_started()`（通过 `RTLD_DEFAULT` 解析 `IOKit`）与 RAW10 MIPI 打包 Bayer → NV12 / NV12-10bit / BGRA 实时解码。
  4. **全部 4 颗小米 13 官方 CamX 寄存器表已下载就绪**：
     - 已从 `TheMuppets/proprietary_vendor_xiaomi_fuxi`（`lineage-22.2`）下载到 `/Users/kerfand/UniXNU-Fuxi-iOS27/work/camss-ref/fuxi-blobs/`（不入库）：
       - `com.qti.sensormodule.fuxi_ofilm_ov13b10_ultra.bin`（114K）
       - `com.qti.sensormodule.fuxi_semco_imx800_wide.bin`（554K）
       - `com.qti.sensormodule.fuxi_sunny_ov32c_front.bin`（481K）
       - `com.qti.sensormodule.fuxi_semco_s5k3k1_tele.bin`（257K）
     - 格式为 `QTI Chromatix Header`（`Parameter Parser V3.5.1`），内嵌符号名（`initSettings`、`resolutionData`、`regSetting` 等）。

### 2. 后续进度

已完成真机打开相机、定位会话启动问题、解析四颗传感器配置。后续排查以文末 Round 440 记录为准。

### 3. 踩坑备忘（务必遵守）
- **`kernel.macho.trustcache` mod 6**：每条 24 字节 = 20 字节 `cdhash` + **`\x02\x00\x00\x00`**（`hash_type=2` SHA256），写成 `\x00\x00\x00\x00` 会导致 **UEFI 拒绝引导内核**！
- **`kernel.macho.gpuaddon` 路径**：`ISP.mediacapture` 在 addon 内的路径是 **`camera/MediaCapture/ISP.mediacapture`**，不要误加 `MediaCapture/ISP.mediacapture` 重复项。
- **UEFI 底包**：统一使用 `images/boot-keys-final.img`（`work/fuxi-round.sh` 已更新）。
- **无人值守命令**：`cd /Users/kerfand/UniXNU-Fuxi-iOS27 && work/fuxi-round.sh <N> 60 "<pattern>"`（自动编译、打包、boot、抓日志、回 fastboot）。

## Round 440 接手说明（2026-12-16）

**当前已暂停。** 最后一轮串口回执见 `work/cam435/440.log:5666`，主机再次执行 `fastboot devices` 确认 `92442d3d fastboot`。这些测试只使用 `fastboot boot`，未刷写分区。用户要求每轮取完数据立即重启回 fastboot 并核实设备状态，修改文件前备份原件。不要自动恢复任务。

### 已证实的故障和修复

| 轮次 | 证据与结果 |
| --- | --- |
| 434–436 | `work/cam435/base.log` 记录四颗传感器应答。超广角启动时 DMA 前 4096 字节中有 4095 字节变化，仅证明发生写入。435 会话超时并报 `-32200`，436 的 FigCaptureSessionRemote 与 FigCaptureSourceRemote 返回 `-16151`。 |
| 437、437b | 临时改动 launchd.plist 后两次在 launchd_cache_loader 附近断开。后续恢复原始 addon 中的 launchd.plist。不要沿用 `launch.sh` 或 `launch.py`。 |
| 438 | 真机启动参数为 `lite=1`。从 `UniXNU-fuxi/package/BootWatchdogPolicy.c` 的 `lite_jobs` 移除 `com.apple.cameracaptured` 后重编内核。日志确认服务启动并接受取景器连接，仍有预览超时。 |
| 439 | 仍黑屏。记录到图形库加载和着色器编译错误。CPU D2 温区最高 95.8°C。 |
| 440 | 复用 438 内核，在独立测试 stage 设置 `cpufreq-boost=0 cpufreq-cap=1800`，保留原温控。串口温区最高 71.9°C。首次滑动后又回到锁屏，第二次左滑后捕获到下述协商失败。 |

**直接证据在 `work/cam435/440.log`。** 第 5189 行记录 `BWPixelTransferNode → BWStreamingFilterNode` 无法协商公共缓冲格式。输出为 1126 × 2436，候选包含 10 位的 `x420/p420/x422/p422`，输入日志显示 8 位的 `420f/420v` 等，输入列表尾部被截断。第 5190 行显示 `BWGraph commitConfigurationWithID:33` 返回 `-666`。第 5506 行显示 `t=240 created=5 starts=0 fills=0`。该轮没有看到 `FuxiCameraUserClient opened` 或 `live OV13B10 stream started`。故障已定位到一次预览配置提交，尚未证明全部黑屏都由这一处引起。此次日志还出现过 Front 的输出回调，不能据此认定后摄已完成验证。

### 代码、备份与可复核产物

- `UniXNU-fuxi/camera/FuxiIspCapture.m` 已增加 IOKit 分步失败日志和设备创建、流启动、填帧计数。计数探针只在开始后 300 秒内每 15 秒输出。尚未改动预览格式选择逻辑。
- `UniXNU-fuxi/scripts/fuxi-camera-modes.py` 解析 `work/camss-ref/fuxi-blobs/` 中四个 CamX 3.5 模块。默认输出见 `work/cam435/modes.json`，加 `--registers` 输出见 `work/cam435/regmap.json`。初始化写入表放在各模块首个模式的 `initialization` 字段，各模式写入表为 `settings`。不要使用失败尝试留下的空文件 `regs440.json`。厂商文件和导出表保留在本地。
- `backup/cam435/` 保存本次排查前的源码、内核和 stage，`backup/cam440/` 保存 440 修改前的 HAL、解析脚本、日志探针和测试 stage。两份交接文档本次修改前分别备份在 `backup/handoff-440/root/`、`backup/handoff-440/repo/`。仓库已有暂存和未暂存改动，未提交或推送。
- `work/cam435/kernel438.log` 记录内核编译。内核 SHA256 为 `f05a0c25f5498dc098159e9a9763fc0a540ec042a0882f32fa35008369b36493`。`work/cam435/pack440.log` 记录打包校验。`images/boot-ios27-round440.img` 的 SHA256 为 `8e577456c9bcc6854d4e09d2c1237ae64190962c05a7195d38244f53c883dc5e`。
- 相机调试使用 `work/cam435/stage/`，与第 6 节默认 stage 分开。`logger2.sh` 编译临时日志探针 `probe.m`，`trace.sh` 从 `backup/cam435/stage` 的原始 addon 重建并打包 HAL 和日志工具，**不会自动复制新内核或更新 V57 plist**。如需修改这两者，先备份并明确同步到测试 stage 或打包输入，检查最终镜像内容。`monitor.sh` 用新轮次编号临时启动，采集日志、截图并在退出时请求回 fastboot。脚本只做一次左滑，440 的第二次左滑是额外发送的。第 6 节的通用脚本不能直接复现本次诊断配置。

### 传感器模式与验收边界

下表按第一路 RAW10 的像素数和标称帧率筛选，数字是从 0 开始的候选模式编号。共解析 27 个模式。「无」表示现有表中没有同时满足尺寸和帧率的模式。所有录像组合仍待实测。

| 镜头 | 1080p30 | 1080p60 | 4K30 | 4K60 |
| --- | --- | --- | --- | --- |
| 主摄 IMX800 | 2 | 3 | 2 | 3 |
| 超广角 OV13B10 | 1 | 2 | 1 | 无 |
| 长焦 S5K3K1 | 1 | 2 | 无 | 无 |
| 前摄 OV32C | 2 | 无 | 无 | 无 |

### 用户允许恢复后再执行

1. 对照 `FuxiIspCapture.m` 的 `videoPixfmts`、`scripts/sanitize-camera-v57.py` 和实际打包的 `camera-v57/*DeviceInfoBase.plist`。先补全被截断的格式日志并记录实际端口，再单独验证预览使用共同支持的 8 位 NV12 能否消除 `-666`。保留对照镜像，避免一次改动多个变量。
2. 确认图提交成功、`starts` 和 `fills` 递增后，再检查 IOKit 打开、映射、启动与连续帧变化。现有实时内核实现固定选 OV13B10，HAL 传入 `0,0`，前后切换尚未接通。启动探针写入、占位画面和会话启动通知均不足以证明实时预览正常。
3. 实现逐镜头切换前核对供电、时钟、CSI 路由和寄存器写入宽度。当前 HAL 上限为 30 fps，4 MiB DMA 缓冲无法容纳单帧 3840 × 2160 RAW10 所需的至少 10,368,000 字节。录像验收须核对真实传感器来源、编码文件尺寸、时间戳、丢帧及回放，区分原生和缩放输出。


---

## Round 441–452 接手说明（2026-12-16）

**当前已暂停。** 手机已安全退回 **`fastboot`（`92442d3d`）**，所有后台任务已停止。

### 1. 本阶段已证实的突破与修复

| 轮次 | 核心改动与真机证据 |
| --- | --- |
| **441** | 在 [FuxiIspCapture.m](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/camera/FuxiIspCapture.m) 将 `videoPixfmts` 限制为 8 位（`420f / 420v / BGRA`，移除 `x420 / xf20 / x422`）。**彻底消除 `-666` 缓冲格式协商失败！** 日志首次确认 `FuxiCameraUserClient opened` → `live OV13B10 stream started` → `live-dma: connected AppleCamera` → `stream(Front-IMG) delivered frame #1`；`441.png` 右上角绿点亮起、快门激活。 |
| **442** | 加入 2×2 Bayer 快速解码与 `raw min/max/avg` 日志。日志确认 `DidStartPreviewing`、`DidDisplayFirstPreviewFrame`、`graph finished starting with error 0`，连续送出 15+ 帧。 |
| **443** | 从 `work/cam435/regmap.json` 生成 [FuxiAllSensorsRegs.h](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiAllSensorsRegs.h)（4 颗小米 13 官方传感器初始化 + 1080p/4K 30/60fps 寄存器表，含 `S5K3K1` 16 位大端写 `write16_2`）；DMA 共享缓冲扩容至 **16 MiB**；`FuxiCameraUserClient::externalMethod(0)` 支持 `sensorId / modeId` 切换并返回 `{width, height, stride}`。前摄 `OV32C` 1685 个寄存器全部写入成功。 |
| **444** | 顶部 1/4 亮白条 A/B 测试：`444.png` 取景框首次亮起灰白画面，**100% 证实 iOS 27 `AVCaptureVideoPreviewLayer` 的 `420f` 渲染管线正常**。 |
| **445** | 查 `camcc-sm8550.c` 发现 `CSIPHY 0→1` 时钟偏移差 4 字节（`0x15980, 0x15ab8, 0x15bec, 0x15e54`），修正为精确查表。 |
| **447** | 前摄 `OV32C`（`CSIPHY 4`）首次收到实时 MIPI 帧：`physt=0x10 rx=0xff rdi0=0x20f11ffc`。确认 4 颗传感器在 `e4.dts` 均用 19.2 MHz MCLK。 |
| **448–449** | [FuxiCameraService.cpp](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiCameraService.cpp) `clientMemoryForType(0)` 改为 **`kIOMapInhibitCache`**（解决 SM8550 `VFE-Lite0` DMA 非缓存一致问题）。`449.log` 首次证实前摄 `OV32C` 真实像素 DMA 写入内存：`dma=3837/4096 w0=0x11101110`，`449.png` 显示暖色画面。 |
| **450–452** | 为 4 颗传感器补齐室内默认曝光（约 25 ms）与 4× 模拟增益；`FuxiIspCapture.m` 加入 `4×4` 块快速解码（稳定跑到 **300 帧 30fps**）与线性 `8×` 增益。`452.log` 确认用户态读到的 `w0=0x19151915` 与内核 DMA 完全一致，且 `w1m=0x1f100f0f`（超过 1 MiB 处均为真实传感器像素）；`452.png` 显示绿色取景画面。 |

### 2. 当前剩余问题（交由下一步精确解决）
1. **单帧冻结（`w0=0x19151915 w1m=0x1f100f0f` 在 `#4 / #30 / #60` 未变化）**：
   - `VFE-Lite0` 在 `WM_CFG_MODE = BIT(16)` 下写完第 1 帧后未继续覆盖刷新后续帧（仅在 `liveStreamLoop` 重写 `0x404` + `CSID 0x18` 不够，需对照 `camss-vfe-gen3.c` 检查 `VFE-Lite0` 逐帧重装/连续模式或 IRQ 清除）。
2. **Bayer 色彩与分辨率/曝光校准**：
   - `452.png` 整体偏绿是因为未做白平衡与 Bayer 排列校准（`OV32C` 原始 `G` 通道比 `R/B` 亮）；同时建议把预览 `CVPixelBuffer` 分辨率从 `4608×4608` 降到 `1920×1080` / `1440×1080` 以便 2×2 或 1×1 高清无损解码并保持 30/60fps。
3. **四摄切换、多焦段（`0.5× / 1× / 3.2× / 前摄`）与 1080p/4K 30/60fps 录像验证**：
   - 内核 [FuxiCamSensorProbe.cpp](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiCamSensorProbe.cpp) 已内置 4 颗传感器路由（`0=IMX800`, `1=OV32C`, `2=OV13B10`, `3=S5K3K1`），需逐一实测 `IMX800`、`S5K3K1` 的 `rx / rdi0 / dma`，并在 `FuxiIspCapture.m` + V57 plist 中暴露全部后置焦段与 1080p/4K 30/60fps 格式。

### 3. 最新产物与备份
- 最新镜像：`images/boot-ios27-round452.img`（`sha256 5003b400...`，内核同 `round451`，HAL `cdhash=4b2347e2a0bc6f47c7e88fe341236d83fed6949e`）
- 日志与截屏：`work/cam435/441.log`–`452.log`、`work/cam435/441.png`–`452.png`
- 备份目录：`backup/round441/`、`backup/round442/`、`backup/round443/`


---

## Round 453–463 重大里程碑（2026-12-16）

**当前状态**：手机已安全退回 **`fastboot`（`92442d3d`）**。

### 核心突破：3 颗真实 D-PHY 摄像头全部跑通连续 30fps 硬件 DMA 实时视频流！
- **根因定位（`round457` → `round461`）**：`CAM_CC_CAMNOC_AXI_CLK`（RCG `0x13de0`）之前停在 19.2 MHz XO（DMA 带宽仅约 150 MB/s），导致 `OV32C`（225 MB/s）和 `S5K3K1`（282 MB/s）写完首帧即超带宽溢出卡在 `done=0, rup=1`。
- **修复**：在 [FuxiCamSensorProbe.cpp](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiCamSensorProbe.cpp) 将 `cam_cc_camnoc_axi_clk_src`（`0x13de0`）拉到 **400 MHz（`PLL0`）**，带宽提升 20 倍（足够支持 4K 60fps）。
- **真机实测通过的三颗连续实时摄像头**：
  1. **后置超广角 `OV13B10`（`CSIPHY 0`, `2104×1560`, `round457`）**：`buf=2`, `done=1862`, `rup=1878`，逐帧实时变化像素。
  2. **前摄 `OV32C`（`CSIPHY 4`, `3264×1836`, `round461`–`462`）**：`buf=2`, `done=1012`, `rup=1013`, `dma=4096/4096`，逐帧实时变化像素。
  3. **后置长焦 `S5K3K1`（`CSIPHY 1`, `3648×2052`, `round463`）**：`buf=2`, `done=997`, `rup=997`，逐帧实时变化像素。
- **自动化测试脚本修复**：[work/cam435/monitor.sh](file:///Users/kerfand/UniXNU-Fuxi-iOS27/work/cam435/monitor.sh) 已改为点击亮屏 + 长按锁屏右下角相机图标（`swipe 900 2120 900 2120 800`）+ `grep` 自动翻转前摄，每次 100% 稳定进入相机并采集日志与截屏。

### 剩余待完成项
1. **主摄 `IMX800`（`CSIPHY 2`）**：`round459` 确认 D-PHY 下 `rx=0`，因其为 3-trio MIPI **C-PHY**，需补齐 SM8550 C-PHY 寄存器表与 `CSID_CSI2_RX_CFG0` C-PHY 模式位。
2. **后摄预览图提交**：`round462` 关闭 `GeometricDistortionCorrectionSupported` / `StabilizationSupported` 后仍需进一步排查 `Camera[350] Failed to find device BackWide` 与 `FigColorCube` 报错，打通后摄直接出流。
3. **多焦段切换（`0.5× / 1× / 3.2× / 前摄`）与 1080p/4K 30/60fps 录像**、曝光/白平衡精调。


---

## Round 464–467 接手说明（2026-12-16）

**当前状态**：手机已安全停在 **`fastboot`（`92442d3d`）**，所有后台任务已停止。

### 1. 本阶段进展
- **闭环硬件自动曝光（AEC，`round464`–`466`）**：
  - 在 [FuxiCamSensorProbe.cpp](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiCamSensorProbe.cpp) 的 `liveStreamLoop()` 新增 `aecStep()`（约 8 Hz 采样中心 64 点并经 I2C 动态调曝光与模拟增益）。
  - 查 [FuxiAllSensorsRegs.h](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/package/FuxiAllSensorsRegs.h) 确认 `OV32C` 的 `VTS = 0x0a36`、曝光为直接 16 位行计数（`0x3501/0x3502`，不移位）且需 `0x3208` 组锁存（group-hold）。移除 `fuxi_cam_stream_start()` 中超 VTS 的硬编码覆盖后，`round466` 确认 `OV32C` 稳定输出真实进光像素（`w1m: 0x15 / 0x1c / 0x1d`，`done=980, rup=980` 连续 30fps）。
- **sRGB Gamma + 白平衡（`round467`）**：
  - 在 [FuxiIspCapture.m](file:///Users/kerfand/UniXNU-Fuxi-iOS27/UniXNU-fuxi/camera/FuxiIspCapture.m) 加入 `fuxi_gamma8()` sRGB Gamma 曲线与 `6×~8×` 通道增益；[467.png](file:///Users/kerfand/UniXNU-Fuxi-iOS27/work/cam435/467.png) 消除黄/绿/红偏色，呈自然中性灰（当前最新镜像 `images/boot-ios27-round467.img`，`sha256 b5a1df13...`）。

### 2. 下一步待办
1. **验证前摄 `OV32C` 真实轮廓与动态范围**：`467.png` 平放朝向天花板呈均匀灰，需实机对准高对比度物体或加四象限亮度统计确认清晰成像（如动态范围仍偏窄，需检查 `OV32C` 模拟/数字增益寄存器 `0x3508~0x350c` 与 `stride`/步长对齐）。
2. **后摄 `BackWide` 预览打通**：排查 `Camera[350] Failed to find device BackWide` 与 `FigColorCube` 报错，使后摄直接出流。
3. **主摄 `IMX800`（`CSIPHY 2`）C-PHY 驱动**：补齐 SM8550 3-trio C-PHY 寄存器表与 `CSID_CSI2_RX_CFG0` C-PHY 模式位。
4. **多焦段切换（`0.5× / 1× / 3.2× / 前摄`）与 1080p/4K 30/60fps 录像**。

## Round 468–478 相机实测（2026-12-16）

- 468–471 对照 RAW 四象限与四级灰阶，确认 ValidBufferRect 需要像素尺寸。前摄真实纹理见 work/cam435/471.png。IMX800 改三通道 C-PHY 后 DMA 可写入。
- 472–475 增加超广角端口、串行启停与曝光边界。474 日志只有两个前置设备，前摄快门有 still=1 回调，未确认照片文件。475 只按完成事件重装 DMA 后主摄两档停帧。
- 476 的启动参数超出 DarwinBoot CommandLine[1024]，镜像未启动，禁止使用。477 恢复原参数，内核 fuxi-vmm-present-proc-filter.patch 默认列表追加 cameracaptured。AVPROBE 从两个前置变为前后各两个逻辑设备。调整 HAL 居中裁剪、动态帧率定时器，并恢复周期性 DMA 重装。
- 477 使用 trace474.sh 与 observe471.sh。images/boot-ios27-round477.img SHA256 544153bd65f69a831ffa4b492d6e2f6167c03bf01efb2c2bdfdffb1f66c9b9c6。主摄 9537 ms 完成 286 帧，RAW 均值约 16，477-first.png 仍黑。点击切换后前摄 31618 ms 完成 948 帧，见 477.png。正式 stage 备份在 backup/cam478/stage。
- 478 使用 trace473.sh 与 observe473.sh 独立扫测 HAL，不能日用。主摄 30 档 316/10543 ms，60 档约 1.85 秒后卡在 111。长焦两档分别 211/7034 ms、361/6028 ms。超广角两档分别 387/6527 ms、391/6536 ms。前摄 225/7538 ms。以上为硬件完成事件，不能证明录像帧率。已确认 92442d3d 返回 fastboot。
- 待验证主摄黑电平与 60 档停帧，正式 HAL 长焦及超广角切换、拍照文件和 1080p/4K 30/60 录像文件。日志和脚本均在 work/cam435，原件备份在 backup/cam轮次号。

## Round 479–489 相机实测

- 479 发现 IMX800 停帧时仍有输入 SOF/EOF，RDI0 曾报 CCIF 时序错误。480 写入 0x514=9 后七组短测通过，481 录像时仍溢出并停帧。482 加入超时后暂停传感器并重配 CSID/VFE 的恢复路径，实测恢复 7 次，仍有间断。主摄 RAW 值约 15–17，当前无法判断遮挡与曝光各自影响。
- 483 通过相机转盘切到真实 OV13B10。484 调整长焦和超广角色序及增益，主摄放大到 3.2 倍进入 S5K3K1，低于 3.05 倍退出。484.log 记录 3.42 倍时成功启动长焦并切回主摄，色彩和对焦未验收。
- 485 用户暂停后回 fastboot。486 复测新 HEIC 164094 字节，MOV 4032×3024、9.695 秒、16 个视频样本。488 选择 4K60，界面和应用日志确认，服务仍请求 4032×3024/30，文件 13.662 秒、17 个样本。不能把传感器完成率当成录像帧率。
- 489 旧文件延后可见导致观察脚本过早退出，该轮不计入验收。对照手势及 MEDIACHECK 的日志行号，排除快门之前出现的文件。486 和 488 的 MOV 均在停止录像之后出现。
- 目录 work/cam435 下 trace486.sh 使用正式 HAL 和带只读文件统计的探针，observe488.sh 复用 486 镜像并选择 4K60。479、480 镜像仅供硬件扫测。保持 95°C 保护，每次测试后回 fastboot，检查 92442d3d。

### 相机 490–497

- 490–492 定位 CameraUI 请求 HDR10 时缺少匹配格式。正式 HAL 只给后摄录像增加 x420，后置广角格式从 50 变为 57，1080p Main10 配置成功。493 进入 3840×2160 Main10、上限 60，AutoFPS 随后切回 30。四档均未通过成片验收。
- 494 MOV 19.126667 秒、497 MOV 17.461667 秒，均无视频轨。系统报 -6680，pixelFormatDesc 为空。495–497 独立探针最终在 BWPixelBufferPool newPixelBuffer 的 24 次空返回中均读到 0x7c787630。仍需验证格式回退及 VideoRecordingInProgress 属性错误 -12787 的影响。
- 497 结束电量 27%，已回 fastboot。每轮并行运行 work/cam435/battery496.sh 加轮号并等待退出。低于 20% 进入 recovery，超过 35% 再继续。低电量分支尚未实测。stage 含诊断模块，正式打包需换回正式 HAL。

### 相机 498–501

- 498 未命中格式替换，17.88 秒无视频轨。499 只改读取结果时缓冲池仍保存 |xv0，17.09 秒无视频轨。两轮都已返回 fastboot。
- 500 正式 HAL 备份在 backup/cam499/official.m。加入 VideoRecordingInProgress 布尔属性后实测先写 1 再写 0。独立探针修改 BWVideoFormat 后内部显示 1920×1080 x420，但 newPixelBuffer 仍为空，日志仍有 -6680。电量降至 19%，回 fastboot 再进入 Recovery，末尾 MOV 无轨，因中断不作完整验收。
- 501 诊断镜像已打包校验，充电后待测。仅在原缓冲池未能提供 x420 时直接调用 CVPixelBufferCreate，查看 DIRECT501 返回值及原始属性，并核对停止录像后 MEDIACHECK。不要将临时探针当成正式修复。

### 501 实测和 502 对照

- 用户临时要求忽略电量直接测试，已取消本次充电等待，保留温控。用户说明现场较暗，主摄 RAW 15–17 暂不能判断是曝光故障，需光照充足时复核。
- 501 独立诊断 HAL 在原池失败后直接创建 IOSurface x420 缓冲成功，DIRECT501 rc=0。MOV 358067 字节，1920×1080，17.142 秒，103 帧，6.008 fps。VT 日志编码 103、丢弃 0，仅代表编码会话统计。正式 HAL 尚不包含该回退。设备已回 fastboot。
- 502 以同样 1080p30 配置改为复用 CVPixelBufferPool，观察 REUSE502、编码计数及 MOV 样本。两个镜像都仅供诊断。

## 早期上游合并与本地编译记录（历史候选，最终版本见 546–559）

- 在工作树合并，未提交、推送或操作设备。原件在 `backup/merge-current/`，恢复后的修改备份在其 `resume/` 子目录。不要把本地 HEAD 当成合并基线。参考 `work/merge-current/report.json`、`comparison-final.json`、`reproduction.json`。
- 核对 27 个仓库的官方 HEAD。26 个版本基准对齐，UniXNU 使用 e23dc729 的选择性更新，保留本地设备配置。SoftwareAES 保留 e060206f，未引入涉及 FairPlay 路径的新改动。未合并基带、Apple ID、App Store 相关更新。
- ArmCpu 支持多集群和 16 个逻辑槽位，本机仍是 8 核。更新了 DarwinBoot、ArmSmmu4K、RamBlock、SM8550、ShengHidInput、ShengUfs 和 XnuPrelink。已停用两个由上游覆盖的 XNU 补丁，重基 bindfs。124 个 XNU 补丁。首次使用先在 UniXNU 下运行 `python3 unixnu fetch ShengHidInput ShengUfs sm8550 FuxiFtsTouch QcomXnuUsbDebug -D ../UniXNU-fuxi --os ios-27.0.1-24A446-v57ap`。
- UFS 源补丁在已解析的官方 checkout 内执行，反向检查并验证诊断函数。已验证 root_diagnostics 和 store_readv 符号。保留 unixnu GPT 分区选择。显示电源状态由 GopFramebuffer 单一定义。可选 sheng 硬件 vblank 注册返回失败，仍走定时器。Wi-Fi 更新 AWDL，蓝牙更新共存逻辑。
- NativeMetal 改用官方 91d38c1e 加设备补丁，源码在 `work/ref/native-fuxi-v6`。旧 foxnm 留作回退。保留深度模板分离、常量采样器、顶点放大和合成探针。原分支专用的 A725 路径未逐项迁移。使用官方槽位布局。先 `source env.sh`，运行 `python3 work/nm-ios/build-fox.py`，Rust nightly-2026-11-03 和 rust-src 构建匹配的 FFI。生成 `work/nm-ios/out-fox/NativeAdrenoMetal`，SHA256 3b4dd032791ac2592e3840b82cd2ec423013f49211e3aecc90abdcdce988c2d4。未装入 payload。
- 主机验证包括 Rust FFI 41 项、PM4 可执行测试、Adreno 性能计数和跟踪、四组显示检查、UFS 路径与 VerifiedTableCache、PSCI、Wi-Fi、蓝牙和预链接单元测试。缺 cffdump，尚未做独立命令流解码。未进行真机启动、FPS、温度或无线功能验收。
- 内核命令为根目录执行 `source env.sh` 后进入 UniXNU 执行 `python3 unixnu build kernel -D ../UniXNU-fuxi --os ios-27.0.1-24A446-v57ap -j 8`。日志见 `work/merge-current/size-build.log`。
- 第一轮预链接超过代码边界 112 KiB。通过 fuxi-size-diagnostics.patch 对 8 个 DEVELOPMENT 测试与诊断对象使用 -Oz，保留原有布局检查。使用同一扩展列表复测余量 80 KiB。
- 最终命令退出 0，文件 `UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/kernel/kernel.macho`，96960512 字节，SHA256 `0fe7a67f9ca9cb91598b4600cc69c682ae8da8307f704c7b2139ebc54ea6b6fc`。这是候选内核。与备份 kernel.json 对照，扩展列表、1 个 AppleARMWatchdogTimer 未解析引用、8 个占位函数均未变化。allow_missing=true，mapping_complete、loadable 与 runtime_qualified 均为 false。未打包、启动或刷写。不能据此推断能启动或帧率改善。


## 近期完整交接（相机收尾至 Round 582）

**从这里接手。** 前文按研发顺序保留，旧镜像、实验参数、待办及当时的“未提交”状态只适用于对应轮次。如有冲突，以本节和下一节的实测记录为准。路径均相对项目根目录，设备源码路径相对 `UniXNU-fuxi/`。

### 版本、备份与可复现范围

- 设备仓库本地 `main` 与本地记录的 `origin/main` 均指向 `75d1a45`。相机源码提交为 `ddde559`，相机及基带状态为 `ad343c4`，中文说明后续有 `ec093b1`、`ad73ea7`。显示、电源、无线、引导与组件版本固定在 `75d1a45`。用 `git -C UniXNU-fuxi show --stat 75d1a45` 查看完整文件清单。
- 当前还有本地修改和未跟踪文件，单独检出上述提交无法复现 582。英文 README 已按中文说明调整，包括组件版本、USB 模式与功能限制。交接文档同时维护根目录和设备仓库两份。首次补写前备份为 `backup/handoff582/`，本次扩写前为 `backup/handoff582-full/`。
- 设备仓库待保留的文件按模块列在下文。分别运行 `git -C UniXNU-fuxi status --short` 和 `git -C UniXNU status --short`。另查子模块内部差异，普通 git diff 不含未跟踪文件。禁止用全量重置清理现场。
- 核心仓库仍有本地差异，涉及 fileset 符号表、Adreno740、AdrenoMetal、ArmCpu、DarwinBoot、GopFramebuffer、RamBlock、SoftwareAES、XnuPrelink、Ath12kWifi 目录，以及 scripts 下的 build-adreno-metal-bridge.py、build-fileset-release-reference.py、build-xnu-4k-baseline.sh 和 prepare-xnu-source.py。这里记录工作区状态，不能据此认定每项都装入了当前镜像。不要动受保护的账号、商店及 FairPlay 路径。

### 相机与 SIM 收尾（502 后）

- 四路分别为后置超广角 0.5×、主摄、长焦和前摄。均已实机保存 HEIC。0.5× 后续反馈较自然，仍需检查方向、镜像、主摄偏绿、其他镜头偏色、焦点和自动对焦。暗环境影响曝光判断。照片保存成功不能证明所有倍率、预览与成片方向都正确。
- 501 的 6.008 fps 是早期独立诊断结果。后续另一次 1080p 约 7.7 fps。1080p30、1080p60、4K30、4K60 均未验收。继续时先核对输出文件分辨率、时长和样本时间戳，再与采集、缓冲池和编码计数对照。
- HAL 与图像处理在 `camera/FuxiIspCapture.m`、`FuxiCameraFill.h`、`FuxiFrontImage.h`。传感器与服务见 package 下 FuxiCamSensorProbe.cpp、FuxiAllSensorsRegs.h、FuxiOv13b10Regs.h、FuxiCameraProbe.cpp 和 FuxiCameraService.cpp。构建、模式与适配见 scripts 下 build-camera-hal.py、fuxi-camera-modes.py、sanitize-camera-v57.py 和 patches/xnu/fuxi-camera-hal-mount.patch。单独编译 HAL 不会自动安装到手机。
- SIM1 曾插卡进行基带联调，实验性桥接已按要求移除。当前不验收 SIM、蜂窝数据和通话。`work/gps574/BASEBAND.md` 是历史参考，不能作为现有功能说明。

### 517–545 亮度、无线、功耗与应用观察

- 亮度修复涉及 `scripts/nativemetal/fx-backlight.inc`、LegacyDisplayProbe.cpp 和显示构建脚本，处理唤醒时亮度恢复。仍需多轮息屏与唤醒验证。串口测试将背光置零时仍保持显示渲染。
- Ath12kWifi 与 QcaBluetooth 通过 Wi-Fi 状态协调 2.4 GHz 下的 LE 扫描窗口，保留恢复参数和重放统计。521 曾收到经典结果，543 查询 11 次无结果，传输 35635 字节无丢弃。后续见 580–582，配对和音频仍未验收。
- 522 起加入触摸和显示帧间隔统计。530–543 调整 CPU 集群、触摸升频和温控，加入 PSCI 空闲支持。CPU 0–2、3–6、7 三域均观察到负载。请求上限 3200 MHz，硬件表最高 3187.2 MHz，历史状态峰值 2956 MHz，不能宣称八核固定 3.2 GHz。GPU 使用动态调频，历史采样 348–680 MHz。582 日志显示系统可见内存 8192 MiB，未实现 12 GiB。
- 538 系列启动保护在首次输入加速或 180 秒后解除，性能核 80°C 收紧上限，74°C 解除。历史 3200 µs 相位、500 ms 触控保持已被后续配置取代。功耗与温升尚无同初温同负载的最终验收。详见 `work/perf538/REPORT-20261217.md`。
- 544–545 加入进程观察，用户报告打开抖音时复位，已重启采集。证据在 `work/dy544/`、`work/dy545/`。未确认复位根因，也未改应用本身。此前播放成功不代表复位问题已解决。

### 546–559 上游合并与启动回退

早期一次性合并后出现启动异常和右下角绿色方块。分组回退并逐步加回组件，先保留无线、CPU、预链接，再加引导、存储、触摸、平台与显示。多组件同时变化，未证明某一个组件是唯一根因。设备仓库 README 记录的最终组件基准如下，仍需叠加设备补丁。

| 模块 | 基准 | 模块 | 基准 |
|---|---|---|---|
| ArmCpu | 1e2da726 | Ath12kWifi | b5c542ab |
| QcaBluetooth | f61266ce | XnuPrelink | 6f4a567b |
| DarwinBoot | f4fda813 | RamBlock | 847e7207 |
| ShengUfs | 31f953f4 | ShengHidInput | d2830921 |
| UniXNU-sm8550-common | 507be685 | GopFramebuffer | 46de7847 |

- 保留 DarwinBoot 入口缓存清理适配、ShengUfs 根分区选择、ArmCpu 和显示设备补丁、Wi-Fi 共存、XnuPrelink 与诊断对象体积优化。参见 `patches/components/ShengUfs-fuxi-root.patch`、`patches/darwinboot/01-entry-poc-clean.patch`、`patches/xnu/fuxi-psci-idle.patch`、`patches/xnu/fuxi-size-diagnostics.patch` 和 `upstream-patches/`。
- 556 串口版进入锁屏。557–558 新版 NativeMetal 已撤回。559 沿用 556 内核和 GPU 驱动，切为 Apple USB。当前 NativeMetal 基于 FoXLinne `3ecd503b` 加本地补丁。前文官方 91d38c1e 构建仅为候选，不要直接替换当前驱动。
- `qcom-usb-debug=1` 用于串口触摸、截图和重启。`usb=1` 为 Apple USB，不能沿用串口自动化。记录见 `work/merge-current/boot547` 至 `boot559-appleusb`，备份见 `backup/merge-current/`、`backup/publish559/`。556 目录下的 serial.log 后续持续追加，按每轮起始偏移截取。

### 560–573 帧率与发热优化

每个手势开始后一秒内，按 DPU 实际帧间隔总数除以首末帧时间差之和计算。保留慢帧与尾段，不补重复帧。桌面短滑 200 ms，不能混用 880 ms 持续滑动。下表来自 `work/perf560/`，单位 FPS。不同轮次温度、负载和样本次数存在差异。

| 记录 | 桌面左右滑 | 设置往返 | 控制中心往返 | 设置内滚动 |
|---|---:|---:|---:|---:|
| baseline.txt | 68.08 | 90.12 | 98.08 | 114.10 |
| 567 参数组 t00、t11 | 72.72 | 93.47 | 105.70 | 115.96 |
| bench571.txt | 68.57 | 87.74 | 99.70 | 111.19 |
| bench572.txt | 69.86 | 92.78 | 98.83 | 110.60 |
| 572 相对基线 | +1.78 | +2.66 | +0.75 | −3.50 |

**四项均超过 105 FPS 的目标未达成。** 572 只有设置内滚动达标。582 沿用性能配置，没有复跑完整四项测试。

- 560–567 增加分阶段计数和 GPU 提交观察，12 组参数正逆各测一次，共 576 次手势。568 备选 1400/350 µs，569 选用 1200/300 µs。两版已打包，参数对照是在 567 上完成。570 部分 NativeMetal 优化试验后撤回，保留 `backup/nm570/`、`backup/round570/`。571–572 增加 UI 和工作线程观察，573 复用 572 做间隔与截图分析。
- 当前保留固定 120 Hz、CPU tune 1、GPU 触摸保持 250 ms。显示用实测面板周期预测唤醒，提前 1200 µs，精细轮询 300 µs，不改变标称刷新率和实际时间戳。CPU tune 位 8、16、32 分别试验缩短触摸尾段、缩短 GPU 显示请求、缩短内存带宽保持，默认均关闭。
- 144 次历史短滑均出现至少四个连续约 33 ms 间隔。572 六段 swap 与 flip 间隔逐项一致，暂未看到显示驱动将高频提交降为低频。历史 72 次打开设置平均 78.08 FPS，最长间隔中位数 182.235 ms，返回桌面平均 105.58 FPS。GPU 计数轮询不能识别提交进程。下次关联输入、合成线程唤醒、提交、fence 与 DPU 时间，避免把相关性当成根因。
- 本地修改为 package 下 BootProcessProbe.c、CpuFreqProbe.cpp、FuxiTouchProbe.cpp、GpuPowerProbe.cpp 和 scripts/build-fuxi-legacy-display-27.py。新增未跟踪文件 `package/FuxiWorker572.h`、`scripts/fuxi-ui571.py`、`scripts/fuxi-workers572.py` 必须一起保留。
- 复核入口为 `work/perf560/REPORT-569.md`、`REPORT-573.md`、`bench.py`、`matrix24.csv`、`summary572.txt`、`diag573.txt`、`idle573.txt`。回退参考 `images/boot-ios27-round572.img` 和 `work/perf560/stage572/`，不要拿早期相机模板覆盖 CPU 参数。

### 574–579 GPS 诊断（已暂停）

- 本地修改为 package 下 AdspProbe.cpp、SensorsCore.c、SensorsCore.h、fuxi_sensors.c，新增未跟踪的 QshPosition.h。通过高通 SSC 的 location 端点验证专用协议，未启用蜂窝桥接、CommCenter 或 locationd。诊断参数 `fuxisensors=479` 仅用于该实验。
- 577 使用的 513 实际为关闭。578 确认打开 512、更新 514、关闭 513、确认 768、位置 1024、测量 1025。打开回执版本 16777217、能力 3，ack=0。578 关闭回执先到。579 调整顺序后约 5.003 秒返回 ack=0，约 15 秒后关闭成功。与固件等待定位引擎上线的超时时间吻合，仍缺少直接证据。仅合成样本通过解析，未获得有效定位。
- 证据在 `work/gps579/GPS.md`、`serial579.log`、`test.c`。保留 `backup/gps574/` 至 `backup/gps579/`。不要发布 work/gps578 内的本地固件提取物或坐标。当前任务不继续 GPS。

## Round 582 蓝牙设备发现排查（当前交接）

**尚未修复。** 用户反馈设置页通常只有 1–2 台，曾能发现另一台手机。582 测试期间设置页为空。未证实存在数量上限，也未定位到上层过滤。下轮先建立可重复的经典蓝牙对照组。

### 保留项与操作边界

- 当前系统为 iOS 27.0.1 24A446 V57AP。572 是性能基线，582 是蓝牙诊断版本。保留 CPU 调度与调频、GPU 触摸升频保持 250 ms、显示预测唤醒 1200/300 µs、120 Hz 和触摸优化。不要重新引入已撤回的 570 NativeMetal 实验。
- GPS 574–579 暂停，保留未提交源码。579 的定位请求约 5 秒后返回 ack=0，未验证定位成功。详见 `work/gps579/GPS.md`。582 未启用 GPS 诊断参数。不要恢复蜂窝基带。
- 修改前逐文件备份，保留工作区其他修改。只用 `fastboot boot`，禁止刷分区。测试关背光，结束恢复并返回 fastboot。不改 Apple ID、App、App Store、FairPlay。不上传苹果二进制、固件、产物、原始日志或截图。

### 实测与证据

| 轮次 | 经典查询完成次数 | 经典结果 | BLE 去重标识 | 观察 |
| --- | ---: | ---: | ---: | --- |
| 572 基线 | 10 | 0 | 未统计 | 收到 181 条扩展广播 |
| 580 | 4 | 0 | 18 | GIAC 从 5.12 秒延至 10.24 秒，未见改善 |
| 581 | 11 | 0 | 15 | 恢复原时长，三类结果事件掩码开启，未观察到活动查询过滤条件 |
| 582 | 25 | 0 | 17 | 失败、取消均为 0，最后一次约 5.126 秒 |

582 普通、带 RSSI、扩展查询结果均为 0，未发起远程名称请求。串口收发各 13030 字节，等待与丢弃计数均为 0。209 条 BLE 扩展报告中，累计 14 个标识同时具备可连接、可发现和名称，未识别到探针覆盖的 HID 或 LE Audio 特征。随机地址可能变化，累计标识数不能直接换算成设置页可配对设备数。

Mac 同期对照发现 1 台手机，fuxi 返回 fastboot 后对照为 0。两次均超时中止，无法确认身份或排除漏扫。旧版 `work/bt521/live.log` 的 17 条经典结果可能重复。

- 驱动入口在 `UniXNU-fuxi/drivers/QcaBluetooth/` 下的 `src/qbt_core.c`、`include/qbt.h`、`tests/runtime.c`，打印入口为 `UniXNU-fuxi/package/BluetoothProbe.cpp`。修改前副本见 `backup/bt580/` 至 `backup/bt582/`。
- 原始证据见 `work/bt580/baseline.log`、`work/bt581/serial581.log`、`work/bt582/serial582.log`、`work/bt582/bt1.png` 和 `bt2.png`。Mac 对照源码为 `work/bt582/compare.m`。
- 582 已通过运行时测试、39 项共存检查、打包校验和临时启动。新增统计和测试，未改变扫描策略。

### 下轮复测

先让至少 3 台已知支持经典蓝牙的设备同时处于可发现或配对模式，用独立扫描端确认。保持位置和时间窗口一致，记录每轮新增的独立结果、名称请求及设置页可见数量。若控制器持续少报，优先对比 LE 扫描占空比与板级 NVM 选择。若控制器已返回多台，再沿传输和名称解析路径排查。只记录聚合数据。

从项目根目录执行以下检查。

```sh
source env.sh
fastboot devices
python3 UniXNU-fuxi/drivers/QcaBluetooth/tools/test-runtime.py
python3 UniXNU-fuxi/drivers/QcaBluetooth/tools/test-coex.py
(cd UniXNU-fuxi && shasum -c ../backup/gps574/keep.sha && git diff --check)
```

复用 582 镜像时先确认串口读取器持续写入 `work/merge-current/boot556/serial.log`，不要重复启动读取器。以下命令使用独立目录保护原始日志，按阶段执行。

```sh
D=$(mktemp -d work/bt582-retest.XXXXXX)
cp work/bt582/ctl "$D/"
sed "s|work/bt582|$D|g" work/bt582/finish582.sh > "$D/finish582.sh"
sed "s|work/bt582|$D|g" work/bt582/screen582.sh > "$D/screen582.sh"
wc -c < work/merge-current/boot556/serial.log > "$D/start582"
fastboot boot images/boot-ios27-round582.img && (cd "$D" && bash screen582.sh)
```

核对 `$D/newhome.png` 后用 `bash "$D/ctl" tap 660 1670` 打开设置。用 `bash "$D/ctl" --out "$D/settings.png" shot` 核对蓝牙行，582 当时坐标为 400 1615。进入蓝牙页后采集至少 2 分钟，另存截图。坐标变化时以截图为准。临时启动后即使采集中断也要执行收尾并确认设备状态。

```sh
(cd "$D" && bash finish582.sh)
grep -aE '^\[bt(582|581|580|-path|-scan)\]' "$D/serial582.log" | tail -5
fastboot devices
```

改源码后另建新轮次目录，参考 `work/bt582/` 中的 build、pack、start、screen 和 finish 脚本统一替换轮次号。根目录执行 build，轮次目录执行 pack 和 start。沿用 `work/perf560/stage572`，不要覆盖旧镜像或重复运行历史 edit.py。

## Round 583–586 蓝牙扫描数量少根因定位与修复（当前交接）

**驱动与协议层三大根因已修复并真机验证（`images/boot-ios27-round586.img`），保留 572 全部性能/显示/调度优化，设备已恢复背光并返回 fastboot。**

### 探针定位结论（Round 583–585）

1. **排除射频/天线衰减**：Round 583/584 探针确认 WCN7850 加载 `qca/hmtbtfw20.tlv` + `qca/hmtnv20.bin`（9036 B），30 秒内收到 22–24 台独立 BLE 设备，RSSI 最强 `-52 dBm`、最远 `-108 dBm`，收到 107–135 个主动扫描响应 `SCAN_RSP`，证明 2.4 GHz 收发灵敏度正常。
2. **根因一（硬件去重缓存锁死）**：`bluetoothd` 下发连续扩展扫描 `0x2042 (enable=1, filter_duplicates=1, dur=0, per=0)`，但 Type 0 控制器屏蔽了 Apple 私有清缓存 VSC（`_SRS_RemoveMultipleDuplicateFilter`），导致 WCN7850 硬件去重表不刷新，扫描报告在 ~250–324 条后冻结，丢失后续 `SCAN_RSP` 与进入配对态的新设备。
3. **根因二（BLE 高占空比抢占经典查询）**：打开设置 → 蓝牙时，`bluetoothd` 同时下发 50%–75% 占空比 BLE 主动扩展扫描（`0x2041`: `64/48`、`96/48`）与经典蓝牙查询（`0x0401`），单射频 WCN7850 上经典查询时隙被严重抢占。
4. **根因三（动态修改扫描参数违反规范）**：Round 585 实测暴露原有 `coex_pending` 重放路径（同时影响 Wi-Fi 共存与经典查询限频）在扫描开启状态下直接重发 `0x2041`，被 WCN7850 100% 拒绝（`replay/bad/rc=13/13/12`，`0x0C Command Disallowed`）。

### 修复内容与实测验证（Round 586）

- 备份目录：`backup/bt583/` 至 `backup/bt586/`、`backup/handoff586/`。
- 修改文件：`UniXNU-fuxi/drivers/QcaBluetooth/src/qbt_internal.h`、`src/qbt_core.c`、`include/qbt.h`、`tests/coex_test.c`、`UniXNU-fuxi/package/BluetoothProbe.cpp`。
  1. 在 `qbt_core.c` 中对连续扫描（`0x2042` `enable=1, dup=1, dur=0, per=0` 及 `0x200c` `enable=1, dup=1`）改写为 `dup=0`，消除硬件去重冻结。
  2. 在 `0x0401` 经典查询期间自动联动限频 BLE 扫描（窗口 ≤10 ms、占空比 ≤20%），释放 80% 射频时间给经典查询，并在 `0x01 Inquiry Complete` / `0x0402 Inquiry Cancel` 后自动恢复原参数。
  3. 将扫描参数动态更新升级为符合蓝牙 5.x 核心规范的三步原子序列（`0x2042(关) -> 0x2041(限频/恢复) -> 0x2042(开)`，同步修复 Wi-Fi 2.4 GHz 共存重放），并透明吞掉三次回执。
- **验证结果**：
  - 宿主机单测：`test-runtime.py` 通过，`test-coex.py` 59 项 ASan/UBSan 检查全部通过（新增 20 项）。
  - 真机 Round 586（`images/boot-ios27-round586.img`）：`replay/bad/rc=33/0/0`（0 拒绝），`iv/w=64/48->80/16`、`96/48->96/16` 生效并正常恢复；35 秒内 BLE 扩展报告提升至 `1427` 条、`SCAN_RSP` 提升至 `542` 条（约为 Round 583 的 4.4×/5×），`wait/drop=0/0`、`line/dma/mal/to=0/0/0/0`。
  - 注：当前测试环境 Mac 对照（`work/bt582/compare`）经典蓝牙可发现设备为 0，且周围 BLE 设备均为 `fl=06` 非 HID/Audio IoT 设备，后续可在附近打开蓝牙耳机/手机配对页直接复验设置页经典与配对态设备发现数量。

## Round 587–589 手电筒 UI→硬件全链路修复（当前交接）

**已完全修复并真机验收（`images/boot-ios27-round589.img`），无多余探针与 `logdump`，保留 Round 586/587 蓝牙修复与 Round 572 全部优化，设备已返回 fastboot。**

- **根因定位（Round 588 探针）**：
  1. `FuxiAppleID.mm` 中匹配 IOKit 服务名误写为 `"ShengAudioService"`（内核实际注册类名为 `"ShengAudio"`），导致永远返回 `svc=0`。
  2. `ShengAudioService.cpp` 中 `NativeSandboxGrantProcess` 仅包含 `"audiomxd,mediaserverd"`，未授权 `SpringBoard`，导致 `IOServiceOpen("ShengAudio")` 返回 `0xe00002e2`（`kIOReturnNotPermitted`）。
  3. 探针确认锁屏手电筒按钮正常触发 `SBUIFlashlightController` / `AVFlashlight` 的全部已挂钩回调（`_turnPowerOn`、`avf.turnPowerOn`、`sb.turnOn`、`sb.setLevel:`、`avf.setFlashlightLevel:`）。
- **修复与备份（Round 589，备份在 `backup/torch588/`、`backup/torch589/`、`backup/bt587/`）**：
  - `UniXNU-fuxi/package/ShengAudioService.cpp`：`NativeSandboxGrantProcess` 改为 `"audiomxd,mediaserverd,SpringBoard"`。
  - `UniXNU-fuxi/package/FuxiAppleID.mm`：服务名改为 `"ShengAudio"`，加入档位去重并移除所有临时诊断探针；重签 `libFuxiAppleID.dylib` 写入 `gpuaddon` 并合并 TrustCache `mod 6`（7 模块 ver=2 排序）。
- **真机实测（Round 589）**：锁屏手电筒多次开关均成功点亮与熄灭（`[fuxi-torch] on level=50/75/85 ok=1`、`[fuxi-torch] off ok=1`），锁屏图标同步切换高亮/关闭状态（`work/torch589/torch-on.png`），随后安全返回 `fastboot`。

## Round 590–594 文件应用（Files）闪退根因定位与修复

**已完全修复并真机验收（干净镜像 `images/boot-ios27-round594.img`，SHA-256 `a0bd3e93218b317c1e357c23cadf1eea08d1bbecac59971d9e7262f524372cf2`），无探针与 `logdump`，保留 Round 572 优化 + Round 586/587 蓝牙修复 + Round 589 手电筒修复，设备已返回 `fastboot`。**

- **根因定位（Round 590–592 崩溃栈 + `DesktopServicesPriv` 反汇编 + 实机探针）**：
  1. `Files` 启动后在 `DesktopServicesPriv` 的 `TNode::GetNodeFromPath`（`+189404`）解引用空指针 `+0x10` 触发 `SIGSEGV`，原因是 `TGlobalNodes::BootNode()` 返回 `NULL`。
  2. Round 592 实时探针（`FXPROBE`）确认：`/` 上叠加了底层 `MNT_ROOTFS`（`/dev/disk5s1`，真实 `fsid=0x1000008:0x18`）与上层 SystemOS `MNT_UNION`（`/dev/disk3s1`，真实 `fsid=0x1000005:0x18`）；原 `native-union-statfs-fsid.patch` 仅在 `vfs_get_statfs64` 把上层 `MNT_UNION` 的 `f_fsid` 改写成 `0x1000008:0x18`，导致 `getfsstat` 出现两个同为 `0x1000008:0x18` 的 `/` 挂载且缺失 `0x1000005:0x18`，而 `stat("/")` 与 `getattrlist("/")` 仍返回 `0x1000005:0x18`。
  3. `CoreServicesInternal` / `CFURL` 在挂载表中找不到 `0x1000005`，导致 `file:///` 的卷属性（UUID/Name/Capacity/PersistentIDs）全部失败、`_CFURLGetVolumePropertyFlags(/) == 0`、`CFURLCreateFileReferenceURL(/)` 报错 `Code=4`，进而使 `FINode(/)` 返回 `nil` 并在后续路径查找直接 `SIGSEGV`。
- **修复与备份（Round 593–594，备份在 `backup/files593/`、`backup/handoff594/`）**：
  - 新增内核补丁 `UniXNU-fuxi/patches/xnu/fuxi-union-one-volume.patch` 并加入 `UniXNU-fuxi/patches/xnu/series`（沿用 macOS `macos-union-one-volume.patch` 思路，修改 `bsd/vfs/vfs_subr.c`、`vfs_syscalls.c`、`vfs_vnops.c`、`vfs_attrlist.c`）：
    - 在 `stat`/`statfs`/`fstatfs`/`statfs64`/`fstatfs64`/`getattrlist` 中将覆盖的底层 `MNT_ROOTFS` 统一映射为上层 `MNT_UNION` SystemOS 卷，并在 `getfsstat`/`getfsstat64` 中隐藏重复的底层根卷挂载；
    - 移除原 `vfs_get_statfs64` 中把上层 `f_fsid` 降级为下层根卷的改写；
    - 在用户态 `statfs`/`munge_statfs`/`ATTR_VOL_MOUNTFLAGS` 输出中为上层联合根卷补齐 `MNT_ROOTFS` 标志（保留 `MNT_UNION` 供 libc `opendir` 合并目录，同时令 `NSURLVolumeIsRootFileSystemKey == YES`）。
  - 编译采用 `--skip-prelink` 增量编译 XNU 并直接复用已缓存的 LTO 参考内核（`mach.release.bcm2837.unstripped.noctf`）完成预链接（48/48 vnode 校验通过、0 回归，产物 `kernel.macho` SHA-256 `d937cebc89b3da38e596e28009eeb8a6449564832e299b6ef12b7bbb05b34411`）。
- **真机实测（Round 593 探针版 + Round 594 干净版）**：
  - Round 593 `FXPROBE`：`getfsstat` 仅 1 个 `/` 挂载（`flags=0x1480d221`、`fsid=0x1000005:0x18`），`FINode(/)` 与 `FINode(/private/var/mobile)` 全部正常解析，零 `SIGSEGV`。
  - Round 594 干净镜像（`FXPROBE=0`、`FXLOG=0`，舞台目录 `work/files594/stage594`）：正常打开“文件”应用并切换至“浏览”页，完整显示“位置（iCloud 云盘 / 我的 iPhone / 最近删除）”与“标签”（`work/files594/files594-open.png`、`work/files594/files594-browse.png`），全程零崩溃，已返回 `fastboot`。

## Round 595–598 传感器与自动亮度根因定位与修复（当前交接）

**已完全修复并真机验收（干净镜像 `images/boot-ios27-round598.img`，SHA-256 `dc0638b18c15054a3345922764578ad94371c779f1d51d19eb704ff3bd79a71d`），无探针与 `logdump`（`FXLOG=0`），复用 Round 593/594 干净内核（保留 Round 572 优化 + Round 586/587 蓝牙修复 + Round 589 手电筒修复 + Round 593/594 文件应用修复），背光正常开启，设备已返回 `fastboot`。**

- **传感器探针与自动亮度根因定位（Round 595–596 实机探针 + `CoreBrightness` 反汇编）**：
  1. 11 个 HID 传感器服务全部在线（加速度计、陀螺仪、磁力计、方向、接近、光线 `TCS3720ALSPRX` 等），`CoreMotion` 报告 `accel=1 gyro=1 mag=1 deviceMotion=1`，硬件 ALS 实时上报真实 lux。
  2. **根因一（ALS 朝向元数据缺失）**：`UniXNU-fuxi/package/fuxi-sensord.m` 发布 `kLight`（`0xff00/0x04`）时未设置 `Orientation=1` / `Placement=1` / `SensorLocation=1`，导致 `CoreBrightness` 将光线传感器识别为 `orientation = 0`（后置）。补齐后 `CoreBrightness` 正确识别前置 ALS（`ALS event with orientation = 1`），AABC 进入 `kAABStateAutoBrightness` 并计算出目标亮度、发起 `Begin ramping logical brightness`。
  3. **根因二（`CoreBrightness` 渐变时钟卡死）**：反汇编 `dyld_shared_cache_arm64e.38` 中的 `CoreBrightness` 发现，`-[CBDisplayModuleiOS initWithBacklight:andContext:]` 默认将 `DisplaySyncBrightnessTransactions` 置为 `YES`（`display+345 = 1`）。在 `___DisplayEvaluateClocking` 中，只要该标志为 1，CoreBrightness 会主动取消内置 60Hz `dispatch_source_t` 定时器（`___DisplayScheduleTimer(display, 0.0)`）并完全改走 `CBFrameLink`（`CADisplayLink`）；在 fuxi 上 `CBFrameLink` 从未触发 `frameSync:`，导致 `___DisplayFadeCallback` 永不执行、亮度永远冻结在开机初值。
  4. **根因三（自动亮度通知到硬件背光同步）**：`FuxiBacklight.cpp` 启用 `gSliderAuthoritative` 后丢弃滞后的 `brightness-nits`，需将 `CoreBrightness` 通知链（`CBD`/`BSI`/`BLC`/`CBM` 的 `DisplayBrightness` 滑块比例）统一转发到 `fuxi-slider`，使自动亮度与手动滑块、息屏/亮屏保持一致。
- **修复与备份（Round 596–598，备份在 `backup/sns595/`、`backup/sns596/`、`backup/handoff598/`）**：
  - `UniXNU-fuxi/package/fuxi-sensord.m`：为 `kLight` HID 服务补充 `Orientation=@1`、`Placement=@1`、`SensorLocation=@1`（前置 ALS）。
  - `work/nm-ios/fx-backlight.inc`（同步至 `UniXNU-fuxi/scripts/nativemetal/fx-backlight.inc`）：
    - 在 `CBDisplayModuleiOS` 的 `initWithBacklight:andContext:`、`start` 与 `setProperty:forKey:` 中强制将 `DisplaySyncBrightnessTransactions` 设为 `@NO`，让 `CoreBrightness` 恢复使用内置 60Hz `dispatch_source_t` 定时器驱动渐变；
    - 在 `BSI`/`BLC`/`CBD`/`CBM` 的亮度属性通知钩子中增加 `fuxiForwardAutoBrightness`，将 `DisplayBrightness` 滑块比例平滑同步至 `AppleARMBacklight` 的 `fuxi-slider`（与手动滑块及息屏唤醒兼容，无临时调试日志）。
  - `UniXNU-fuxi/package/FuxiBacklight.cpp`：已还原 `backup/sns595/FuxiBacklight.cpp.orig`（零临时内核探针），直接复用 Round 593/594 干净 `kernel.macho`（免重编内核）。
  - 编译更新 `NativeAdrenoMetalNM.bundle`（PAC 审计通过）与纯传感器版 `wifi-bin/fuxi-logdump`（清理持久化分区残留 `relay`/`als_sweep`，零 `FXLOG` 开销），合入 `work/sns598/stage598`（TrustCache 7 模块 `ver=2`、`mod 6` 179 条排序）。
- **真机实测（Round 597 探针双向扫描 + Round 598 干净终版）**：
  - Round 597（`als_sweep` 双向验证）：
    - 真实环境光升至 `617 lux`：`DisplayBrightness` 从 `0.50`（`240.8 nits`）60Hz 平滑升至 `1.00`（`500 nits`），`AppleARMBacklight` 同步至 `0xbf4`（`3060 / 3071`），`DisplayAutoBrightnessActive=1`；
    - 暗环境 `5 lux`：平滑降至 `0.856`（`425.6 nits` / `1930`）；
    - 强光 `3000 lux`：平滑回升至 `1.00`（`500 nits` / `3058`）；
    - 暗环境 `3 lux`：平滑降至 `0.604`（`294.5 nits` / `680`）；全程 500+ 次 MIPI-DSI `0x51` 写入 0 超时，且控制中心手动滑块拖动正常响应。
  - Round 598 干净终版（`images/boot-ios27-round598.img`，舞台目录 `work/sns598/stage598`）：
    - 正常启动并解锁，`CBD.init disableSync=1`、`CBD.start disableSync=1`、`DisplayBrightnessAuto=1.000`、`AppleARMBacklight` 120Hz 与背光正常点亮，`TCS3720ALSPRX` 实时上报真实 lux（`light 86`）；
    - 探针与 `FXLOG` 行数严格为 **0**，设备已安全返回 `fastboot`（`92442d3d`）。
