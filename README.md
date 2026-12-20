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
vendor/               wx-cli、ffmpeg（arm64 静态构建）、silk2wav、AppIcon.icns 及许可文件
docs/                 需求与架构文档
```

## 一、运行 fig.app 需要什么？

### 已经内置、不需要额外安装的组件

以下组件已经随 `fig.app` 一起打包（源码仓库 `vendor/` 中也包含）：

| 组件 | 用途 | 位置 |
|---|---|---|
| `wx-cli` | 微信数据库解密、会话/消息读取、语音提取、图片解码等 | `fig.app/Contents/Resources/wx-cli` |
| `ffmpeg`（macOS arm64 静态构建） | 将微信 HEVC 图片转成 PNG/JPEG | `fig.app/Contents/Resources/ffmpeg` |
| `silk2wav` | 语音解码辅助工具 | `fig.app/Contents/Resources/silk2wav` |
| `wxkeycap.dylib` | 临时微信副本抓取密钥时拦截 PBKDF2 | `fig.app/Contents/Resources/wxkeycap.dylib` |
| `SQLCipher` / `OpenSSL libcrypto` / `zstd` 动态库 | 加密数据库、加密、解压 | `fig.app/Contents/Frameworks/` |
| 图片 OCR | 使用 macOS 自带 Vision 框架 | 系统框架，无需安装 |
| 微信数据解密、临时副本抓密钥 | 使用系统自带 `ditto`/`codesign`/`open`/`launchd` 等 | macOS 自带 |

**不需要**用户单独安装 ffmpeg、wx-cli 或 OCR 工具。

### 可选外部工具 1：语音转文字（whisper）

语音消息默认由 wx-cli 提取为 MP3。若要自动转写语音文字并参与搜索，需要安装 `whisper-cli` 与一个 Whisper 模型；不安装时 fig 会跳过转写并在设置/诊断页提示，不影响其他功能。

推荐安装方式（Homebrew + 官方 whisper.cpp 模型）：

```bash
# 1. 安装 whisper.cpp（提供 whisper-cli）
brew install whisper-cpp

# 2. 下载模型到 fig 默认会搜索的目录
mkdir -p ~/.cache/whisper-cpp
curl -L -o ~/.cache/whisper-cpp/ggml-base.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin
```

fig 会按以下顺序寻找工具与模型：

- 可执行文件：环境变量 `FIG_WHISPER_CLI` → `~/.local/bin/whisper-cli` → `/opt/homebrew/bin/whisper-cli` → `/usr/local/bin/whisper-cli` → `~/.local/share/WeChatExporter/whisper-cli`
- 模型：环境变量 `FIG_WHISPER_MODEL` → `~/.cache/whisper-cpp/` 或 `~/.local/share/WeChatExporter/whisper-models/` 下的 `ggml-base-multi.bin`、`ggml-small-multi.bin`、`ggml-small.bin`、`ggml-base.bin`、`ggml-medium.bin`

验证：

```bash
which whisper-cli
ls -lh ~/.cache/whisper-cpp/ggml-base.bin
```

> 说明：从 Finder 启动的 App 不会继承终端里的环境变量；请优先把 `whisper-cli` 与模型放到上面的默认路径。如果必须使用自定义路径，可以设置 `FIG_WHISPER_CLI` / `FIG_WHISPER_MODEL` 后从终端启动：`open -a fig.app --env FIG_WHISPER_MODEL=/path/to/model.bin`。

### 可选外部工具 2：阿里云盘备份（Python + aligo）

阿里云盘备份通过 `scripts/aliyun_helper.py` 调用 Python 包 `aligo` 实现。不安装 Python/aligo 时，fig 其余功能正常，只是无法启用云盘备份。

fig 会按以下顺序寻找 Python 解释器：

1. 环境变量 `FIG_ALIYUN_PYTHON`
2. `~/.fig-venv/bin/python`（推荐）
3. `~/Library/Application Support/fig/venv/bin/python`
4. `~/anaconda3/envs/podcast_sync/bin/python` / `~/miniconda3/envs/podcast_sync/bin/python`
5. `/opt/homebrew/bin/python3`
6. `/usr/bin/python3`

推荐创建一个专用虚拟环境并安装 aligo：

```bash
# 1. 创建虚拟环境
python3 -m venv ~/.fig-venv

# 2. 安装 aligo（如网络慢，可先配置 pip 镜像或代理）
~/.fig-venv/bin/pip install --upgrade pip
~/.fig-venv/bin/pip install aligo

# 3. 验证
~/.fig-venv/bin/python -c "import aligo; print('aligo ok')"
```

然后在 fig 的「设置 → 阿里云盘备份」中打开「启用阿里云盘备份」开关：fig 会自动检查本机 token（`~/.aligo/fig.json`），没有或失效时直接在界面中弹出二维码，用阿里云盘 App 扫码并在手机上确认即可（无需在终端运行登录脚本）。

- token 保存在 `~/.aligo/fig.json`，由 aligo 自动轮换 refresh_token。
- token 再次过期时，重新打开开关/设置会自动重新弹出二维码。
- 如需自定义 Python 或脚本路径：设置环境变量 `FIG_ALIYUN_PYTHON` / `FIG_ALIYUN_HELPER` 后从终端启动 fig（例如 `open -a fig.app --env FIG_ALIYUN_PYTHON=$HOME/.fig-venv/bin/python`）。

### 可选外部工具 3：SIP 关闭时的 wx-cli/LLDB 路径

- SIP 开启（macOS 默认）：fig 使用内置的临时微信副本方案抓取密钥，需要本机安装微信（`/Applications/WeChat.app`）以及用户完成一次微信扫码/确认登录。
- SIP 关闭：fig 可优先尝试 wx-cli 内存扫描/LLDB；该路径依赖 Xcode Command Line Tools（`lldb`）以及系统开发者权限；失败时会自动回退到临时副本方案。普通用户无需关闭 SIP。

## 二、开发/构建需要什么？

仅运行已构建好的 `fig.app` 不需要开发环境；从源码重新构建需要：

- macOS 14+（Apple Silicon / arm64；当前构建脚本将产物构建为 arm64）
- Xcode Command Line Tools（提供 `swift`、`clang`、`lipo`、`codesign`、`install_name_tool`、`xattr` 等）
  ```bash
  xcode-select --install
  ```
- Homebrew（默认前缀 `/opt/homebrew`，Apple Silicon）及以下构建依赖：
  ```bash
  brew install sqlcipher openssl@4 zstd
  ```
  说明：
  - `Package.swift` 固定链接 `/opt/homebrew/opt/sqlcipher/lib` 与 `/opt/homebrew/opt/zstd/lib`；`scripts/build_app.sh` 会从 `/opt/homebrew/opt/sqlcipher/lib`、`/opt/homebrew/opt/openssl@4/lib`、`/opt/homebrew/opt/zstd/lib` 拷贝动态库。
  - 如果你的 Homebrew 安装在其他前缀（例如 Intel Mac 的 `/usr/local`），或库的版本文件名不同，需要相应修改 `Package.swift` 与 `scripts/build_app.sh` 中的路径/文件名。
- 仓库中已包含构建所需的 vendor 文件（`vendor/wx-cli`、`vendor/ffmpeg/ffmpeg`、`vendor/silk2wav`、`vendor/AppIcon.icns`），无需额外下载。

## 三、获取源码

```bash
git clone git@github.com:wupeng1988/fig.git fig-app
# 或 Gitee:
# git clone https://gitee.com/random2321432432414/fig.git fig-app
cd fig-app
```

## 四、运行测试

```bash
# 常规单元测试（Swift Testing；脚本已处理 CLT 的 Testing framework 路径参数）
bash scripts/test.sh

# 真实数据冒烟测试（需要本机已有解密缓存/微信数据）
FIG_REAL_TEST=1 bash scripts/test.sh --filter realDecryptedDataSmokeSync
FIG_REAL_MEDIA_TEST=1 bash scripts/test.sh --filter realMediaResolutionSmoke
# 其他真实媒体用例：
FIG_REAL_MEDIA_TEST=1 bash scripts/test.sh --filter "realEvaLastImageResolves|realEvaSeveralImagesAreValid|realAdamMissingImagesAndDuplicateFileResolve|realReportedConversationsResolveImages|realEvaVideoBeforeHandMessageResolves"
```

> 真实数据测试会读取本机微信容器/解密缓存，只适合在有真实微信数据的开发机运行；不会上传数据。

## 五、打包 fig.app

### 1. 一条命令打包

```bash
cd fig-app
bash scripts/build_app.sh
```

产物路径：

```text
fig-app/fig.app
```

运行：

```bash
open fig.app
```

### 2. `build_app.sh` 具体做了什么

1. 执行 `swift build -c release` 编译 Swift 可执行文件（arm64），并把产物复制到 `fig.app/Contents/MacOS/fig`。
2. 把运行所需资源复制进 `fig.app/Contents/Resources/`：
   - `scripts/aliyun_helper.py`
   - `vendor/wx-cli`
   - `vendor/silk2wav`
   - `vendor/ffmpeg/ffmpeg`（macOS arm64 静态构建）
   - `vendor/AppIcon.icns`
3. 用 `clang -arch arm64 -dynamiclib` 编译 `Sources/WXKeyCaptureDylib/keycap.c`，生成 `fig.app/Contents/Resources/wxkeycap.dylib` 并 ad-hoc 签名。
4. 从 Homebrew 拷贝并打包动态库到 `fig.app/Contents/Frameworks/`：
   - `/opt/homebrew/opt/sqlcipher/lib/libsqlcipher.3.55.0.dylib`
   - `/opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib`
   - `/opt/homebrew/opt/zstd/lib/libzstd.1.6.0.dylib`
   然后用 `install_name_tool` 重写可执行文件与库的 `@executable_path` / `@loader_path` 引用，使 App 不依赖 `/opt/homebrew` 绝对路径。
5. 生成 `fig.app/Contents/Info.plist`，清理扩展属性并 ad-hoc `codesign --force --deep --sign -`。
6. 输出完成路径 `fig-app/fig.app`。

### 3. 常见问题

- **`ld: library 'sqlcipher' not found` 或链接失败**：确认已执行 `brew install sqlcipher openssl@4 zstd`，且 Homebrew 位于 `/opt/homebrew`；否则修改 `Package.swift` 的 linker 路径和 `build_app.sh` 的库路径。
- **动态库版本文件名变化**：Homebrew 升级后 `libsqlcipher.3.55.0.dylib` / `libcrypto.4.dylib` / `libzstd.1.6.0.dylib` 文件名可能改变，按 `ls /opt/homebrew/opt/.../lib` 的实际名称修改 `build_app.sh`。
- **只支持 arm64**：当前构建脚本/依赖库为 Apple Silicon arm64；在 Intel Mac 上需要额外准备 x86_64 版 Homebrew 依赖并调整为 universal/对应架构构建。
- **发给别人时提示“无法打开”或“已损坏”**：当前是 ad-hoc 签名，只适合本机开发运行；对外分发需要 Developer ID 签名与 Apple 公证（notarization）。本机被隔离时可以先执行 `xattr -cr fig.app`。
- **阿里云盘/whisper 不生效**：检查「设置 → 诊断 → 运行诊断」里的工具状态；确认 Python/aligo 或 whisper-cli+模型路径符合上面的默认路径。

## 六、使用流程

1. 打开 fig，默认数据位置为 `~/Library/Application Support/fig/data`（首次启动有引导页），可在设置中改到外置硬盘。
2. 点击左侧「同步」：
   - SIP 开启：使用临时微信副本抓取密钥（会退出官方微信并在临时副本中要求扫码/确认登录）；
   - SIP 关闭：优先 wx-cli 内存扫描/LLDB，失败自动回退临时副本；
   - 解密微信数据库后增量同步到 `accounts/<账号>/fig.db` 与 `media/`。
3. 左侧列表查看/筛选会话；勾选会话后「导出选中」；聊天页支持图片/视频/语音/文件查看与打开。
4. 设置中可开启数据库密码保护（仅加密 `fig.db`，媒体仍为明文；启用后备份 zip 必须用同一密码做 AES-256 加密）。
5. 阿里云盘备份：
   - 在设置中打开「启用阿里云盘备份」开关；首次会弹出二维码，用阿里云盘 App 扫码确认；
   - 设置中可配置备份内容（完整/仅数据库）、远端目录、保留份数（默认 7）、临时包目录、同步后自动备份开关；
   - 压缩包命名 `fig-<账号>-YYYYMMDD-HHmmss.zip`，每个账号独立目录；上传成功才删除临时包；删除旧包失败会入队下次重试；
   - AES zip 可用 `bsdtar -xf x.zip --passphrase 密码`、7-Zip 或 unar 解压；系统自带 `unzip` 不支持 AES zip。

## 七、其他功能与边界

- 公众号/服务号默认不同步，可在设置开启。
- 微信未下载/已过期媒体在 fig 中保留消息并显示不可用占位；本地重新出现后同步会自动重试补齐。
- HTML 导出：按消息条数分页（默认 100 条/页，可在导出/设置中修改）、图片压缩内嵌、头像、日期分隔、页内搜索、索引页搜索、灯箱、复制文本、回到顶部。
- 附件弹窗：分页加载（60/页）、缩略图开关默认关闭、图片大图预览、语音播放、搜索。
- 从云盘下载恢复、更多导出筛选、其他网盘为 roadmap。

## License

本项目采用 MIT License，详见 `LICENSE`。
第三方组件与二进制许可说明见 `THIRD_PARTY_NOTICES.md`。
