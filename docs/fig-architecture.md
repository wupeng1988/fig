# fig 架构设计文档（v1）

日期：2026-12-20
关联需求：`fig-requirements.md`
状态：架构设计初稿，待评审；尚未开始编码。

---

## 1. 设计目标与原则

### 1.1 核心目标

1. 从 Mac 微信本地数据增量归档聊天记录到 fig 自有数据目录。
2. 归档 append-only：不因微信侧删除/撤回而丢历史；只有用户在 fig 中明确删除才删。
3. 浏览、搜索、导出完全基于 fig 数据目录，不依赖微信运行。
4. 数据目录自包含、可放外置硬盘、支持多账号、可选密码保护。
5. HTML 导出可承受超大聊天记录（按体积分页、索引 + 子页面）。
6. 阿里云盘备份为附加能力：完整快照 zip，按时命名，保留最近 N 份。
7. 面向未来扩展：新消息类型、已有类型新增属性不能引起表结构大改。

### 1.2 设计原则

- **原始数据优先**：先完整保存微信原始记录，再生成规范化/派生数据；派生数据可重建。
- **读时解耦**：UI/导出/搜索只读 fig 自己的库，不直接读微信数据库。
- **稳定核心 + 可扩展载荷**：固定核心列用于查询/索引，类型专属属性放 JSON 载荷，高频字段再提升为列。
- **内容寻址媒体**：媒体文件与消息表解耦，按哈希去重存储。
- **可恢复**：任何同步/导出/备份中断都不破坏已有数据；事务边界清晰。
- **单机离线优先**：除阿里云盘备份外不依赖网络；不上传任何数据。

---

## 2. 总体架构

### 2.1 逻辑分层

```
┌─────────────────────────────────────────────────────────────┐
│                      fig App (SwiftUI macOS)                 │
│  会话列表 / 聊天视图 / 搜索 / 附件 / 导出 / 设置 / 备份进度     │
└───────────────┬───────────────────────────────┬─────────────┘
                │                               │
        ┌───────▼────────┐             ┌────────▼─────────┐
        │   Query/Search │             │  Export Engine   │
        │  (读 fig.db)    │             │  (HTML/TXT/...)  │
        └───────┬────────┘             └────────┬─────────┘
                │                               │
        ┌───────▼───────────────────────────────▼─────────┐
        │                 Archive Store                   │
        │  fig.db (SQLite/SQLCipher) + media/ (CAS)       │
        │  raw / normalized / FTS / sync cursors          │
        └───────▲───────────────────────────────┬─────────┘
                │                               │
        ┌───────┴────────┐             ┌────────▼─────────┐
        │  Sync Engine   │             │  Cloud Backup    │
        │  (增量/回填/附件)│             │  (zip + 阿里云盘) │
        └───────▲────────┘             └──────────────────┘
                │
        ┌───────┴─────────────────────────────────────────┐
        │              WeChat Source Adapter               │
        │  账号发现 / 密钥获取 / 解密快照 / 原始行读取 /     │
        │  媒体定位与解密（复用 WeChatExporter 能力）        │
        └─────────────────────────────────────────────────┘
```

### 2.2 进程与模块划分

建议新建 Swift Package / App 项目（fig），按模块划分：

| 模块 | 职责 |
|---|---|
| `FigCore` | 数据目录管理、SQLite/SQLCipher 访问、schema 迁移、CAS 媒体存储、事务与锁、配置模型 |
| `FigWeChatSource` | 从 WeChatExporter 抽取/复用的能力：SIP 检测、密钥捕获（临时副本 / LLDB）、CryptoService、数据库解密、wx-cli 适配、媒体解密/提取、图片解码等 |
| `FigSync` | 会话发现、增量扫描、原始记录入库、消息解析注册表、附件抓取、进度/取消/断点恢复 |
| `FigSearch` | FTS 文档生成、索引维护、重建、查询构造 |
| `FigExport` | HTML/文本/JSON 导出、分页切分、资源打包、导出 manifest |
| `FigCloud` | zip 归档构建/校验/加密、阿里云盘鉴权、上传、保留策略、删除重试 |
| `FigUI` | SwiftUI 界面、导航、状态管理、设置、引导、错误提示 |

说明：
- 现有 `WeChatExporter` fork 保留作参考与上游同步；fig 内新建模块复用其源码（`CryptoService`、`DatabaseService`、`KeyCaptureService`、`TempCopyKeyCaptureService`、`SIPStatus`、`WxCliService`、`DatImageDecoder`、`WXGFTranscoder`、`VoiceTranscriber`、`ImageOCRService` 等），不直接依赖原 App 的 UI/ViewModel。
- 原有 wx-cli 二进制继续作为可选/默认底层工具（解密、媒体路径解析、语音提取等），通过适配层调用，避免业务层散落子进程调用。

### 2.3 数据流

**同步**：微信本地库 → Source Adapter（解密快照）→ 读取原始行 → 写入 raw 层 → 解析器 → 写入规范化层 + 附件 → 生成搜索文档/FTS → 更新同步游标。

**浏览/搜索**：UI → fig.db（消息、会话、FTS、附件元数据）→ 按需读取 media/ CAS 文件。

**导出**：选中会话 → 从 fig.db 分页读取消息与附件 → 生成 HTML 分页/索引 → 复制或内嵌媒体/文件到导出目录。

**云备份**：fig 数据目录（或仅 db）→ 一致性快照 → 写 zip 临时包 → 校验 → 上传阿里云盘 → 记录成功 → 删临时包 → 清理旧包（失败入队下次重试）。

---

## 3. 文件系统布局

### 3.1 应用配置（不随数据目录）

位于 `~/Library/Application Support/fig/`：

```
config.db              # 全局设置、账号列表、存储根路径、备份记录/待删除队列等
logs/                  # 应用日志（不纳入备份）
```

凭据统一存 macOS Keychain（不写入数据目录、不纳入备份）：
- 微信 raw key（按账号）
- 可选 fig 数据密码派生信息（如采用校验值）
- 阿里云盘 refresh_token

> 配置独立存放的好处：外置硬盘未连接时仍能进入设置修改存储位置；删除/替换数据目录不影响应用配置。

### 3.2 数据根目录（可配置，支持外置硬盘）

```
<data-root>/                         # 用户选择的 fig 数据根，可在外置硬盘
  accounts/
    <accountID>/                     # 微信账号目录名，如 wxid_xxx_8764
      fig.db                         # 该账号归档数据库（SQLite；启用密码时为 SQLCipher）
      fig.db-wal / fig.db-shm
      media/
        ab/
          ab<sha256余下部分>.<ext>    # 内容寻址媒体文件（图片/视频/语音/文件等）
      thumbs/                        # 缩略图缓存（可重建，默认不备份）
      account.json                   # 账号元信息（最小化，避免与 DB 重复）
  .fig-lock                          # 运行期锁/实例标识（不备份）
```

规则：
- 每个账号一个独立 `fig.db`，账号间完全隔离，便于迁移、备份、删除。
- 所有路径保存在 DB 内均为相对路径（相对账号数据目录），数据目录整体移动后仍可用。
- 首次启动使用本机默认位置 `~/Library/Application Support/fig/data`（或用户可选）；之后可在设置中更改数据根。
- 外置盘检测：启动/同步/浏览前检查数据根所在卷是否可用、可写、剩余空间；未连接时 UI 进入“离线/未连接”状态，只开放设置。
- 同一数据根同时只允许一个 fig 进程写入（`.fig-lock` + 进程校验）。

### 3.3 密码保护（可选）

启用后：
- `fig.db` 使用 SQLCipher 加密（密码经 KDF 派生 DB 密钥）。
- 媒体文件使用 AES-256-GCM 逐文件加密后存入 CAS，文件名仍为内容哈希（明文哈希或带密钥 HMAC 均可，建议 HMAC 避免泄露文件指纹）；DB 内记录加密标记与 nonce。
- 未启用时数据库明文、媒体明文。
- 密码只在解锁时由用户输入，不以明文持久化；必要时用 Keychain 保存用户选择的“记住密码”。
- 密码启用的数据目录打 zip 备份时，必须使用相同密码或用户输入密码进行 AES-256 zip 加密（见第 10 节）。

> 媒体加密为数据保护的一部分；若首期实现成本过高，可先保证 DB 加密，但需求中“可选密码保护”的默认目标为数据目录整体保护。实现时在里程碑中明确。

---

## 4. 数据模型（核心）

### 4.1 分层模型与扩展策略

每条消息分三层：

1. **Raw 层**（不可变）：微信原始行，尽量原样保存，永不因解析失败丢弃。用于未来重新解析。
2. **Normalized 层**（可演进）：稳定核心列 + 类型载荷 JSON + 附件引用。用于展示、筛选、导出。
3. **Derived 层**（可重建）：搜索文档、FTS 索引、缩略图、OCR/转写结果（转写可视为附件派生属性）。

扩展规则：
- **新消息类型**：仅新增解析器/渲染器注册项；消息表结构不变，未知类型归类 `unknown` 并保留原始数据。
- **已有类型新增属性**：写入 `payload_json`，不需 DDL。仅当某字段需要 SQL 过滤/排序时才提升为独立列或 generated column 并建索引。
- **字段变更**：解析器带 `parser_version`，升级后可基于 `source_message` 全量重解析；派生层一键重建。
- **新附件类型**：`attachment.kind` 增加取值，存储与去重逻辑不变。
- **低频属性搜索**：由消息类型定义声明“可搜索字段”，解析时汇入 `search_document` 文本；搜索不依赖 JSON 原文，也不遗漏声明过的属性。

### 4.2 账号库 schema（每个账号一个 fig.db）

#### 4.2.1 元信息与迁移

```sql
CREATE TABLE schema_migrations (
  version     INTEGER PRIMARY KEY,
  applied_at  INTEGER NOT NULL,
  description TEXT NOT NULL
);

CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
-- 记录 schema_version、parser_version、created_by_app_version 等
```

#### 4.2.2 会话与联系人

```sql
CREATE TABLE conversation (
  id              INTEGER PRIMARY KEY,
  username        TEXT NOT NULL UNIQUE,      -- wxid / xxx@chatroom / gh_xxx / @openim 等
  kind            TEXT NOT NULL,             -- friend | group | official | openim | unknown
  display_name    TEXT NOT NULL DEFAULT '',
  remark          TEXT NOT NULL DEFAULT '',
  nick_name       TEXT NOT NULL DEFAULT '',
  avatar_sha256   TEXT,
  last_timestamp  INTEGER NOT NULL DEFAULT 0,
  sort_timestamp  INTEGER NOT NULL DEFAULT 0,
  summary         TEXT NOT NULL DEFAULT '',
  source_type     INTEGER NOT NULL DEFAULT 0,
  included        INTEGER NOT NULL DEFAULT 1,  -- 是否纳入同步（公众号默认 0）
  extra_json      TEXT NOT NULL DEFAULT '{}',
  created_at      INTEGER NOT NULL,
  updated_at      INTEGER NOT NULL
);

CREATE INDEX idx_conversation_sort ON conversation(sort_timestamp DESC);

CREATE TABLE contact (
  username       TEXT PRIMARY KEY,
  display_name   TEXT NOT NULL DEFAULT '',
  nick_name      TEXT NOT NULL DEFAULT '',
  remark         TEXT NOT NULL DEFAULT '',
  kind           TEXT NOT NULL DEFAULT 'unknown',
  avatar_sha256  TEXT,
  extra_json     TEXT NOT NULL DEFAULT '{}',
  updated_at     INTEGER NOT NULL
);

CREATE TABLE conversation_member (
  conversation_id INTEGER NOT NULL REFERENCES conversation(id),
  username        TEXT NOT NULL,
  display_name    TEXT NOT NULL DEFAULT '',
  extra_json      TEXT NOT NULL DEFAULT '{}',
  updated_at      INTEGER NOT NULL,
  PRIMARY KEY (conversation_id, username)
);
```

#### 4.2.3 原始消息层

```sql
CREATE TABLE source_message (
  id                     INTEGER PRIMARY KEY,
  conversation_id        INTEGER NOT NULL REFERENCES conversation(id),
  source_db              TEXT NOT NULL,      -- 例如 message_0.db
  source_table           TEXT NOT NULL,      -- 例如 Msg_<md5>
  source_local_id        INTEGER NOT NULL,
  server_id              TEXT NOT NULL DEFAULT '',  -- 用 TEXT 避免 64 位无符号溢出
  sort_seq               INTEGER NOT NULL DEFAULT 0,
  create_time            INTEGER NOT NULL DEFAULT 0,
  raw_type               INTEGER NOT NULL DEFAULT 0,  -- 微信原始 local_type（大整数）
  raw_status             INTEGER NOT NULL DEFAULT 0,
  raw_upload_status      INTEGER NOT NULL DEFAULT 0,
  raw_download_status    INTEGER NOT NULL DEFAULT 0,
  raw_content            TEXT,               -- 原始 message_content（TEXT）
  raw_content_blob       BLOB,               -- 若原始内容为 BLOB/压缩数据
  raw_compress_content   BLOB,
  raw_packed_info        BLOB,
  raw_source             TEXT,
  raw_extra_json         TEXT NOT NULL DEFAULT '{}', -- 其余原始列/元数据
  content_hash           TEXT NOT NULL,      -- 原始内容摘要，检测变化
  fetched_at             INTEGER NOT NULL,
  parser_version         INTEGER NOT NULL DEFAULT 0,
  UNIQUE (conversation_id, source_db, source_table, source_local_id)
);

CREATE INDEX idx_source_message_conv_seq ON source_message(conversation_id, sort_seq, source_local_id);
CREATE INDEX idx_source_message_server ON source_message(server_id);
```

#### 4.2.4 规范化消息层

```sql
CREATE TABLE message (
  id                INTEGER PRIMARY KEY,
  conversation_id   INTEGER NOT NULL REFERENCES conversation(id),
  source_message_id INTEGER NOT NULL UNIQUE REFERENCES source_message(id),
  server_id         TEXT NOT NULL DEFAULT '',
  sort_seq          INTEGER NOT NULL,
  local_id          INTEGER NOT NULL,
  create_time       INTEGER NOT NULL,
  sender_username   TEXT NOT NULL DEFAULT '',
  direction         TEXT NOT NULL DEFAULT 'unknown', -- incoming | outgoing | system | unknown
  type_raw          INTEGER NOT NULL,          -- 微信原始 local_type
  type_base         INTEGER NOT NULL,          -- 低 32 位（基础类型，如 1/3/34/43/49）
  subtype           INTEGER NOT NULL DEFAULT 0, -- 高位提取的 subtype
  category          TEXT NOT NULL DEFAULT 'unknown',
                    -- text | image | voice | video | file | sticker | link | card | system | revoke | unknown
  payload_json      TEXT NOT NULL DEFAULT '{}', -- 类型专属结构化属性（可扩展）
  search_text       TEXT NOT NULL DEFAULT '',   -- 规范化可搜索文本（非 JSON 原文）
  status            TEXT NOT NULL DEFAULT 'ok', -- ok | unknown_type | parse_error
  parser_version    INTEGER NOT NULL,
  source_present    INTEGER NOT NULL DEFAULT 1, -- 归档保留；记录源端是否仍可见
  created_at        INTEGER NOT NULL,
  updated_at        INTEGER NOT NULL
);

CREATE UNIQUE INDEX idx_message_source ON message(source_message_id);
CREATE INDEX idx_message_conv_time ON message(conversation_id, sort_seq, local_id);
CREATE INDEX idx_message_time ON message(create_time);
CREATE INDEX idx_message_category ON message(conversation_id, category, create_time);
CREATE INDEX idx_message_server ON message(server_id);
```

`payload_json` 示例（不同 category 结构不同，演变只增字段）：
- `image`: `{ "md5": "...", "width": ..., "height": ..., "thumb": {...} }`
- `file`: `{ "title": "...", "file_name": "...", "ext": "...", "size": ..., "md5": "...", "attach_id": "..." }`
- `link/card`: `{ "title": "...", "desc": "...", "url": "...", "app_type": ... }`
- `quote/reply`: 引用字段按需扩展
- `unknown`: `{ "raw_type": ..., "reason": "..." }`

#### 4.2.5 附件层

```sql
CREATE TABLE attachment (
  id              INTEGER PRIMARY KEY,
  message_id      INTEGER NOT NULL REFERENCES message(id),
  role            TEXT NOT NULL DEFAULT 'main',  -- main | thumb | avatar | cover | ...
  kind            TEXT NOT NULL,                 -- image | video | voice | file | sticker | ...
  sha256          TEXT,                          -- 内容哈希（CAS 文件名）
  stored_rel_path TEXT,                          -- 相对账号数据目录的 CAS 路径
  size            INTEGER NOT NULL DEFAULT 0,
  mime            TEXT NOT NULL DEFAULT '',
  original_name   TEXT NOT NULL DEFAULT '',
  source_rel_path TEXT NOT NULL DEFAULT '',      -- 微信侧相对路径/标识，便于排查
  width           INTEGER,
  height          INTEGER,
  duration_ms     INTEGER,
  status          TEXT NOT NULL DEFAULT 'pending',
                  -- present | missing | pending | error
  transcription   TEXT NOT NULL DEFAULT '',      -- 语音转文字
  ocr_text        TEXT NOT NULL DEFAULT '',      -- 图片 OCR（可选）
  extra_json      TEXT NOT NULL DEFAULT '{}',
  created_at      INTEGER NOT NULL,
  updated_at      INTEGER NOT NULL
);

CREATE INDEX idx_attachment_message ON attachment(message_id);
CREATE INDEX idx_attachment_sha ON attachment(sha256);
CREATE INDEX idx_attachment_kind ON attachment(kind, status);
```

#### 4.2.6 同步状态与运行记录

```sql
CREATE TABLE sync_state (
  conversation_id      INTEGER PRIMARY KEY REFERENCES conversation(id),
  last_sort_seq        INTEGER NOT NULL DEFAULT 0,
  last_local_id        INTEGER NOT NULL DEFAULT 0,
  last_synced_at       INTEGER NOT NULL DEFAULT 0,
  last_source_db       TEXT NOT NULL DEFAULT '',
  backfill_done        INTEGER NOT NULL DEFAULT 0,
  error                TEXT NOT NULL DEFAULT ''
);

CREATE TABLE sync_run (
  id           INTEGER PRIMARY KEY,
  started_at   INTEGER NOT NULL,
  finished_at  INTEGER,
  status       TEXT NOT NULL,                 -- running | success | cancelled | failed
  trigger      TEXT NOT NULL,                 -- manual | startup
  stats_json   TEXT NOT NULL DEFAULT '{}',    -- 会话/消息/附件/字节/错误统计
  error        TEXT NOT NULL DEFAULT ''
);
```

### 4.3 派生搜索模型

```sql
CREATE TABLE search_document (
  message_id      INTEGER PRIMARY KEY REFERENCES message(id),
  conversation_id INTEGER NOT NULL,
  content         TEXT NOT NULL DEFAULT ''    -- 供 FTS 索引的可读文本
);

-- 建议使用 trigram 分词支持中文子串搜索（随应用内置支持 FTS5 trigram 的 SQLite）
CREATE VIRTUAL TABLE message_fts USING fts5(
  content,
  content='search_document',
  content_rowid='message_id',
  tokenize='trigram'
);
```

搜索文档内容来源（由类型定义/渲染器声明）：
- 文本消息正文；
- 文件类：标题、文件名、扩展名（以及可选 OCR/摘要）；
- 链接/卡片：标题、描述、URL（可选）；
- 引用回复：被引用文本 + 回复文本；
- 图片：OCR 文本（若启用）、可选描述；
- 语音：转写文本；
- 会话/发送者名称可作为筛选条件，也可按需拼入；
- 任何放在 `extra_json`/`payload_json` 中的低频属性，只要在类型定义的 `searchable` 列表中声明，就进入 `search_document`。

索引维护：
- 消息解析/更新后事务内更新 `search_document` 与 `message_fts`；
- 提供 `rebuildSearchIndex`（从 message/attachment 重建）；
- 类型定义或解析器升级后可全量重建，不影响原始数据。

筛选（类型/时间/附件/发送者）走规范化列与 JSON1 查询；确需索引的 JSON 路径可建 generated column + 索引。

### 4.4 应用配置库（config.db）

存放非账号数据：
- 设置项（键值表）：数据根路径、每账号路径覆盖、语言/主题、导出默认值、同步开关（公众号等）、语音转写/OCR 开关、云备份开关/保留份数/远端目录/备份内容模式等。
- `account` 表：accountID、显示名、数据目录位置、最近同步时间、是否已迁移等。
- `cloud_backup_record`：账号、文件名、模式（full/db）、大小、sha256、状态、远端 file_id/路径、创建/上传时间、错误。
- `cloud_delete_queue`：待删除远端旧文件，失败后下次运行重试。

---

## 5. 消息解析与扩展机制

### 5.1 解析器注册表

解析流程：`source_message` 原始行 → 类型解析器 → `NormalizedMessage`：
- `category`
- `payload_json`（类型属性对象）
- `searchable_text`（供 FTS）
- `attachments[]`（待抓取媒体/文件描述）
- `display_render_hint`（可选）

注册表键：`type_base` + `subtype`（以及必要时原始 `type_raw`）。每个注册项声明：
- `category`
- 解码函数
- 搜索字段提取规则（哪些属性进入搜索）
- 渲染/导出提示
- payload schema 版本（可选）

实现语言层面用 Swift 协议/枚举注册，数据部分可用内置 JSON 定义默认映射，便于版本升级时对比。

### 5.2 未知与异常类型

- 无法识别的类型：保留 `source_message`；规范化层写 `category='unknown'`、`status='unknown_type'`、`payload_json` 存原始类型与可读片段；UI 显示“未知消息类型（raw_type）”，可展开查看原始文本片段。
- 解析异常：保存错误信息与原始引用，不阻塞其他消息；后续解析器升级可从 raw 重新解析。
- 类型扩展不需要迁移表；仅可能新增 `category` 枚举值（文档约定即可）。

### 5.3 版本与重解析

- 全局 `parser_version` 写入 `meta`，每条消息记录解析时的版本。
- 提供后台/命令行“重新解析全部/指定版本”能力：从 `source_message` 重新生成 `message`/`attachment` 元数据并重建搜索文档，保留用户不可重建数据（如转写文本可保留或按需重算）。
- 表结构变更走 `schema_migrations`，只做向后兼容增量迁移；打开旧库自动迁移，迁移前可要求备份。

---

## 6. 同步引擎设计

### 6.1 源适配层（复用 WeChatExporter）

职责封装在一个 `WeChatSource` 接口后：

- **账号发现**：枚举 `xwechat_files/<account>/db_storage`，记录账号 ID、db 路径。
- **密钥**：
  - SIP 开启 → 临时微信副本抓取（`TempCopyKeyCaptureService`）。
  - SIP 关闭 → 优先 `wx-cli key scan/extract`，失败回退临时副本（需求第 5 点）。
  - raw key 按账号缓存于 Keychain；校验通过后复用；失效时提示重新获取。
- **解密快照**：
  - 复用 `DatabaseService.decryptAll` / `CryptoService` 或 `wx-cli decrypt`，把账号 `db_storage` 解密到本机暂存工作区（如 `~/Library/Caches/fig/source/<account>/db_storage`）。
  - 暂存区只作为同步输入，非用户归档；同步完成后可清理或保留加速下次同步（按空间策略）。
  - 若微信数据库使用 WAL，解密/读取需包含 WAL 最新内容（复用 wx-cli 的 WAL 修补逻辑或 SQLite 一致性备份方式）。
- **原始消息读取**：
  - 直接只读 SQLite 读取各 `message/message_*.db` 中 `Msg_<md5(username)>` 表；同时读取 `session.db`、`contact.db`、`media_*.db`、`hardlink.db` 等。
  - 也可用 `wx-cli query --after-sort-seq` 等辅助验证/兜底；主要读取逻辑直读源库以保留全部原始列。
- **媒体定位与解码**：
  - 复用 wx-cli `media resolve-path`、`extract-voice`、`decrypt-dat` 或 WeChatExporter 的 `DatImageDecoder`/`WXGFTranscoder` 等，把微信侧媒体解码为可读文件。
  - 微信里未下载/已过期（源文件不存在）→ 附件状态 `missing`，消息保留。

源适配层需明确 WeChat 版本兼容策略：检测版本，记录在 `meta`，解析器按版本切换。

### 6.2 同步流程

```
点击同步
  → 检查数据根（外置盘已连接/可写/空间）
  → 获取/校验账号密钥（必要时引导临时副本扫码）
  → 准备解密快照
  → 发现会话（session.db + contact.db），应用同步开关（公众号默认排除）
  → 为每个会话确定增量范围（sync_state + 重叠回扫窗口）
  → 分批读取原始行 → 写 source_message（UPSERT）→ 解析 → 写 message/attachment → 更新 search_document/FTS
  → 抓取/解密附件到 CAS（可并行但受控）
  → 更新会话摘要/时间、同步游标
  → 触发语音转写/OCR（异步队列）
  → 记录 sync_run 统计，提交，清理临时资源
```

关键点：

- **增量游标**：每个会话保存 `(last_sort_seq, last_local_id)`。新消息按 `sort_seq`/`local_id` 递增拉取；每次同步回扫最近一小段时间（可配置，如 24 小时/最近 N 条）以捕捉媒体后下载、状态更新、编辑等变化，按唯一键 UPSERT 幂等处理。
- **消息身份**：`source_message` 唯一键 `(conversation_id, source_db, source_table, source_local_id)`；`message` 通过 `source_message_id` 1:1 关联。另存 `server_id` 用于匹配/排查。
- **append-only**：同步只插入/更新，不因源端缺失而删除 fig 消息；可将 `source_present=0` 标记（便于提示“微信中已不存在”），但默认保留。
- **附件抓取**：
  - 解析阶段先写入附件记录（`status='pending'/'missing'`）；
  - 按消息顺序批量解析微信侧文件路径、解密（图片 .dat、语音 SILK→WAV、视频等）；
  - 流式计算 sha256 → 原子写入 CAS（临时文件 + rename）→ 更新 `attachment` 状态与路径；
  - 同一内容（sha256）已存在则直接引用，去除重复占用。
- **语音转文字与图片 OCR**：同步后异步任务队列（记录状态），可在设置关闭；失败不影响同步成功；结果写回 `attachment.transcription/ocr_text` 并更新搜索文档。
- **事务与批量**：每批消息（如 200–500 条或按会话分块）一个事务；长会话可分事务提交并更新游标，保证中断可恢复。SQLite 使用 WAL 模式。
- **进度/取消**：同步引擎暴露阶段级 + 字节级进度（会话数、消息数、附件数/字节、当前会话）；取消时在批次边界停止，已提交部分有效，游标停在最后完成批次。
- **失败处理**：
  - 微信库读取失败/被锁：重试并提示；不破坏 fig 已有数据。
  - 外置盘拔出/空间不足：立即中止当前批次并回滚未提交事务，明确提示。
  - 数据库损坏：`PRAGMA integrity_check`，报告并可尝试从备份恢复。
- **空间预估**：同步开始前估算“待抓取附件大小 + 余量”，空间不足提前提示。

### 6.3 多账号

- 每次同步只处理当前 Mac 微信登录的账号（或按用户选择已有密钥且数据存在的账号）；不会同时同步多个在登账号。
- 账号数据独立存放；切换账号后 fig 侧可切换查看历史账号归档，无需重新同步。
- 同步开关/配置按账号保存于 config.db。

---

## 7. 媒体存储与派生资源

- **CAS 路径**：`media/<sha256前2位>/<sha256>.<ext>`；使用两步写入（临时文件 → fsync → rename）保证原子性。
- **原始与派生**：
  - 原始文件（如原图、原视频、文件、语音 WAV）作为主附件存储；
  - 缩略图、转码预览、OCR/转写结果属于可重建派生数据，放 `thumbs/` 或 DB 字段，默认不进备份或可配置包含。
- **媒体状态**：
  - `present`：已归档；
  - `missing`：微信本地没有（未下载/过期/被清理），UI 占位并保留消息；
  - `pending` / `error`：待处理/失败，可重试。
- **加密**（密码保护开启时）：逐文件 AES-256-GCM；DB 存 nonce/标签/加密标记；读取时解密到内存或临时缓存（注意临时文件清理）。

---

## 8. 搜索与查询

### 8.1 全文搜索

- 使用 SQLite FTS5（trigram 分词器，支持中文子串搜索；应用内置合适 SQLite 版本）。
- 全局搜索：跨会话查询 `message_fts`，联表 `message/conversation` 返回消息定位（会话、时间、片段高亮）。
- 会话内搜索：附加 `conversation_id` 过滤。
- 搜索输入转义/限制长度；高亮片段通过 FTS snippet 或客户端匹配生成。
- 索引重建：后台任务，分事务执行，展示进度。

### 8.2 筛选与附件浏览

- 按消息类型筛选：`message.category`、`attachment.kind` 等。
- 按时间范围：`message.create_time`。
- 按会话/发送者：`conversation_id`、`sender_username`。
- 附件列表：按会话或全局查询 `attachment` 联表 `message`，按 kind/时间筛选，点击预览/打开。
- JSON 中的特定高频筛选字段可加 generated column + index；低频仅用于显示。

### 8.3 中文分词说明

- FTS5 `trigram` 对 2 字以内短查询支持有限，可结合 `LIKE` 兜底或使用额外的 n-gram 分词方案；实现阶段用真实数据验证搜索体验并确定 tokenizer（架构上保留可替换搜索后端）。

---

## 9. 界面与交互架构

### 9.1 主窗口

- SwiftUI `NavigationSplitView`：
  - 左侧：账号切换（可选入口）+ 会话列表（头像、名称、最后消息摘要、时间；名称/摘要筛选；不显示未读数）。
  - 右侧：选中会话的消息时间线（虚拟化列表，按需加载历史分页），消息按类型渲染：文本、图片（缩略图/原图查看）、视频（播放器）、语音（播放 + 转写文本）、文件（图标/文件名/大小，点击打开或另存）、卡片/链接、系统消息、未知类型占位。
  - 顶部：搜索入口（全局/会话内）、附件/媒体筛选、同步按钮、设置。
- 打开文件：优先 `NSWorkspace` 打开 CAS 对应文件（避免破坏归档）；需另存时提供导出副本。

### 9.2 状态与引导

- 首次启动引导：
  1. 选择数据存储位置（默认本机）；
  2. 检测微信账号与密钥（必要时临时副本扫码）；
  3. 首次同步进度；
  4. 可选：设置数据密码、语音转写开关。
- 外置盘未连接：全屏/局部提示 + “重新连接”检测 + “修改存储位置”。
- 密码锁定：启动/切换账号时要求输入密码。
- 同步中：进度面板（当前阶段、会话、消息数、附件字节、取消按钮、日志可展开）。
- 错误中心：显示最近同步/备份错误与修复建议。

### 9.3 与核心层解耦

- UI 通过 `FigCore` 提供的查询 API/仓储层访问数据，不直接拼 SQL；
- 长任务通过异步任务管理（可取消、进度回调），避免阻塞主线程；
- 消息列表按会话 + 时间分页（keyset pagination），媒体按需异步加载缩略图。

---

## 10. HTML 导出设计

### 10.1 导出目录结构

```
<export-root>/<export-name>/
  index.html                     # 总索引：会话分组 + 各分页链接
  manifest.json                  # 机器可读的导出清单（可选/便于校验）
  assets/
    style.css
    app.js                       # 可选：图片灯箱/搜索等增强
  conv/
    <conversation-slug>/         # 每个会话一个目录（多人导出时）
      part-0001.html
      part-0002.html
      ...
  media/                         # 非内嵌媒体（视频/语音/大文件等，若采用相对链接）
  files/                         # 文件附件副本（相对链接下载）
  images/                        # 若选择“图片外链”模式则放这里；默认图片内嵌
```

### 10.2 页面内容与切分

- 每个会话的消息按时间顺序渲染为独立消息块；图片以 base64 `data:` 内嵌（默认），文件以相对链接指向 `files/` 副本，视频/语音提供相对路径的 `<video>`/`<audio>` 或下载链接。
- **切分算法**：
  - 以渲染后的实际字节数（含内嵌图片的 base64 大小与 HTML 包装）估算每条消息体积；
  - 顺序累加，达到 `page_size_limit`（默认 10MB，可配置 5/10/20MB 或自定义）前换页；
  - 不拆分单条消息；单条超过上限时独占一页并标记告警；
  - 分页边界同时考虑 UTF-8/HTML 完整性（消息级）。
  - 每页顶部/底部导航：上一页、下一页、返回索引、当前会话与页码范围；
- **index.html**：
  - 列出每个会话名称、消息数、时间范围、最后消息摘要；
  - 每个会话下直接列出所有分页链接（如“第 1 页（2024-01-01~2024-03-01）”）；
  - 单会话导出时 index 可直接呈现该会话的分页索引。
- 文本转义与安全：
  - 所有用户内容 HTML 转义；URL 仅允许 http/https/mailto 等白名单；文件链接相对路径且名称清洗；
  - 不执行消息内嵌脚本/事件属性。
- 导出模式可选：
  - `full`：含媒体/文件；
  - `text-only`：仅文本与占位；
  - 其他格式（TXT/JSON/CSV）复用现有 WeChatExporter 导出能力，从 fig.db 生成。

### 10.3 导出流程

- 读取 fig.db 选中会话（分页流式读取，避免一次性载入内存）；
- 流式写入页文件，实时计算大小；同时复制文件附件到 `files/`（重名去重/加哈希后缀）并登记；
- 大媒体复制到 `media/`（或生成相对链接）；
- 完成后写 `index.html`、`manifest.json`；可选再打包为 zip（普通 zip，用户自行选择是否加密/上传）。

---

## 11. 阿里云盘备份设计

### 11.1 备份配置

- 触发：设置页“立即备份”（全部已同步账号），以及“同步后自动备份到云盘”开关（默认关；开启时只备份本次同步有变化的账号）。
- 内容模式：
  - `full`（默认）：该账号整个数据目录，排除日志、临时文件、锁、可重建缓存（thumbs/、tmp/、缓存），排除凭据（Keychain 本身不在目录内）。
  - `db-only`：仅 `fig.db` 的一致性快照（含 schema/消息/附件元数据，不含媒体文件）。
- 命名：`fig-<accountID>-YYYYMMDD-HHmmss.zip`（时间取本地时区，避免重名可加序号或毫秒）。
- 临时包路径：默认数据根所在卷（外置盘场景写外置盘），可配置；上传成功并校验后删除临时包。
- 远端目录：默认 `/fig-backups/<accountID>/`，可配置根路径。
- 保留策略：每账号默认保留最近 7 份（可配置），上传成功后清理更旧文件；删除失败入队下次重试，不阻塞。
- 保序：仅在所有旧版清理完成后才视为备份完成？不，保留清理异步；至少保证新包上传成功后再记录并尝试清理。

### 11.2 构建与校验

1. **一致性快照**：
   - 对运行中的 `fig.db` 使用 SQLite Backup API 或 `VACUUM INTO` 生成临时一致性副本（WAL 已合入）；
   - 若无写入（同步未运行）可直接拷贝；但统一走快照 API 保证一致性；
   - `db-only` 模式即打包该快照。
2. **打包**：
   - 用标准 ZIP（ZIP64 支持大包）；
   - 开启数据密码保护时，ZIP 使用 AES-256 加密（WinZip AES），密码为用户数据密码（或备份时提示输入）；默认关闭则普通 zip；
   - 打包过程显示进度（文件数/字节）。
3. **校验**：
   - 读取 zip 中央目录并检查条目数/CRC（或完整解压校验）；
   - 记录文件大小与 sha256；
   - 校验失败则删除临时包并报错，不进入上传。
4. **上传**：
   - 分块上传（若 API 支持）/断点续传；显示上传进度与速度；
   - 失败按指数退避重试（含 429 限流处理：读取 Retry-After/退避）；
   - 上传成功后记录 `cloud_backup_record`，删除临时包，触发保留清理。
5. **清理**：
   - 列出远端目录，按命名模式筛选该账号 `fig-<accountID>-*.zip`，按时间排序保留最新 N 份；
   - 删除更旧文件；失败写入 `cloud_delete_queue`，下次备份/启动时重试。

### 11.3 阿里云盘接入

- 参考 `/Users/adam/devfolder/podcast_sync/modules/aliyun_client.py` 与 `token_sync.py`：
  - QR 扫码授权登录；refresh_token 轮换，必须持久化最新 token（存 Keychain；必要时在 config.db 存元数据），每次刷新后立即更新；
  - 按路径逐级查找/创建远端目录；同名处理按日期时间命名天然唯一；
  - 上传/删除遇到 429 做退避；封装为 `CloudDriveClient` 接口，便于未来扩展其他网盘（roadmap）。
- 实现方式（待技术选型确认）：
  - 方案 A：Swift 原生实现阿里云盘开放 API（推荐长期形态，免外部运行时）；
  - 方案 B：初期复用 Python + aligo 作为本地 helper 子进程（与 podcast_sync 同构，最快验证），后续替换。
  - 架构上接口隔离，不影响上层。
- 不做：云盘直接挂载为数据目录、云盘合并、iCloud。备份恢复/下载导入列为 roadmap。

---

## 12. 安全与隐私

- 所有数据仅保存在本地数据目录；仅备份功能会上传加密/普通 zip（由用户触发）。
- 微信 raw key、云盘 token 存 Keychain；日志禁止输出密钥/token/消息正文（敏感字段脱敏）。
- 临时解密快照位于本机缓存目录，权限 0700；同步结束清理（或按用户设置保留时间）。
- 临时微信副本抓密钥流程沿用现有做法：不改官方 App；完成后清理临时副本并重启官方微信；提示用户可能的风控风险。
- 导出/备份排除凭据；zip 临时包上传后删除。
- 密码保护开启时 DB 和媒体加密；内存中解密内容不落盘到明文临时文件（必要时使用受控临时文件并安全删除）。

---

## 13. 性能与规模

- SQLite：WAL、外键、合理索引、批量事务（每批 200–500 条消息）；避免长事务。
- 消息列表：keyset 分页（`(sort_seq, local_id)` 或 `(create_time, id)`），绝不 OFFSET 深翻。
- 附件：流式哈希/复制，小文件合并 I/O 批处理；缩略图异步生成并缓存。
- FTS：trigram 索引体积较大，需监控体积；支持重建；大库重建分批 + 进度。
- 外置硬盘：I/O 可能较慢，进度反馈明确；支持取消；空间预估与低空间预警。
- 同步只处理增量 + 回扫窗口；首次全量同步按会话/批次提交，可中断续跑。

---

## 14. 可靠性与恢复

- 数据库使用 WAL + 事务；每次启动检查 `PRAGMA quick_check/integrity_check`（必要时）。
- `.fig-lock` 防止并发写入；异常退出后启动时清理过期锁。
- 同步中断：最后提交批次之前的游标已保存，下次从未完成处继续；未完成附件重新排队。
- 导出中断：输出到临时目录/临时文件，完成后重命名；或允许重跑（导出目录内 manifest 标记完整性）。
- 备份中断：临时 zip 清理；不会产生半上传成功记录；下次重新打包。
- 迁移前自动提示/生成备份；迁移失败不破坏原库（迁移前复制或事务内执行）。

---

## 15. 复用 WeChatExporter 的具体映射

| WeChatExporter 现有能力 | fig 中的用法 |
|---|---|
| `SIPStatus`、`TempCopyKeyCaptureService`、`KeyCaptureService`、`wxkeycap.dylib` | 密钥获取：SIP 开启默认临时副本；SIP 关闭优先 LLDB/wx-cli，失败回退临时副本 |
| `CryptoService`、`DatabaseService`、`WxCliService`（key set/decrypt） | 解密 WeChat 数据库到暂存快照；校验 raw key；key_info/salt 处理 |
| `AppPaths` | 账号发现与目录识别，改为 fig 的账号发现模块 |
| `DatImageDecoder`、`WXGFTranscoder`、wx-cli media 命令 | 图片 .dat 解密/转码、语音 SILK→WAV、视频解密、hardlink 路径解析 |
| `VoiceTranscriber`（whisper.cpp） | 语音转文字，结果写入 attachment.transcription |
| `ImageOCRService`（Vision） | 图片 OCR，写入 attachment.ocr_text，可选进搜索 |
| `ChatExporter`、`EBookExporter`、`SingleFileExporter` 等 | 参考格式渲染与 PDF/文本导出逻辑；fig 新导出引擎以 fig.db 为数据源重写 |
| `ContactStore` / `Message` 发现逻辑 | 参考会话/联系人查询；fig 以 raw 优先的读取替换 |

---

## 16. 实施阶段建议（代码阶段再细化）

### Phase 0：项目骨架与配置
- 新建 fig Swift 项目/模块；配置存储（config.db）、数据根路径、外置盘检测、日志。
- 复用源模块整理为 `FigWeChatSource`（先不动原 WeChatExporter）。

### Phase 1：归档数据层与首次同步
- schema v1、迁移框架、CAS 存储。
- 账号发现、密钥获取（含回退）、解密快照。
- 会话发现、raw 入库、消息解析注册表（先覆盖文本/图片/语音/视频/文件/链接/系统/未知）、附件抓取、增量游标、append-only、多账号。
- CLI/最小验证界面跑通真实数据同步。

### Phase 2：浏览、搜索与媒体
- SwiftUI 主界面：会话列表、消息视图、图片/视频/语音/文件打开、筛选。
- FTS 搜索（全局/会话内）、附件浏览。
- 语音转写、OCR 接入（异步队列）、密码保护。
- 外置盘未连接/首次引导/设置页。

### Phase 3：导出
- HTML 导出（index + 分页 + 内嵌图片 + 文件链接 + 导航），TXT/JSON 等可选格式。
- 大数据量导出验证与性能调优。

### Phase 4：阿里云盘备份
- zip 构建/校验/AES-256 加密、进度、重试、保留清理、token 管理、QR 授权。
- 自动备份开关、备份记录与待删除队列。

### Phase 5：打磨与发布
- 错误恢复、迁移测试、升级兼容、打包/签名/公证（视分发方式）、文档。
- Roadmap：云盘恢复导入、导出筛选增强、其他格式/网盘。

---

## 17. 风险与待确认项

1. **微信版本/密钥链路变化**：微信升级可能改变 PBKDF2/LLDB 符号/表结构；需版本检测、清晰报错、可更新解析器与密钥策略。
2. **临时副本抓密钥的风控风险**：需在 UI 明示并确保不修改官方 App、及时清理；用户可取消。
3. **媒体类型覆盖**：视频/表情/语音/小程序卡片等类型多；先按类型注册表逐步补齐，未知类型不丢数据。
4. **WAL 与一致性**：微信运行中数据库有 WAL；需复制/解密含 WAL 的一致视图（wx-cli 修补或 SQLite backup），否则可能漏最新消息。
5. **密码保护范围**：DB 加密易实现，媒体文件加密与性能/恢复需在 Phase 2 评估；若不启用则明文 CAS。
6. **阿里云盘接入方式**：原生 Swift 实现 vs Python helper，Phase 4 前做小验证（官方 API 变动、限流、分片上传）。
7. **大库搜索性能与索引体积**：FTS5 trigram 索引大，需在真实数据量上验证并准备替代分词方案。
8. **导出 >10MB 单消息**：整条消息不拆分，超大单条（如长视频内嵌）应避免内嵌媒体、改用外链或独占页并提示。
9. **fig 数据目录放在 exFAT/网络卷**：SQLite 在非原生文件系统的锁/WAL 行为需限制或警告；建议外置盘使用 APFS/HFS+。
