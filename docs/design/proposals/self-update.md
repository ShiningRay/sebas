# 主程序自动更新：版本化安装、受控重启与可恢复切换

> 状态：**accepted**（2026-12-23 定稿）；实现进度以 M13 期子卡为准。
> Tracking：[Proposal #1112](https://github.com/ShiningRay/sebas/issues/1112)。
> 期子卡：[#1140](https://github.com/ShiningRay/sebas/issues/1140)；工作包 #1141–#1145。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1112#issuecomment-7996705079)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1112#issuecomment-7957056441)。
> 复用契约：[插件层](../spec/12-plugin-layer.md) §12.5/§12.8（先验后换、迁移边界）、
> [应用根目录](sebas-home.md) §2（`~/.sebas` / `SEBAS_HOME`）。
> WBS：[m13-self-update.md](../plan/wbs/m13-self-update.md)。
> 修订记录：2026-12-23 初稿，按研判评论勾选项定稿并排入 M13 · v0.11.0。

## 1. 背景与事实边界

2026-12-23 在 `origin/main` 复核，提案列出的现状约束全部成立：

- `src/platform/cli/cli.cr` 的 `run` 只有 `version` / `gateway` / `tui` / `setup` /
  `plugin` / `crashwrite` / `mcp` / `accounts`，没有 `update`，也没有 `supervisor`；
  `plugin upgrade` 只作用于插件包。
- gateway 的常规终止路径经 `Process.on_terminate` 调 `gateway.shutdown` 后 `exit(0)`，
  没有「为升级而重启」的独立退出码。
- `src/platform/supervisor/supervisor.cr` 监督账号 fiber（健康/park），不持有主进程生命周期。
- `.github/workflows/release.yml` 的 Windows 包复制 `bin/sqlite3.dll`，只替换 EXE 会版本错配；
  release 矩阵只有 ubuntu 与 windows，macOS 腿自 2026-12-22 暂停。
- `src/platform/store/schema_migrations.cr` 的 `SchemaMigrator` 依 `PRAGMA user_version`
  只向前应用 `(当前版本, 尾版本]`，无 down 迁移。
- 插件层已确立「先写独立版本目录并校验，staged 不改指针，显式 activate 才原子换指针」与
  「禁止代码回滚而数据留在不兼容新 schema」（§12.5/§12.8）；主程序更新沿用同一套语义词汇。
- 应用根由 `HomeResolver` / `PathContext` 固定（默认 `~/.sebas`，`SEBAS_HOME` 覆盖）；
  admin IPC 已有 hello token 认证绑定连接（`src/admin/ipc/`）。
- `Gateway#run` 先 `ipc.listen`、`http.listen`、`supervisor.start_all`，再恢复重放与
  启动触发扫描、消费总线；ready 闸可挂在监听之后、消费与触发之前。

## 2. 目标与非目标

目标：

- 为显式登记的用户级受管安装提供可恢复的主程序升级链路，手动与自动更新复用同一状态机。
- 检查、下载、验签、暂存、排空、重启、ready、提交、失败/回滚各有明确持久状态；失败不破坏
  当前可用版本，不形成无限重启循环。
- gateway 优雅排空后以专用退出码 75 表示「升级重启」；监督器从目标版本目录启动并保留受控
  启动参数；新版 ready 后才提交 `current`。
- 只有清单明确声明兼容时才自动回退旧二进制；不兼容或未知时停止并告警，不伪装回滚成功。
- 自动检查可开、自动应用默认关且需显式 opt-in；更新能力不注册为 Agent 工具或聊天斜杠命令。

非目标：

- 安装器、系统级安装与提权、OS 服务注册（systemd/launchd/Windows Service 配置）。
- 固定监督器自身的自动更新（Q6=B，后续提案）；外部 apply helper。
- 自动恢复 SQLite 数据库备份；在 WAL 运行中复制数据库文件。
- Web 或远程写侧、把更新能力开放为 Agent 工具/斜杠命令。
- 恢复 macOS 发布腿；在无对应平台资产时下载其他架构资产替代。

## 3. 裁决记录

Maintainer 指令「通过 #1112，排 M13」；版本目标 v0.11.0、`order: 13`、`track: main`
经单独确认。研判评论 Q1–Q6 按 Maintainer 勾选项定稿：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | 常驻监督器 + OS 服务管理器 | `sebas supervisor` 承载 pending/current、退出码与 ready；OS 服务管理器负责机器启动与异常恢复 |
| Q2=A | 签名更新清单 + 内嵌公钥 | Release 发布签名清单；客户端内嵌信任公钥环；WP1 先做算法与库的 Crystal 可行性验证 |
| Q3=A | 仅用户级受管安装 | 只更新带 `install.json` 标记且可执行文件位于受管根版本目录的实例；系统级与提权不做 |
| Q4=A | 自动检查可开、自动应用默认关 | opt-in 后仅 stable、空闲与维护窗口执行；major/prerelease 需另行显式确认 |
| Q5=A | 清单声明 schema 与回退边界 | `db.target_schema` 与 `db.rollback_ok_to`；仅明确兼容才自动回退，否则停下告警 |
| Q6=B | 固定监督器协议 | 首期只自动更新 `versions/` 下的 gateway 版本；监督器自更新另案 |

## 4. 受管安装布局与登记（WP1）

### 4.1 受管根与标记

- `<managed-root>` 默认 `<home>/managed`（`<home>` 即 `HomeResolver` 解析的 `~/.sebas`
  或 `SEBAS_HOME`）；`SEBAS_MANAGED_ROOT` 可覆盖，取值须为绝对路径，测试可注入。
- 登记标记为 `<managed-root>/install.json`，字段闭集：
  `schema_version=1`、`install_id`、`root_kind="user"`、`protocol=1`、`created_at`。
- 可更新资格逐条检查，任一不满足即拒绝并给出明确拒绝码：标记存在且合法、`root_kind` 为
  `user`、运行可执行文件规范化后位于 `<managed-root>/versions/<semver>/`、`current.json`
  存在且 `install_id` 一致；POSIX 下受管根与标记不得 group/world-writable（Windows 不伪造
  ACL 校验）。拒绝码：`unmanaged_install`、`unsupported_install`、`insecure_permissions`、
  `state_corrupt`、`unsupported_platform`、`unsupported_channel`。
- 创建受管安装（写标记、初始 `versions/<version>/` 与 `bin/` 入口）不属于本期；可由分发
  文档指导手工布置或后续安装器完成。未登记目录、源码 checkout 与手工放置的二进制一律拒绝。

### 4.2 目录布局

```text
<managed-root>/
├── install.json
├── bin/sebas(.exe)              # 固定 supervisor 入口（Q6=B：本期不自动替换）
├── versions/<semver>/           # 完整发行包：sebas[.exe]；Windows 同目录含 sqlite3.dll
└── updates/
    ├── current.json             # 已确认版本（current）
    ├── pending.json             # 目标版本、阶段、尝试次数与错误摘要
    ├── launch.json              # 受控启动元数据（白名单参数 + 绝对 cwd）
    ├── lock                     # 更新与阶段转换互斥
    └── staging/<attempt-id>/    # 临时下载与解包；仅 version 冒烟可执行其中二进制
```

- Windows 必须整包切换：`versions/<semver>/` 内 `sebas.exe` 与 `sqlite3.dll` 来自同一发行包。
- 平台矩阵：`linux_x86_64` 与 `windows_x86_64` 可用；macOS 与其他架构返回
  `unsupported_platform`，不下载替代资产。

## 5. 更新协议状态与清单（WP1）

### 5.1 状态机

```text
idle → checking → staged → draining → restarting → verifying → active（清理 pending）
                                  └──────────────→ failed / rolled_back / blocked_schema_incompatible
```

`pending.json` 的 `phase` 取闭集：`staged` / `draining` / `restarting` / `verifying` /
`failed` / `rolled_back` / `blocked_schema_incompatible`；`active` 以清理 `pending.json` 表示。

### 5.2 持久文件

`current.json`：`schema_version`、`install_id`、`version`、`platform`、`asset_sha256`、
`db_target_schema`、`confirmed_at`。`pending.json`：`schema_version`、`attempt_id`、
`target_version`、`target_platform`、`manifest_sha256`、`asset_sha256`、`db_target_schema`、
`db_rollback_ok_to`、`phase`、`attempts`、`max_attempts`（默认 2）、`error`、`updated_at`。
`launch.json`：`schema_version`、`cwd`（绝对）、`args`（仅白名单参数，见 §7.1）。

### 5.3 原子写与并发

- 所有状态写入用同目录临时文件 → flush/fsync → 原子 rename 替换；读者不看到半写文件。
- 缺省的 `pending.json` / `launch.json` 视为不存在；已存在但非法 JSON 或未知键一律
  `state_corrupt` fail-closed，不猜测恢复。
- `updates/lock` 为单实例互斥（独占创建 + 属主记录）；更新、阶段转换与清理在锁内进行；
  崩溃遗留锁仅在确认属主进程已不存活时回收。

### 5.4 更新清单与签名

Release 资产新增 `sebas-update-manifest.json` 与 detached `sebas-update-manifest.json.sig`
（base64 单行，签名为清单原始字节，不重新序列化）：

```json
{
  "schema_version": 1,
  "protocol": 1,
  "version": "0.11.0",
  "channel": "stable",
  "key_id": "ed25519:<指纹>",
  "alg": "ed25519",
  "db": {"target_schema": 42, "rollback_ok_to": []},
  "assets": [
    {"platform": "linux_x86_64", "name": "sebas-linux-x86_64.tar.gz",
     "url": "https://github.com/ShiningRay/sebas/releases/download/v0.11.0/...",
     "size": 12345678, "sha256": "..."},
    {"platform": "windows_x86_64", "name": "sebas-windows-x86_64.zip",
     "url": "https://github.com/ShiningRay/sebas/releases/download/v0.11.0/...",
     "size": 12345678, "sha256": "..."}
  ]
}
```

- 字段闭集，未知键、缺字段、未知 `protocol` 一律拒绝。
- 信任公钥环内嵌于客户端构建（`src/platform/update/` 的常量表），`key_id` 精确命中才验签；
  未知 `key_id`、无签名、错签、篡改清单一律拒绝。私钥只在 CI secret，绝不入库。
- 算法可行性：WP1 必须先验证 Crystal + OpenSSL 的 Ed25519 签名/验签可行性并落 spec；不可行
  则改用 ECDSA P-256 + SHA-256（`alg` 随清单声明），不得退化为无签名或自实现密码学。
- `db.target_schema` 为迁移器尾版本；`db.rollback_ok_to` 列出允许在本次迁移后重新激活的旧
  版本，默认空数组（= 不允许自动回退），仅 schema 评审后显式声明。

### 5.5 版本、渠道与降级

- 清单 `channel` 必须等于请求渠道（首期仅 `stable`）；不匹配返回 `unsupported_channel`。
- SemVer 比较：目标低于当前为隐式降级，拒绝（`downgrade_not_allowed`）；相同为 no-op。
- prerelease 版本默认拒绝；major 升级默认仅可手动确认，自动应用默认排除两者，需显式开关。

### 5.6 配置 `update` 块

```yaml
update:
  channel: stable               # 首期仅 stable
  auto_check: true              # 自动检查默认开
  auto_apply: false             # 自动应用默认关，需显式 opt-in
  check_interval_minutes: 1440  # 15–10080
  drain_timeout_seconds: 120    # 5–900
  allow_major: false
  allow_prerelease: false
  maintenance_window:           # 可省略；省略表示不限定时间窗
    start: "03:00"
    end: "05:00"                # 本地时间 HH:MM；start > end 表示跨午夜
```

装载期校验区间/枚举/时间格式，失败整体拒绝并保留旧配置；无 `update` 块时保持既有行为。

## 6. 更新获取、校验与暂存（WP2）

- 发布源：默认读取 GitHub Release 最新非 prerelease 的 `sebas-update-manifest.json` 与
  `.sig`；URL 可注入供测试。仅 HTTPS，重定向至多 5 次且不得降级为 HTTP。
- 限额与超时：清单 ≤ 64 KiB、资产 ≤ 256 MiB；连接 10s、单次读取有界、总时长 10 分钟。
- 顺序固定：先验签清单原始字节 → 解析并校验字段/版本/渠道 → 选择本平台资产 → 下载 →
  核对 `size` 与 `sha256` → 解包 → `version` 冒烟 → 落 `versions/<semver>` → 写
  `pending.json`（`phase=staged`）。任一失败清理 staging，不触碰 `current.json`。
- 流式解包：条目 ≤ 512、展开字节 ≤ 384 MiB；拒绝绝对路径、`..`、符号链接/硬链接/重解析点、
  大小写重名；压缩炸弹边解压边累计超限即中止。目标包根须含 `sebas`（Windows 为
  `sebas.exe` 且同目录 `sqlite3.dll`）。
- 冒烟：在 staging 中以无配置副作用方式运行 `version`（超时 15s），输出须匹配
  `sebas <target_version> (`；不符或超时失败。
- 落盘幂等：`versions/<semver>` 已存在且摘要相同则幂等复用，不同摘要拒绝覆盖
  （`version_conflict`）；`pending.json` 处于非终态时拒绝新一次 apply（`update_in_progress`）。

## 7. 监督器、排空与 ready（WP3）

### 7.1 `sebas supervisor` 与启动参数

- 固定入口 `bin/sebas supervisor` 接受 `--config`/`-c PATH`、`--env-file PATH`、
  `--no-env-file`；未知参数退出 2（`unsupported_arguments`）且不启动子进程。
- 启动时把白名单参数与绝对 cwd 原子写入 `launch.json`（覆盖旧值）；不记录环境变量值、
  token 或凭据。子进程以记录的 cwd 启动 `<managed-root>/versions/<version>/sebas[.exe]
  gateway <args>`，环境仅追加受监督标记 `SEBAS_SUPERVISED=1`。
- 选版：无 pending 用 `current.version`；`pending` 非终态按 §8 恢复；`current.json` 缺失
  或损坏则 fail-loud 不启动任何 gateway。

### 7.2 退出码 75 与排空

- 仅受监督 gateway 收到认证 IPC 控制命令 `update.drain_for_update`（且存在合法 staged
  pending）时进入 `draining`：关闭准入闸（拒绝新入站与新 turn）、停止触发扫描与调度派发，
  有界等待在途 turn/run（`update.drain_timeout_seconds`），随后走既有 `Gateway#shutdown`
  路径并退出 75。未受监督实例返回 `not_supervised`，不退出 75；普通 INT/TERM 仍退出 0。
- 超时未结束的在途工作按既有持久恢复语义留给新版重放/恢复，不丢账本与幂等键。
- 监督器仅当子进程退出 75 且 `pending.phase=staged` 时切版本：原子置
  `phase=restarting`、`attempts+1` 后启动目标版本；非 75 的非零退出不切版本，原样上报退出码。

### 7.3 ready 与 current 提交

- 目标版本 gateway 启动且存在 pending 时：打开数据库并完成迁移成功 → 原子置
  `phase=verifying`（表示数据可能已触碰）→ 启动 IPC 与 HTTP（若启用）→ ready 校验：
  IPC 响应且报告版本等于 `target_version`、数据库打开与迁移成功、HTTP 监听就绪。
- 校验全过才原子写 `current.json` 并删除 `pending.json`；此后才继续重放、恢复调度与消费
  总线/触发扫描——**ready 前不接收入站**。任一校验失败退出非零，不写 `current.json`。
- 渠道连接不作为 ready 前置；其恢复沿用既有重放语义。

## 8. 失败、回滚与崩溃恢复（WP3）

- 尝试上限 `max_attempts=2`（首次 + 一次重试），计数存 `pending.json`，重启后延续。
- 未触碰数据（从未进入 `verifying`）即失败：保留旧 `current`，清理本次尝试；次数耗尽置
  `failed` 并恢复旧版本服务，直到新一次显式 apply。
- 已进入 `verifying` 后失败：仅当清单 `db.rollback_ok_to` 含旧版本时自动回退旧二进制，
  置 `rolled_back` 并记录原因；不包含或未知则置 `blocked_schema_incompatible`：停止启动
  新旧版本、告警并等待人工恢复，不伪装回滚成功。
- 回滚进程不等于撤销外部副作用；恢复动作继续服从既有安全恢复与未知效应语义。首期不自动
  恢复 SQLite 备份。
- 监督器重启/机器重启：`staged` 直接以目标版本启动（无需排空）；`restarting`/`verifying`
  且未超限时重试目标版本；超限或终态按上两条处理；`blocked_schema_incompatible` 持续停机
  告警直到人工处理。
- 崩溃注入点：下载中、写 pending、旧进程退出、新进程启动、ready、提交 current 六点分别注入，
  均须有界收敛不循环。告警以日志 + 持久状态（`update status` 可读）表达。

### 8.1 落地注记（WP3 #1143）

WP3 已按 §7–§8 落地：`sebas supervisor` 参数白名单（`--config`/`-c`、`--env-file`、`--no-env-file`，未知/缺值/冲突退出 2 `unsupported_arguments`）与绝对 cwd 原子写 `launch.json`，子进程以 `SEBAS_SUPERVISED=1` 启动 `<managed-root>/versions/<version>/sebas gateway <args>`；
退出码 75 仅由受监督且存在 staged pending 的 gateway 在认证 IPC `update.drain_for_update` 排空后发出（普通 INT/TERM 仍 0）；监督器只在子进程退出 75 且 pending 为 staged/draining 时置 `restarting`、`attempts+1` 并启动目标版本，非 75 的非零退出原样上报；
ready 闸在 Gateway：目标版本启动时关准入闸并置 `verifying`，监听 IPC/HTTP 后校验 DB 打开与迁移（`PRAGMA user_version` 与 `db_target_schema` 对账）、IPC `system.health` 报告版本一致、HTTP 监听可达，全过才原子写 `current.json` 并清 `pending.json`，任一失败抛 `state_corrupt` 非零退出、不写 current；
失败分类：未触碰数据（`restarting`）耗尽置 `failed` 回旧版，已进入 `verifying` 仅当 `db_rollback_ok_to` 含旧 `db_target_schema` 才置 `rolled_back` 回退旧二进制，否则 `blocked_schema_incompatible` 停机告警；尝试计数跨重启生效，重启恢复含 `current.version == target_version` 的提交后崩溃窗口清理。

## 9. 管理入口与自动更新策略（WP4）

- CLI：`sebas update status [--json]` 只读本地状态投影（不联网）；`sebas update check`
  拉取并验签清单比较版本，不下载资产、不写 current/pending；`sebas update apply` 复用 §6
  暂存，再在受监督 gateway 可及时经认证 IPC 请求排空，不可达则报告 `staged`（下次监督器
  启动生效）。退出码：0 成功/已最新；1 拒绝或不可用；2 用法错误；3 需人工处理。
- 自动策略：gateway 内自动检查 fiber 按 `check_interval_minutes` 运行（`auto_check` 默认
  开）；仅 `auto_apply=true` 时评估应用，且须同时满足 stable 渠道、空闲（无在途 turn/run 与
  collecting 批）与维护窗口（若配置）；major/prerelease 默认拒绝，需显式开关。自动应用只
  复用同一暂存与排空路径。
- 管理面：共享服务 `update.status` 只读投影，IPC 与 admin HTTP 均需认证；排空控制命令仅
  IPC 认证通道可用，不挂 HTTP。更新能力不注册为 Agent 工具、不注册聊天斜杠命令、无 Web 写侧。
- 日志、状态与错误摘要不得包含环境变量值、token 或凭据。

### 9.1 落地注记（WP4 #1144）

- **CLI**：`sebas update status [--json]` 只读本地投影（`updates/current.json` / `pending.json` /
  `last_check.json`，不联网不写盘，损坏状态 `state_corrupt` 退出 3）；`check [--json]` 拉取签名清单
  验签后比较版本（不下载资产、不写任何状态文件）；`apply [--json]` 复用 WP2 `Stager` 暂存，受监督
  gateway 可及时经认证 IPC `update.drain_for_update` 请求排空，不可达/未受监督报告 `staged`
  （下次监督器启动生效），pending 为 `blocked_schema_incompatible` 时退出 3。
  退出码：0 成功/已最新、1 拒绝或不可用、2 用法错误、3 需人工处理。
- **自动策略**：`AutoPolicy.evaluate` 纯函数逐闸判定——auto_apply 默认关、stable 渠道、非 major/prerelease
  （除非显式 allow_major/allow_prerelease）、空闲（无在途 turn/run 且无 collecting/sealed/queued 批）、
  维护窗口 HH:MM（含跨午夜）；gateway 自动检查 fiber 按 `check_interval_minutes` 运行（`update` 块存在
  且 `auto_check` 开；检查结果写 `updates/last_check.json` 投影），仅各闸全过才复用同一暂存与排空路径。
- **管理面**：`update.status` 只读共享服务（`Admin::Service::UpdateView` + `platform/update/StatusProjection`）
  经认证 IPC 专有帧 `update.status` 与认证 HTTP `GET /api/v1/update.status` 双传输同形暴露；
  不进命令 manifest 基线（不新增 Agent 工具、不注册聊天斜杠命令、无 Web 写入口）；排空控制仍仅认证 IPC。

## 10. 发布清单与签名产物（WP5）

- `.github/workflows/release.yml` 在打包后生成并签名更新清单：版本从 tag 与 `src/version.cr`
  交叉核对（不一致即失败），`channel` 由 tag 是否 prerelease 决定（首期客户端拒绝非
  stable），`db.target_schema` 从构建产物的迁移器尾版本读取（单一事实源，不手工维护），
  `db.rollback_ok_to` 显式发布输入且默认空；资产 URL/size/sha256 由流水线实测填入。
- 签名私钥仅经 CI secret 注入，仓库无任何私钥；客户端内嵌公钥（WP1 定义）的更新与轮换流程
  写入文档：先在内嵌环加入新公钥并随版本发布，再切换签名密钥，旧公钥保留到无受支持版本使用；
  spec 只使用夹具密钥。
- 验收须用两平台真实 Release 包走完整链路（含 Windows `sebas.exe` + `sqlite3.dll` 整包
  切换与运行中文件锁），并以夹具/故障注入补齐边界；证据与未实测清单写入
  `docs/design/review/m13-gate.md`。

### 10.1 落地注记（WP5 #1145）

- `release.yml` publish job：checkout tag → 从 Linux 构建产物 `crashwrite` 建库读
  `PRAGMA user_version` 得 `db.target_schema` → `scripts/release_manifest.rb` 生成闭集清单
  （tag/`src/version.cr` 交叉核对、`channel` 由 tag prerelease 决定、资产 `url/size/sha256` 实测、
  `rollback_ok_to` 默认空）→ `openssl pkeyutl -sign -rawin`（CI secret `UPDATE_SIGNING_KEY`）签名
  并自验 → `dist/sebas-update-manifest.json{,.sig}` 随 Release 上传。
- 信任公钥内嵌与轮换流程见 `docs/design/spec/10-security.md` §10.14.4；夹具密钥验签回归见
  `spec/platform/update/release_manifest_spec.cr`。
- E1–E16 证据映射与未实测清单（真实 Release 包全链、六类进程级崩溃注入、Windows 实机文件锁等）
  见 `docs/design/review/m13-gate.md`。

## 11. 契约回写清单

实现期随包回写：`docs/design/spec/09-admin-protocol.md`（`update.status` 与排空控制命令）、
`docs/design/spec/10-security.md`（清单签名、信任公钥与日志脱敏）、`docs/design/design.md`
§13 目录结构（`src/platform/update/`）与 §14 路线图、`docs/design/plan/wbs/README.md`、
`CHANGELOG.md`。文档引用用 §锚或路径，不用行号。

## 12. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | 受管标记 + 版本目录布局可判定；源码 checkout、未登记目录、非 user root、缺 current 均按拒绝码拒绝 |
| E2 | 清单验签先于解析与资产下载；无签名/错签/未知 key_id/篡改清单/未知字段一律拒绝 |
| E3 | 降级拒绝、同版本 no-op、prerelease 与 major 默认拒绝、渠道不匹配拒绝；macOS 与未知架构返回 unsupported 且零下载 |
| E4 | 下载限额与超时生效；sha256/size 不符拒绝；绝对路径、`..`、链接、大小写重名、压缩炸弹流式拒绝；同版本不同摘要不覆盖 |
| E5 | `version` 冒烟一致才写 pending(staged)；不符/超时清理 staging 且不写 pending |
| E6 | current/pending/launch 原子写；损坏状态 fail-closed；并发更新互斥；进程与机器重启后状态一致 |
| E7 | 监督器只启动版本目录内 gateway；`--config`/`-c`、`--env-file`/`--no-env-file` 与绝对 cwd 原样保留；未知参数拒绝；无 env 值/凭据入库或入日志 |
| E8 | 仅受监督 gateway 因排空请求退出 75；普通 INT/TERM 仍 0；监督器只在 75 且 pending staged 时切版本，非 75 崩溃不切 |
| E9 | 收到排空请求后停止新入站与触发，在途有界等待后按既有持久恢复语义关闭，期间无新任务进入 |
| E10 | ready 判定（DB 打开+迁移成功、IPC 响应且版本一致、HTTP 监听就绪）通过才写 current 并清 pending；ready 前不接收入站；失败不写 current |
| E11 | 未触碰数据的失败保留旧 current、清理尝试并有界重试；耗尽后恢复旧版本服务，不改变 current |
| E12 | 已触碰数据且清单 `rollback_ok_to` 含旧版本时自动回退并记录 rolled_back；不满足时不得回退 |
| E13 | schema 不兼容或未知时停止启动并告警（不伪装回滚成功）；重启后保持停机告警直到人工处理 |
| E14 | 六类崩溃注入点（下载、写 pending、旧进程退出、新进程启动、ready、提交 current）均有界收敛不无限重启；尝试上限跨重启生效 |
| E15 | `update status/check/apply` 行为与退出码符合契约；自动应用默认关，opt-in 后受 stable/空闲/窗口/major/prerelease 闸约束；不注册为 Agent 工具或斜杠命令；未认证访问被拒 |
| E16 | Release 生成并签名清单（key_id、size、sha256、target_schema、rollback_ok_to）；Linux 真实包全链与 Windows EXE+DLL 整包切换通过；日志/状态无秘密；证据归 m13-gate.md |

## 13. 工作包切片（M13）

| WP | 工作包 issue | 估时 | 契约 | 主要验收 |
|---|---|---|---|---|
| WP1 | #1141 受管安装与更新协议模型 | 3–5 pd | §4–§5 | E1、E2 消费侧、E3、E6 静态 |
| WP2 | #1142 更新获取与暂存 | 3–5 pd | §6 | E2 全链、E4、E5 |
| WP3 | #1143 监督器与受控重启 | 5–8 pd | §7–§8 | E6 跨进程、E7–E14 |
| WP4 | #1144 管理入口与自动更新策略 | 3–5 pd | §9 | E15 |
| WP5 | #1145 Release 签名清单与期级验收 | 2–4 pd | §10、§12 | E16，复核 E1–E15 |

五包串行（WP1 → WP2 → WP3 → WP4 → WP5），合计 16–27 pd；期子卡 #1140 只聚合不代替依赖边。

## 14. 风险与未验证

- **算法可行性未实测**：Crystal + OpenSSL 的 Ed25519 支持需 WP1 先验证；不可行按 §5.4 回落
  ECDSA P-256，不得取消验签。
- **真实发布源未实测**：GitHub Release API 限流、资产重定向与 CDN 行为在实现期用真实 Release
  验证；夹具不能冒充真实发布包。
- **Windows 行为未实测**：运行中 EXE/DLL 文件锁、进程信号与子进程回收须在 Windows 实机留证；
  POSIX 信号语义不能直接外推。
- **schema 边界依赖发布声明正确**：`rollback_ok_to` 误报会造成旧代码读新 schema；默认空数组
  与发布评审兜底，但真实迁移组合需逐版本核对。
- **崩溃与断电**：六类注入点以进程级注入覆盖；真实掉电与磁盘写缓存语义未实测，依赖原子 rename
  与 fsync 契约。
- **空闲与维护窗口口径**：空闲判定与时间窗口按本文落地值实现，真实负载下的误触发/漏触发需
  WP5 记录未验证项。
