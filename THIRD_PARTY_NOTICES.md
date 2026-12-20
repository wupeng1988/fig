# Third-Party Notices

fig 使用或随 App 分发以下第三方组件。各组件的版权与许可归其原作者所有。

## WeChatExporter

- 来源：https://github.com/93857536-pixel/WeChatExporter （fork：https://github.com/wupeng1988/WeChatExporter）
- 许可：MIT License，Copyright (c) 2026 linminhao（见上游仓库 `LICENSE`）
- 使用方式：fig 复用了其密钥捕获、SQLCipher 解密、SIP 检测、部分界面/工具思路等代码（`Sources/FigWeChatSource/CryptoService.swift`、`TempCopyKeyCaptureService.swift`、`SIPStatus.swift`、`Sources/WXKeyCaptureDylib/keycap.c` 等）。

## FFmpeg

- 来源：https://ffmpeg.org/ ；当前内置二进制来自 https://github.com/eugeneware/ffmpeg-static （release `b6.1.1`，`ffmpeg-darwin-arm64`）
- 许可：FFmpeg 主体为 LGPL v2.1+，启用 `--enable-gpl` 的部分为 GPL v2+；当前构建启用了 `--enable-gpl --enable-version3 --enable-nonfree`。详细许可见 FFmpeg 的 `LICENSE` / `COPYING.*`。
- 说明：fig 仅通过命令行调用 ffmpeg 将微信 HEVC 图片转换为 PNG。若需对外分发，请根据实际分发场景确认并遵守 FFmpeg 及相关第三方库的许可义务，必要时替换为 LGPL 构建。
- 相关许可文本随包保存在 `vendor/ffmpeg/LICENSE`、`vendor/ffmpeg/README`。

## wx-cli / silk2wav

- 来源：WeChatExporter 仓库 `vendor/macos/wx-cli`、`vendor/tools/silk/silk2wav`
- 说明：二进制由上游仓库提供，其许可/版权归原项目作者所有；如上游有单独许可声明，以原项目为准。

## aligo / 阿里云盘辅助脚本

- `scripts/aliyun_helper.py` 通过 Python 包 `aligo`（https://github.com/foyoux/aligo）访问阿里云盘开放接口；aligo 按其自身开源许可分发，未随 fig 源码打包（需用户环境安装）。

## SQLCipher / OpenSSL / zstd

- App 打包了本机构建依赖的 `libsqlcipher`（SQLCipher，BSD 风格许可）、`libcrypto`（OpenSSL，Apache-2.0 风格许可）、`libzstd`（BSD 许可）。分发时请一并遵守对应许可。

## 其他

- Swift / SwiftUI / Apple Frameworks 为系统框架，按 Apple 条款使用。
- 若后续引入新的第三方库或二进制，请同步更新本文件。
