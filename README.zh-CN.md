# WeDB

[English](README.md) | [简体中文](README.zh-CN.md)

一款原生 macOS 数据库客户端，支持 **PostgreSQL**、**MySQL**、**MariaDB**、**SQLite**、**ClickHouse**、**MongoDB**、**Redis** 和 **Elasticsearch**，基于 SwiftUI + AppKit 构建。

![Platform](https://img.shields.io/badge/macOS-14%2B-blue)
![Swift](https://img.shields.io/badge/Swift-6-orange)
![License](https://img.shields.io/badge/license-MIT-green)

![WeDB 界面截图](docs/screenshot.jpg)

## 构建与运行

需要 **macOS 14+**（Sonoma 及以上）与 **Xcode / Swift 6**。

```bash
scripts/build-app.sh            # 构建 Release 包 -> dist/WeDB.app
open dist/WeDB.app
# 或安装到应用程序目录：
cp -R dist/WeDB.app /Applications/
```

开发调试也可以直接运行 `swift run WeDB`。

### 打包与签名说明

- `scripts/build-app.sh` 默认使用本地临时签名（ad-hoc，`codesign --sign -`）并按当前主机架构编译。支持通过环境变量定制：
  - `UNIVERSAL=1`：构建 `arm64 + x86_64` 通用二进制
  - `VERSION=x.y.z`：指定应用版本号
  - `SIGN_IDENTITY="Developer ID Application: ..."`：使用 Apple Developer ID 签名
- 如果从 GitHub Releases 下载了未公证的 `.app` 包而被 macOS Gatekeeper 拦截，可以清除隔离属性或从源码自行构建：
  ```bash
  xattr -cr /Applications/WeDB.app
  ```
- 由于 ad-hoc 签名每次重新构建都会改变签名哈希，升级未正式签名的版本后，macOS 钥匙串可能会重新弹窗询问是否允许访问已保存的密码。

## 功能特性

**连接管理**
- 原生内置 8 种主流数据库引擎（零外部运行时依赖）：**PostgreSQL**、**MySQL**、**MariaDB**、**SQLite**、**ClickHouse**、**MongoDB**、**Redis**、**Elasticsearch**（兼容 OpenSearch）
- 支持连接分组、颜色标签、只读模式、连接超时以及 SSL/TLS 模式（禁用 / 优先 / 必需 / 完全验证）
- SQLite 支持本地文件浏览/新建以及 `:memory:` 内存库
- 密码存储在 macOS 钥匙串中（可选，也可选择每次连接时输入）；粘贴 MongoDB URI 时会自动剥离其中的密码并存入钥匙串，不落盘明文
- 粘贴连接 URL 快速填充表单（支持 `postgresql://`、`mysql://`、`mariadb://`、`sqlite://`、`clickhouse://`、`mongodb://`、`mongodb+srv://`、`redis://`、`rediss://`、`elasticsearch://`）
- 测试连接、复制连接、复制连接 URL（不含密码）、JSON 导入/导出连接
- 支持同时打开多个连接，每个连接拥有独立的标签页

**对象浏览与结构管理**
- 侧边栏树形结构：数据库 › 模式（Schema）› 表 / 视图 / 集合 / 索引 / Redis 键，显示估算行数（或 Redis 键类型）并支持实时筛选
- 右键菜单：查看数据 / 结构 / DDL、查询模板、重命名、清空、删除对象、新建/删除数据库或模式、新建表 / 集合 / 索引 / Redis 键
- 可视化表结构编辑（带实时 SQL 预览）：添加 / 修改 / 删除列、创建 / 删除索引（SQL 与 MongoDB）、添加 / 删除外键约束以及可视化建表

**数据编辑器**
- 分页表格（每页 50–5000 行），点击列头排序，支持 SQL `WHERE` / MongoDB 筛选与投影 / Redis 筛选 / Elasticsearch 查询字符串或 JSON DSL
- 单元格内联编辑、新增 / 复制 / 删除行、设为 `NULL`、新增行保留服务端 `DEFAULT`
- 修改先暂存高亮，可预览待执行 SQL，按 `⌘S` 在单个事务中提交或一键放弃
- 长文本与 JSON 值查看/编辑器（支持格式化 / 压缩）
- MongoDB 与 Elasticsearch：支持文档新增 / 编辑 / 复制 / 删除（MongoDB 支持 Shell 语法及原地保留 BSON 类型修改字段，Elasticsearch 支持 JSON 文档管理）
- Redis：按类型（String / Hash / List / Set / ZSet / Stream）直观浏览与内联编辑键值、设置 TTL、新建键或清空 DB
- 支持「按此值筛选」、复制行为 TSV / JSON / SQL INSERT
- 支持将符合当前筛选条件的全部数据导出为 CSV、TSV、JSON（MongoDB 为 Extended JSON）、SQL INSERT、Markdown

**查询编辑器**
- 语法高亮（SQL 方言、MongoDB Shell、Redis 命令、Elasticsearch DevTools HTTP + JSON）、行号、自动缩进、查找栏（`⌘F`）、对象名与关键字补全（`Esc` 或 `⌃Space`）
- `⌘↵` 执行光标所在语句/命令/请求（或选中内容），`⇧⌘↵` 执行整个脚本，`⌘.` 取消查询
- 单次脚本支持多结果集与消息列表，报错时定位到具体失败语句
- `EXPLAIN` / `EXPLAIN QUERY PLAN` 执行计划按钮、数据库 / Schema 切换，`USE db` 与 Redis `SELECT` 自动同步上下文
- 支持 MongoDB Shell 语法、Redis 多行命令（`GET`、`SET`、`HGETALL`、`SCAN`、`INFO` 等）及 Elasticsearch DevTools 请求（`GET /index/_search\n{ ... }`、`POST`、`PUT`、`DELETE`）
- 支持打开与保存 `.sql` / `.js` / `.redis` / `.http` 文件

**数据库备份与恢复**
- 原生内置覆盖全部 8 种数据库的备份与恢复（无需安装 `pg_dump` / `mysqldump` / `mongodump` 等外部命令行工具），支持对象勾选、实时进度、随时取消与可选 Gzip（`.gz`）压缩
- SQL 数据库（PostgreSQL、MySQL、MariaDB、SQLite、ClickHouse）：按外键依赖拓扑排序生成 `.sql` 备份，支持勾选表/视图、结构/数据开关、`DROP` 与事务包裹，以及 PostgreSQL 序列自动同步
- SQLite：除 `.sql` 脚本外，还支持通过 SQLite 在线备份 API 生成一致性热备份二进制快照（`.sqlite`）与在线恢复
- MongoDB（支持无损 BSON 类型的 `.jsonl` Extended JSON Lines 与 `.js` Shell 脚本，含集合选项与索引）、Redis（`.redis` 命令脚本，精确保留毫秒级 `PTTL`）、Elasticsearch（`.ndjson` 索引设置/映射 + Scroll 全量文档导出与 `_bulk` 批量恢复）

**其他**
- 表与视图 DDL 查看与导出
- 服务器活动：查看当前会话与运行中的操作，支持自动刷新与终止会话
- 查询历史：按连接筛选与搜索，双击重新打开（`⇧⌘Y`）
- 设置项：每页行数、单次查询最大行数、编辑器字号、危险操作二次确认
- 原生支持 English / 简体中文，可在设置或「显示 › 语言」中实时切换（默认跟随系统）

## 数据位置与安全

- Bundle ID：`dev.wyai.wedb`
- 连接配置与查询历史：`~/Library/Application Support/WeDB/`（文件权限 `0600`）
- 密码存储：macOS 登录钥匙串，服务名 `dev.wyai.wedb.connections`
- 安全说明与漏洞反馈方式详见 [SECURITY.md](SECURITY.md)。

## 已知限制

- 暂不支持 SSH 隧道与客户端 TLS 证书。
- MongoDB 的只读模式由客户端侧校验实现；在生产环境中请始终使用数据库服务端分配的只读账号。

## 开发与测试

```bash
swift test                       # 单元测试（SQL 分割、Mongo Shell 解析、BSON、导出器、URL 解析等）
python3 scripts/check-l10n.py    # 校验每个 L("…") 均有中文翻译并检查漏包裹的 UI 文案
```

使用 Docker 一键启动本地测试库并运行驱动冒烟测试：

```bash
docker compose up -d
swift run wedb-smoke
docker compose down -v
```

UI 文案以英文书写并包裹在 `L("…")` 中（模板占位符使用 `{0}`、`{1}`），简体中文翻译位于 `Sources/WeDBCore/L10n/Zh+*.swift`。

Debug 构建内置了自动化 UI 巡检脚本：设置 `WEDB_AUTOTEST=<输出目录>`（可配合 `WEDB_SUPPORT_DIR` 隔离数据目录、`WEDB_AUTOTEST_LANG=zh-Hans` 测试中文界面），应用将驱动真实模型完成操作并输出窗口截图与 PASS/FAIL 日志。

更多贡献规范请参阅 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 致谢

本项目依托 Swift 开源生态构建，感谢 [PostgresNIO](https://github.com/vapor/postgres-nio)、[MySQLNIO](https://github.com/vapor/mysql-nio)、[MongoKitten](https://github.com/orlandos-nl/MongoKitten) 与 [SwiftNIO](https://github.com/apple/swift-nio) 等优秀开源项目。完整依赖协议列表见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。

## 开源协议

WeDB 基于 [MIT License](LICENSE) 开源。
