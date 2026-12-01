# Clash Verge Harmony · release/ 产物说明

**版本：0.4.0**（versionCode 1000005）· bundleName `io.github.clashverge.ai` · 构建日期 2026-12-01

## 产物

| 文件 | 用途 | 签名 |
|---|---|---|
| `clash-verge-ai-0.4.0-release-signed.hap` | **正式版（AppGallery 上架）** | release profile，`app_gallery` 分发，`clash_verge_prd.cer` + `clash_verge_prdRelease.p7b` |
| `clash-verge-ai-0.4.0-release-signed.app` | 正式版 APP 分发包 | 同上，内层 HAP 已签名并通过校验 |
| `test/clash-verge-ai-0.4.0-test-signed.hap` | **测试版（真机 `hdc install`）** | debug profile，含 3 台设备白名单 |
| `test/clash-verge-ai-0.4.0-test-signed.app` | 测试版 APP 分发包 | 同上 |
| `clash-verge-ai-0.4.0-unsigned.hap` | 未签名 HAP | 供自行签名，仅模拟器可直接安装 |

校验和见 `SHA256SUMS.txt`。

## 签名核验

| 包 | type | 分发方式 | 设备绑定 |
|---|---|---|---|
| `release-signed` | `release` | `app_gallery` | 0（不限设备） |
| `test-signed` | `debug` | — | 3 |

## 安装

真机调试安装用测试版：

```bash
hdc install -r test/clash-verge-ai-0.4.0-test-signed.hap
```

AppGallery 提审上传 `clash-verge-ai-0.4.0-release-signed.app`。

> `.app` 内层 HAP 必须自带签名块，否则 AppGallery 会以 993（Profile 文件非法）拒收。`scripts/pack-app.sh` 已按此处理：用已签名的 HAP 重新封装，再签外层。

## 本版内容

详见仓库根目录 [CHANGELOG.md](../CHANGELOG.md) 的 `0.4.0` 一节。要点：

- 包名改为 `io.github.clashverge.ai`
- 修复上架「鸿蒙生态规则检测」不通过：分层图标（V 形前景 + 实色背景，`gen_icons.py` 生成）、三语应用名与权限说明、显式 `bundleType`、移除 `maxChildProcess`；versionCode 递增至 1000005（pack.info 与内层 HAP 版本一致；此前 APP 外层 pack.info 滞留 1000003）
- 修复上传被判定 debug 版的问题：测试包（debug 签名）移入 `test/` 子目录，提审只保留 release 包
- 修复 IP 信息无法解析，并让查询走代理
- 修复代理模式切换后被回退
- 修复全局模式下流量实际直连（`GLOBAL` 未指向节点）
- 手机端布局：卡片全宽、底部不被遮挡、隐藏滚动条

## 旧版本

`clash-verge-harmony-0.3.0-signed.*` 等为 0.3.0 旧包（bundle `io.github.clashverge.harmony`），仅供对照，勿用于发布。
