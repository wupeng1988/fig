# fig — 微信聊天记录本地归档工具（macOS）

fig 从 Mac 微信本地数据库增量同步聊天记录到自有归档（SQLite/SQLCipher + 内容寻址媒体库），支持浏览、搜索、HTML/TXT/JSON 导出，以及把数据目录打包加密 zip 上传到阿里云盘。

需求与架构见 `docs/`：
- `docs/fig-requirements.md`
- `docs/fig-architecture.md`

## 目录结构

```
Sources/
  FigCore/            配置库、账号数据库 schema、SQLite/SQLCipher 封装、CAS 媒体存储、加密迁移、Keychain
  FigWeChatSource/    微信账号定位、密钥捕获（临时副本 / wx-cli）、源库读取（zstd 解压）、媒体解析、wx-cli 封装
  FigSync/            消息解码注册表（XML 类型解析）、增量同步引擎、语音转写/OCR 后处理
  FigExport/          HTML 分页导出（index + 按消息条数分片页面，默认每页 100 条，图片自动压缩内嵌）、TXT/JSON 导出
  FigCloud/           流式 ZIP（支持 WinZip AES-256）、备份归档构建、阿里云盘客户端、备份服务（重试/保留/删除队列）
  FigUI/              SwiftUI 界面（会话列表、消息视图、搜索、附件、导出、设置、解锁）
  FigApp/             @main 入口
  WXKeyCaptureDylib/  keycap.c（拦截 CCKeyDerivationPBKDF 的抓密钥动态库源码）
Tests/                Swift Testing 测试（FigCore/FigSync/FigExport/FigCloud）
scripts/              test.sh、build_app.sh、aliyun_helper.py
vendor/               wx-cli、silk2wav、AppIcon.icns
```

## 构建与运行

```bash
# 运行测试
bash scripts/test.sh

# 真实数据冒烟测试（需已有解密缓存）
FIG_REAL_TEST=1 bash scripts/test.sh --filter realDecryptedDataSmokeSync
FIG_REAL_MEDIA_TEST=1 bash scripts/test.sh --filter realMediaResolutionSmoke

# 构建 .app（当前为 arm64；依赖 /opt/homebrew 的 sqlcipher、openssl@4、zstd）
bash scripts/build_app.sh
open fig.app
```

> 说明：由于 Homebrew 的 SQLCipher/libzstd 仅提供 arm64 库，当前构建产物为 Apple Silicon 原生应用。内置 ffmpeg 为 macOS arm64 构建（来自 eugeneware/ffmpeg-static b6.1.1 的 ffmpeg-darwin-arm64）。

## 使用流程

1. 打开 fig，默认数据位置为 `~/Library/Application Support/fig/data`，可在设置中改到外置硬盘。
2. 点击左侧「同步」：
   - SIP 开启：使用临时微信副本抓取密钥（会退出官方微信并在临时副本中要求扫码/确认登录）；
   - SIP 关闭：优先 wx-cli 内存扫描/LLDB，失败自动回退临时副本；
   - 解密微信数据库后增量同步到 `accounts/<账号>/fig.db` 与 `media/`。
3. 左侧列表查看/筛选会话；勾选会话后「导出选中」；聊天页支持图片/视频/语音/文件查看与打开。
4. 设置中可开启数据库密码保护（仅加密 `fig.db`，媒体仍为明文；启用后备份 zip 必须用同一密码做 AES-256 加密）。
5. 阿里云盘备份：
   - 在设置中打开「启用阿里云盘备份」开关；fig 会自动检查本机阿里云盘 token（`~/.aligo/fig.json`）是否存在且有效，没有或失效时会直接在界面中弹出二维码，用阿里云盘 App 扫码并在手机上确认即可（无需运行终端命令）。
   - 登录成功后 refresh_token 由 aligo 自动轮换保存；之后 token 失效时再次打开开关/设置会自动重新弹出二维码。
   - 设置中可配置备份内容（完整/仅数据库）、远端目录、保留份数（默认 7）、临时包目录、同步后自动备份开关。
   - 压缩包命名 `fig-<账号>-YYYYMMDD-HHmmss.zip`，每个账号独立目录；上传成功才删除临时包；删除旧包失败会入队下次重试。
   - AES zip 可用 `bsdtar -xf x.zip --passphrase 密码`、7-Zip 或 unar 解压；系统自带 `unzip` 不支持 AES zip。

## 语音转文字

语音消息默认由 wx-cli 提取为 MP3。若环境中有 `whisper-cli` 与模型（可设置 `FIG_WHISPER_CLI` / `FIG_WHISPER_MODEL`，或放在 `~/.cache/whisper-cpp/`），同步后会自动转写并写入附件 `transcription`，同时参与全文搜索。未检测到工具时静默跳过并在设置页提示。

## 已知边界

- 微信公众号/服务号默认不同步，可在设置开启。
- 微信未下载/已过期媒体在 fig 中保留消息并显示不可用占位。
- 阿里云盘备份通过参考 podcast_sync 的 aligo Python 辅助脚本实现；需要对应 Python 环境（脚本自动探测 `conda env podcast_sync`、`FIG_ALIYUN_PYTHON`、`python3`）。
- 从云盘下载恢复、更多导出筛选、其他网盘为 roadmap。


## 优化功能（2026-12-20 批次）
- 同步支持取消与进度条；禁用忙碌时账号切换
- 缺失附件重试退避（失败 3 次后 1 小时退避）+ 设置中「立即重试缺失/失败附件」
- 聊天图片异步加载缓存、点击应用内大图缩放预览；视频点击后再加载播放器；日期分隔与滚动自动加载更早消息
- 首次引导页、诊断中心（一键复制报告）、磁盘空间显示、刷新账号列表、清理未引用媒体、修改数据库密码
- 搜索支持消息类型筛选与目标高亮；导出显示进度
- 附件弹窗支持搜索、上一张/下一张预览、缩略图开关记忆
- 启动/打开设置时重试阿里云盘删除队列；备份上传前校验 ZIP 结构

## License

本项目采用 MIT License，详见 `LICENSE`。
第三方组件与二进制许可说明见 `THIRD_PARTY_NOTICES.md`。
