# 应用图标 / App Logo

分层图标（AGC「鸿蒙生态规则检测」合规版），由 `scripts/gen_icons.py` 生成。

| 文件 | 用途 |
|---|---|
| `app_icon.png` | 1024×1024 合成图标 —— **AGC「应用图标」上传用这个**（规范：216×216 或 1024×1024，PNG ≤3MB） |
| `foreground.png` | 前景层（透明底 V 形标志），`$media:foreground` |
| `background.png` | 背景层（#101820 实色），`$media:background` |
| `layered_image.json` | 分层引用文件（`$media:layered_image`） |
| `icon.png` | 同 `app_icon.png`，应用内 `startWindowIcon` 使用 |

重生成：`python3 scripts/gen_icons.py app`
