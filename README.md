# Clash Verge · HarmonyOS

在 HarmonyOS 手机上使用 Clash Verge：导入机场订阅，选择节点，让手机流量走代理。

本仓库是 [Clash Verge Rev](https://github.com/clash-verge-rev/clash-verge-rev) 的鸿蒙原生移植版。内核为 mihomo，界面沿用桌面版 Verge，在 HarmonyOS 7（API 26）手机上以原生方式运行。

**当前版本：0.4.0**（versionCode 1000005）· 包名 `io.github.clashverge.ai` · HarmonyOS 7 / API 26 · arm64-v8a

> 变更历史、移植过程与验证记录见 [CHANGELOG.md](CHANGELOG.md)。

## 界面预览

| 首页 | 代理 | 订阅 |
|---|---|---|
| ![首页](release/screenshots/shot-1-home.png) | ![代理](release/screenshots/shot-2-proxies.png) | ![订阅](release/screenshots/shot-3-profiles.png) |

| 设置 | 规则 |
|---|---|
| ![设置](release/screenshots/shot-4-settings.png) | ![规则](release/screenshots/shot-5-rules.png) |

## 功能

- **订阅导入**：粘贴订阅链接即可，支持 Clash / mihomo 格式（YAML）。导入后自动生效，无需二次点击。
- **订阅更新**：一键重新拉取，保留原有节点选择。
- **节点与策略组**：支持 `select` / `url-test` / `fallback` / `load-balance` 等策略组，可手动切换节点、查看延迟。
- **规则分流**：完整兼容 mihomo 规则（`DOMAIN-SUFFIX` / `GEOIP` / `RULE-SET` 等），按订阅配置自动分流。
- **两种接管方式**：
  - **虚拟网卡（TUN）**：全局接管手机流量，覆盖所有 App，无需逐个设置。
  - **系统代理**：仅接管遵循系统代理设置的应用，开销更小。
- **延迟测试**：单个节点或整组批量测速。
- **多配置管理**：保存多个订阅，随时切换。

## 安装

### 系统要求

| 项 | 要求 |
|---|---|
| 系统 | HarmonyOS 7.0 及以上 |
| API | 26 |
| 架构 | arm64-v8a |

### 安装包

| 文件 | 用途 | 说明 |
|---|---|---|
| `clash-verge-ai-0.4.0-release-signed.app` | **应用市场提审** | 发布签名，`app_gallery` 分发；内层 HAP 已签名（缺签名块会被 993 拒收） |
| `clash-verge-ai-0.4.0-release-signed.hap` | 发布签名 HAP | 与上者同源，便于自助分发 |
| `test/clash-verge-ai-0.4.0-test-signed.hap` | 真机安装（调试） | 调试签名，设备需在 profile 白名单内 |
| `clash-verge-ai-0.4.0-unsigned.hap` | 模拟器 | 未签名，仅模拟器可直接安装 |

测试包（debug 签名）单独放在 `release/test/` 子目录，避免与提审包混淆——AGC 按签名类型判定，debug 包会被《审核指南》第 3.5 项驳回。校验和见 `release/SHA256SUMS.txt`。

安装命令（需已安装 DevEco Studio 的 `hdc` 工具）：

```bash
hdc install -r release/test/clash-verge-ai-0.4.0-test-signed.hap
```

也可以在 DevEco Studio 中打开 `app/` 目录，直接 `Run` 到手机。

### 首次启动

首次打开会请求**创建 VPN 连接**的授权，这是虚拟网卡模式的必要权限，请点「允许」。若拒绝，仍可使用系统代理模式。

## 使用

### 导入订阅

1. 打开应用，进入 **订阅** 页。
2. 在顶部输入框粘贴订阅链接。
3. 点 **导入**。

导入成功后，该订阅会自动设为当前配置，并自动启动内核。回到首页即可看到节点与延迟。

> 首次导入如果提示网络失败，请检查链接是否完整（含 `?token=` 部分），以及手机网络是否正常。

### 切换节点

进入 **代理** 页：

- 顶部的策略组（如「自动选择」「国外媒体」）决定分流走向；
- 点组内节点即可切换，右侧显示该节点延迟；
- 点右上角闪电图标可批量测速。

### 开启代理

回到首页，打开 **虚拟网卡模式**（推荐，全局生效）或 **系统代理**。

开启虚拟网卡后，手机状态栏会出现 VPN 图标，表示流量已被接管。

### 切换模式

首页顶部可在 **规则 / 全局 / 直连** 之间切换，选择会持久化保存：订阅自带的 `mode` 不会覆盖你的选择，重启应用后依然生效。

全局模式下所有流量都走 `GLOBAL` 策略组；应用会在该组当前指向 `DIRECT`/`REJECT` 时自动改选一个可用节点，避免"显示已连接却全部直连"。

### 更新订阅

在 **订阅** 页点对应配置的刷新按钮即可重新拉取。更新不会改变你已选的节点。

## 常见问题

**Q：导入订阅时提示「response is HTML」？**

订阅链接返回了网页而不是配置，通常是链接过期或 token 错误。请在机场面板重新复制订阅链接。

**Q：显示已连接，但应用无法上网？**

依次检查：节点本身是否可用（测一下延迟）→ 策略组是否选中了可用节点 → 订阅是否已过期。可先在 **代理** 页切到「自动选择」组再试。

**Q：开了虚拟网卡，部分 App 仍不走代理？**

部分应用有独立的网络策略，或使用了 QUIC / HTTP3。可在订阅配置里确认对应规则，或改用全局模式测试。

**Q：订阅更新后节点变少了？**

以服务端返回为准。若机场调整了套餐或节点，客户端只能同步到服务端下发的内容。

**Q：换手机后需要重新导入吗？**

需要。配置保存在应用私有目录，不随账号同步。重新导入订阅即可。

## 从源码构建

前置：DevEco Studio 26.0.0.851（含 SDK API 26 / NDK / hvigor 6.26.8），Rust 工具链，Go 工具链（交叉编译内核用）。

```bash
scripts/build-core.sh            # 编译 mihomo 内核（进程内 c-shared）→ out/
scripts/build-web.sh             # 构建 Verge 前端 → rawfile/ui/
scripts/build-hap.sh             # 打包 → entry-default-unsigned.hap
python3 scripts/gen_icons.py app # 生成分层应用图标（1024×1024 前景/背景）
```

`PackageHap` 需要 Java。若系统未装 JDK，用 DevEco 自带的：

```bash
export JAVA_HOME=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home
```

### 签名

真机安装需要签名。包名为 `io.github.clashverge.ai`，调试 profile 的设备列表必须包含目标手机 UDID。

在 DevEco Studio 中：`File → Project Structure → Signing Configs`，导入证书与 profile 后即可签名构建。签名材料放在 `sign/` 目录（该目录已加入 `.gitignore`，不会提交）。

签名就绪后，一条命令完成构建、安装与启动：

```bash
scripts/install-phone.sh
```

### 打包提审用的 .app

AGC 只接受 `.app` 分发包，且包内 HAP 必须自带签名块（否则报 993 Profile 文件非法）：

```bash
scripts/sign-package.sh app/entry/build/default/outputs/default/entry-default-unsigned.hap release release/clash-verge-ai-0.4.0-release-signed.hap
scripts/pack-app.sh release/clash-verge-ai-0.4.0-release-signed.hap release release/clash-verge-ai-0.4.0-release-signed.app
```

重新上传前先递增 `app/AppScope/app.json5` 的 `versionCode`（AGC 不接受重复版本号）。

## 上架合规（AGC「鸿蒙生态规则检测」）

上传 AGC 软件包时，合法性检测里的「**鸿蒙生态规则检测**」（描述为"检测上架分发的鸿蒙应用和元服务是否满足生态的规范性要求"）会静态扫描 APP 包。为满足其规范，本工程已按下表整改（2026-11-07 引入，随 0.4.0 一并生效）：

| 检测规则 | 整改前 | 整改后 |
|---|---|---|
| **应用图标**：必须分前景/背景两层、各 1024×1024；禁止系统默认图标 | `app_icon.png` 216px 纯色方块 + `icon.png` 114px DevEco 蓝色四方格**默认模板图标**；`app.json5` 用单层 `$media:app_icon` | 新增 `layered_image.json` + `background.png`（实色不透明）/`foreground.png`（透明底 + V 形代理链路标志），均由 `scripts/gen_icons.py` 生成；`app.json5` 与 `module.json5` 的 EntryAbility `icon` 统一改 `$media:layered_image`；`icon.png`（`startWindowIcon`）与 `app_icon.png` 为 1024×1024 合成图 |
| **显示名称有意义**：中英文和默认语言都需有意义、非默认值 | 只有 `base/element/string.json`（英文） | 补 `zh_CN` / `en_US` / `base` 三套 `app_name`、Ability 标签与权限 reason |
| **权限说明**：reason 需说明具体场景，不可写"为了功能正常使用" | 泛化英文描述 | 中英文改为具体场景（下载订阅、连接代理节点、建立系统 VPN），并声明不收集个人信息 |
| **应用类型**：Stage 模型需 `bundleType: "app"`（缺省值即 app） | 未显式声明 | `app.json5` 显式加 `"bundleType": "app"` |
| **子进程**：0.3.0 起核心已改进程内加载（`coreStartEmbedded`），不再 spawn | 残留 `maxChildProcess: 8` | 移除该残留字段（缺省即系统默认上限，行为不变） |

图标资源如需重新生成（纯标准库，无第三方依赖）：

```bash
python3 scripts/gen_icons.py app
```

> 注意：AGC 报告里「鸿蒙生态规则检测」是一个**检查项名称**，其"修改意见/详情"会列出具体违规子项。若重新上传后仍不通过，请以报告「详情」中的原文为准，对应到上表规则；常见还有「应用未配置图标的前景图和后景图」「应用名称/图标与系统默认相同」「非预期文件打包检测」等。
> 另：修改代码后需重新打 release 签名的 `.app` 并重新上传；若 AGC 提示版本号已存在，递增 `AppScope/app.json5` 的 `versionCode`。

## 用户协议 / User Agreement

| 版本 | 文件 | 页面 |
|---|---|---|
| 简体中文（正式版本） | [docs/user-agreement.zh-CN.md](docs/user-agreement.zh-CN.md) | `web/agreement/index.html` |
| English（译文） | [docs/user-agreement.en.md](docs/user-agreement.en.md) | `web/agreement/en.html` |

两个语言版本内容一致，以中文版本为准。AGC 提审时「用户协议」链接使用云托管站点地址（见 `web/` 目录：托管包 `clash-verge-agreement-site.zip`，根目录 `index.html` 为默认首页，`en.html` 为英文版）。

## 工程结构

```
app/                          HarmonyOS 应用工程（Stage 模型，API 26）
  AppScope/resources/         应用级资源（分层图标、三语字符串）
  entry/src/main/ets/         ArkTS 界面与桥接层
  entry/src/main/cpp/         NAPI 原生模块
  entry/src/main/resources/   前端资源（rawfile）
native/ohos-core/             mihomo 进程内加载的 C ABI 封装
native-rs/verge-ohos-bridge/  Rust 桥接库（配置生成、订阅、内核管理）
scripts/                      构建、签名、打包脚本（gen_icons.py 生成应用图标）
docs/                         用户协议（中英文）
web/                          云托管网页（用户协议页面 + 托管包）
release/                      提审产物（.hap/.app）、产品截图、应用图标
core/mihomo/                  内核源码
sign/                         签名材料（不入库）
```


## 已知限制

- **虚拟网卡（TUN）数据面**仍需实机确认：系统 VPN 授权弹窗、系统路由接管与内核 TUN 栈在真机上是逐步验证的；若 TUN 不通，先用「系统代理」模式。
- **分应用代理不可用**：`CONNECTIVITY_INTERNAL` 属系统权限，平台限制，应用已明确降级为不支持。
- **不提供任何节点服务**：应用不含内置订阅或节点，需自行导入第三方订阅，并自行遵守所在地法律法规。
- **仅支持 arm64-v8a**：未提供 32 位或 x86_64 产物。

## 致谢

- 界面与产品设计来自 [Clash Verge Rev](https://github.com/clash-verge-rev/clash-verge-rev)
- 内核为 [mihomo](https://github.com/MetaCubeX/mihomo)
- 鸿蒙移植参考：[ClashBox](https://github.com/xiaobaigroup/ClashBox)、[FlClash-HarmonyOS](https://github.com/shenyingjun5/FlClash-HarmonyOS)

## 许可

GPL-3.0
