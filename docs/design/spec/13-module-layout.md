# design.md §13 目录结构与模块划分

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§12](12-plugin-layer.md) ｜ 下一节：[§14](14-roadmap.md)

## 13. 目录结构与模块划分（src/ 布局草案）

```
src/platform/
  cli/                     # 命令行入口（setup 初始化 / gateway 起 / 账号管理 / 审批）
                           # hooks_command.cr / hooks_secret_command.cr / hooks_cli_wiring.cr：
                           # `sebas hooks secret set|delete|rotate <name>`（M12.2-WP1 #1026）——
                           # stdin 读 secret、不回显、不依赖 gateway；vault 经 HookSecretStore 写
                           # hooks/<name>/secret；CLI 接线按 mcp token 同口径解析 data_dir
                           # cli_errors/redact/args/context/output/help/ipc/ipc_command.cr：
                           # M12.5-WP1 #1055 CLI 核心——PathContext/HomeResolver 同源发现、SEBAS_* 环境、
                           # 双模输出/--jq/--input 冲突、0–6 退出码与 stderr JSON、--verbose 帧脱敏与 `sebas ipc` 逃生门
                           # cli_p0_{model,runner,catalog,events}.cr：M12.5-WP2 #1056 P0 命令树（§4.1 39 条/13 组
                           # flag→payload、认证透传服务端单源、events.subscribe 有界收口/NDJSON/断连退 3）
                           # cli_p1_catalog.cr：M12.5-WP3 #1057 P1 agents.get/agents.create CLI 扩展（复用 P0Runner）；
                           # accounts_command.cr：accounts list 双模统一输出（TTY TSV / 非 TTY JSON / 无 gateway 兜底）
                           # admin/tui/client.cr 增 token/discovery_reader/connect_timeout/request_outcome（旧调用兼容）
                           # first_run_setup.cr：gateway / tui 解析出的配置不存在时直接进入
                           # setup 向导（无 TTY 仍拒绝）；gateway 提交成功后继续启动，tui 退出
                           # gateway_fork.cr：/fork 斜杠全链（M10.6-WP1/WP2 #987/#988）——
                           GatewayFork::ForkSlash 参数闭集解析单点（纯函数）、handle_fork_slash_command 判定顺序
                           （归档→授权→参数→会话态→受理）与 spawn 异步派发；fork_id 取号函数单点——Orchestration::Fork::Executor.fork_id_generate（受理回执与执行器同形状，run 可选注入）
                           # topic_prefix.cr：turn 前缀组装——最近 N 段摘要列表 + open 段原文，
                           # 无 sealed 段 / 分身退回现状（M4x-TopicSeg-WP3 #541；契约 §5/§7.2）
                           # gateway_topic.cr：turn 边界 token 触发 apply_turn_boundary_token_trigger（M11.6-WP2 #981：
                           # 每 turn 取快照、调 TokenTrigger.evaluate、经 SegmentSealer 封口并返回 changed 供 WP3 重建首轮；
                           # 失败 warn 或竞态后按新状态）与 attach_usage_calibration / usage_samples 接线（#982）；
                           # usage_calibration.cr：UsageCalibration::Samples 进程内按会话键样本表
                           # （TokenTrigger::Calibration{model, ratio}、ratio 夹取 [0.5, 4.0]；M11.6-WP3 #982）；
                           # gateway_commands.cr：/new 的 seal_new_segment 经共用 SegmentSealer 封口并传
                           # source=new/event_id（#981）；M12.8-WP1 #1160 删除旧独立成功行，只留 Store 统一 info
                           # gateway_hooks.cr：wire_run_end_compaction 把 run 终态封口挂到 Engine 第二回调，
                           # evaluate_run_end_compaction 取 Config::CURRENT 快照做适用判定并调 RunTerminalSealer
                           # （每次评估记一条日志、异常只 warn；M11.7-WP2 #1213）；handle_hook_submission 登记按
                           # workflow.agent 取 agent（不再写死 main，#1213）；M12.2-WP2 #1027 的
                           # wire_hook_handler 同时注入 HookPolicy/HookHmac 验签/audit 回调，并按当前注册表取策略
                           # （M12.2-WP3 #1028 增 per-hook 限流/计数器装配、重载重建桶、非回环 mode=none 告警）
                           # identity_candidate_provider.cr：GatewaySecrets.default_provider 候选装饰器——
                           # fallback 命中时按该候选 Resolution 改写 system 首段身份块 Model/Provider（#1215）
                           # gateway_mcp_client.cr：M12-WP2 #1017 MCP generation 装配——init_mcp_runtime、
                           # prepare/commit 候选 RuntimeSnapshot、旧代 seal/drain/stop、workflow agent Executor
                           # 投影；Gateway.shutdown 先 seal 并 drain/stop，不读取 CURRENT 拼装 MCP 工具
                           # gateway_mcp_admin.cr：M12-WP3 #1018 共享 Commands#mcp_view（IPC/HTTP 同一实例，无第二份目录）；
                           # gateway_turn.cr：agent_turn ReAct 装配；gateway_context.cr：M12.7-WP3 #1156 ContextHistory+TurnRuntime 每轮接线与宿主转换
                           # gateway_inbound_raw/sweep/drops.cr：M12.3-WP2/WP3 #1039/#1040 admission accepted 且原件存在
                           # 写 inbound_raw 索引（失败只 warn）；同步+周期（默认 1h）sweep；仅 email no_binding/admission_rejected
                           # 写 inbound_drops 元数据（下一轮系统提示一次性展示）
                           # gateway_notices.cr：M12.6-WP2 #1066 notice 内部投递（admit_notice 只认 @config.agents/archived，
                           # 统一 scheduling.admit+kind=notice；run_notice_batch intent 三明治/去重/collab_hops=0 无回投）；
                           # gateway_notices_admin/notice_health.cr（#1067/#1068）：NoticesService 读当前 @config、HealthMerger+100ms flush+wake 停止；
                           # gateway_cli_messages/messages_admin.cr（#1058）：messages.send admission 走 inject_cli（缺省键 touch），仅落会话转录不出站
  config/                  # 配置加载、schema（宏生成账号样板与校验，§4.2）；reload 管线（先验后换+Atomic 换引用，§11）
                           # schema.cr：CompactionConfig#token（CompactionTokenConfig：enabled / ratio / context_window /
                           # threshold_tokens / models；模型块仅 context_window / threshold_tokens；M11.6-WP1 #980）；
                           # loader.cr validate_compaction 校验 ratio∈(0,1)、窗口/阈值正整数、models 键非空；
                           # agent_manifest_mapper.cr 同步闭集校验 AMF compaction.token（#980）
                           # identity 块（M11.8-WP1 #1215）：schema.cr IdentityConfig/IdentityInjectConfig；loader.cr 原始 YAML
                           # 校验未知键/类型/time 枚举；agent_manifest_mapper.cr 同步闭集映射 AMF identity.inject
                           # context 扩展点（M12.7-WP1 #1154）：schema.cr ContextConfig（builder/compactor/on_error/budget_tokens）；
                           # loader.cr raw/typed 校验 + 插件 registry/plugins.dir provides/capability 选择；mapper AMF context
                           # MCP Client 配置（M12-WP1 #1016）：schema.cr McpConfig#servers /
                           # McpClientServerConfig / McpClientAuthConfig；loader.cr validate_mcp_client_raw
                           # （未知键/类型/必填/静态 URL/token_ref）与 validate_mcp_client（预算/stdio/HTTP/auth），
                           # cwd 相对配置目录解析并固定；mcp_client_validation.cr 静态 URL/IP 范围与 env 白名单常量
                           # inbound_raw 原件留存（M12.3-WP2 #1039）：inbound_raw_config.cr
                           # InboundRawConfig（enabled 默认 false / max_message_bytes 默认 26_214_400，校验 1..67_108_864 字节 /
                           # retain_days 30 1–365）与 InboundRawConfigValidation（Strict 原始 YAML+
                           # typed 范围校验）；loader.from_content 校验失败保旧配置
                           # paths.cr：~/.sebas / SEBAS_HOME 与配置内相对路径解析（#274，M5.0-WP3）
                           # duration.cr：配置时长串解析（30m/2h/90s；M4x-TopicSeg-WP2 #540）
                           # notices_config.cr（M12.6-WP3 #1067）：NoticesConfig（enabled/health_window_ms/source_cooldown_ms/
                           # max_targets/max_body_bytes）与 Strict 原始 YAML/typed 范围校验；热更新 invalid 保旧
  bus/                     # 事件总线：有界 Channel + 账号上下文路由（AccountEvent.previous_kind 尾置可选，M12.6-WP4 #1068）
                           # inbound_sanitize.cr：M12.3-WP3 #1040 InboundSanitize.text/optional 与
                           # Bus::InboundSanitize.message（非法 UTF-8→U+FFFD，合法字节逐字节不变；Bus、
                           # schedule/前台 admission、Gateway#process_message、Transcript 落库与命令解析共用）
  supervisor/              # 账号监督器：fiber-per-account、退避重连、健康上报（health 转换事件带 previous_kind，M12.6-WP4 #1068）
  process_registry.cr      # 进程登记表：平台级进程元数据（id/source/state/pid/owner/时间戳），
                           # spawn→running→finished 事件 + 最近 50 条已结束环，不持输出
                           # （M8.5-WP1 #587；契约 command-execution.md §7）
  store/                   # SQLite(WAL) 持久层：会话/任务/账本/审批/承诺提醒/持久调度/外部镜像 + FTS5
                           # inbound_raw_store.cr：M12.3-WP2 #1039 inbound_raw 索引与文件生命周期——
                           # INBOUND_RAW_SCHEMA_V24（inbound_raw 表 + (session_key,received_at) 索引）、
                           # InboundRawFiles（<data_dir>/inbound_raw/<sha256(event_id)>.eml 0700/0600 原子写、
                           # 限界路径校验、附件解出）、Store#record_inbound_raw/insert/inbound_raw_for_session；
                           # inbound_raw_sweep.cr：M12.3-WP3 #1040 Store#sweep(now, retain_days=30, orphan_age=24h)
                           # 返回/记录 rows/files/dirs/orphan/temp/missing/failure 计数；v25 inbound_raw_tombstones
                           # （event_id 主键 + swept_at）墓碑使已清理项 message.raw 回 raw_unavailable；
                           # inbound_drops_store.cr：v25 inbound_drops 表与 (session_key,notified_at) 索引、
                           # 元数据读写/未通知查询/一次性 notified_at 标记（仅 email 丢弃）
                           # store.cr：SCHEMA 幂等建表 DDL + COMMITMENTS_SCHEMA_V2/WAKE_SCHEMA_V3/
                           # TODAY_SCHEMA_V5/EXTERNAL_MIRROR_SCHEMA_V6；schema_migrations.cr：
                           # SchemaMigrator schema 版本化迁移（PRAGMA user_version 有序前推，每版本单事务回滚，
                           # M5.1-WP1；契约 time-semantics-storage.md §6）；commitments_store.cr：
                           # 承诺与提醒四表仓储（九态转移矩阵单一入口，M5.1-WP2）；wake_store.cr：
                           # wake_schedules/occurrences 仓储（原子 claim 恰一胜，M5.1-WP3）；
                           # run_recovery_store.cr：outcome_unknown 标记读写（终态保护，M5.1-WP4）；
                           # external_mirror_store.cr：外部日历/TODO 只读镜像与 ExternalLink 四表仓储
                           # （六类元数据分列存储、五元组复合主键禁 UID 归并、RawSnapshot 原文留存，M6.1-WP1）；
                           # topic_segment_store.cr：话题段仓储——session_topic_segments 表（TOPIC_SEGMENT_SCHEMA_V12）与
                           # 开段/锚点封口/取段；开段与封口各自同事务维护 sessions.status 的 dormant⇄active；
                           # M12.8-WP1 #1160 seal_topic_segment 增可选 source/event_id（成功统一 info，失败不记）；
                           # M4x-TopicSeg-WP1 #539；契约 topic-segment-compaction.md §3/§4/§10；topic_segment_view.cr（M12.10-WP1 #1168）：模型工具与管理面共用段列表/定位/范围夹取/计数原语；
                           # topic_segment_compaction.cr（M12.7-WP4 #1157）：封口事务内摘要元数据校验/前序 summary hash 链/
                           # compaction memo/成功审计行写入；context_audit_store.cr + context_audit_methods.cr：v26 只向前迁移
                           # context_turn_audits / session_compaction_audits 与规范化上下文审计/压缩审计读写（幂等+hash 冲突拒绝）；
                           # session_query_store.cr：sessions.list 会话行/单行/隐式 active 行查询（SessionQueryRow），M12.8-WP2 #1161
                           # 增 sealed_segment_count/last_sealed_at（session_topic_segments 按 session_key 聚合 sealed COUNT/MAX，
                           # 无段 0/null，复用既有索引前缀，不新增覆盖索引；WP3 #1162 验收见 `docs/design/review/m12-gate.md` M12.8 段）
                           # search_text.cr：会话检索文本规范化纯函数（CJK 单字预切分入库、查询转带引号短语 AND、
                           # 不透传 FTS5 语法；M11.5-WP1 #971，契约 transcript-full-text-search.md §4.2）
                           # transcript_search_store.cr：会话全文索引原语（TranscriptSearchStoreMethods：
                           # index_transcripts / index_transcripts_batch 事务批量写、search_transcripts 范围过滤
                           # 与 transcripts 真值校验、transcript_search_cursor 游标与格式版本、reset 重建、GC 前缀删；
                           # M11.5-WP1 #971 / WP2 #972，契约 §4.1/§4.3–§4.5）；notice_store.cr：广播持久化仓储
                           # （NOTICE_SCHEMA_V23：broadcasts / broadcast_deliveries，M12.6-WP1 #1065）；store.cr 的 search_memory 缺省排除
                           # kind='session'、index_memory 按 key 删除限定 kind（#971）
  keys/                    # 凭据 keyring / 静态加密（§10.2）；vault 落盘为同目录
                           # temp + fsync + rename（0600，M4x-Setup-WP1 #557 收口原子性）
                           # hook_secret_store.cr：per-hook webhook secret 存取助手（M12.2-WP1 #1026）——
                           # 固定命名空间 hooks/<name>/secret，允许 name 含 `/`，get/set/delete/rotate
                           # 与空值/空名拒绝；rotate 要求条目存在并即时覆盖（无宽限窗）；M12.2-WP2 #1027 增 current（经 Vault#current reload!+get 锁内串行读盘上当前值）
                           # hook_hmac.cr：M12.2-WP2 #1027 HMAC-SHA256 签名/时间窗/头形态/等长补零常量时间比较
                           # 原语；vault.cr 增 Vault#current 与 EncryptedFileVault 锁串行 reload/get 原子读
  update/                  # 自更新协议模型（M13-WP1 #1141；契约 self-update.md §4–§5）：managed_root.cr 受管根闭集判定、state_store.cr updates/ 状态唯一读写（原子替换＋目录锁互斥）、version.cr SemVer、ed25519.cr EVP 验签（可行性落 spec/10-security.md §10.14）、manifest.cr 清单验签先于解析与 UpdateDecision；（M13-WP2 #1142，§6）fetcher.cr 仅 HTTPS 精简客户端（重定向≤5/不降级/限额硬失败/三层超时）、release_source.cr 默认 GitHub latest 与注入源、archive.cr 流式安全解包（tar 自解析拒链接；zip 永不建链接）、stager.cr 固定顺序编排与幂等落盘；（M13-WP3 #1143，§7–§8）supervisor_contract.cr 白名单参数与 launch.json、supervisor_state.cr pending 阶段推进/启动决策/回滚分类、supervisor_runtime.cr 常驻监督器退出分类与信号转发；gateway_update_gate.cr（src/platform/cli/）ready 闸与排空控制，认证 IPC 专有帧 update.drain_for_update；（M13-WP4 #1144，§9）status_projection.cr 本地只读投影、checker.cr 验签清单比较版本、auto_policy.cr 自动应用策略矩阵、auto_updater.cr 自动检查/应用执行器、applier.cr 手动应用编排；update_command.cr（src/platform/cli/）update status|check|apply、src/admin/service/update_view.cr 与 IPC/HTTP update.status 只读适配；（M13-WP5 #1145）Release 清单生成与签名流水线（`.github/workflows/release.yml`、`scripts/release_manifest.rb`）与夹具密钥验签回归（`spec/platform/update/release_manifest_spec.cr`）、门禁证据 `docs/design/review/m13-gate.md`
  setup/                   # 初始化事务核心（M4x-Setup-WP1 #557；契约
                           # proposals/interactive-setup.md §2/§4/§5）：非秘密答案 schema
                           # （answers.cr）、YAML AST 结构化合并且保留无关配置（document.cr）、
                           # 暂存区与提交标记（staging.cr）、data_dir 级排他锁含崩溃接管判据
                           # （lock.cr）、筹备→暂存→校验→发布→补偿的提交事务（transaction.cr）
                           # 与逆序补偿/原子写（rollback.cr）、compare-and-restore 崩溃恢复
                           # （recovery.cr）、会话级锁与启动快照（session.cr）。终端问答已落地
                           # （M4x-Setup-WP2 #558）：ui.cr（行式提问 + 隐藏输入）、wizard.cr
                           # （六步状态机与退/取消/EOF）、hidden_input{,_windows,_posix}.cr；
                           # `sebas setup` 入口在 cli/setup_command.cr，非交互 JSON 属 WP3。
                           # 外部渠道凭据引用已落地（M4x-Setup-WP4 #560）：
                           # channel_accounts.cr 定三类账号的字段/凭据名闭集与 keyring 引用，
                           # 事务侧多密钥写入并逐条 compare-and-restore。
                           # 提交后的下一步提示在 next_steps.cr
                           # （M4x-Setup-WP3 #559）：只打印用户要自己执行的 gateway/TUI 命令，
                           # 不启动常驻进程、不监听端口；gateway 首次启动接续时不再提示重跑
                           # gateway 命令，TUI 等其余下一步保留
src/channels/
  base.cr                  # abstract ChannelAdapter（start/stop/send + account 维度）
  common/                  # markdown 转换器【A8】、token_provider【§5.3】、限流桶
  email/                   # adapter.cr / imap_client.cr / smtp_client.cr / reconnect_backoff.cr / mime.cr
                           # （mime.cr：M12.3-WP1 #1038 纯 Crystal MIME 解析与正文渲染，契约 §5.2；
                           # M12.3-WP2 #1039 增 Mime.inspect_document 原件视图（AttachmentData/PartSummary/
                           # RawDocument、html/text 回退）；adapter 持 inbound_raw 快照并在推进游标前写 raw、
                           # 留存成功才附 event_id/message.raw 提示；Gateway 启动/热更新/账号新建与轮换同快照
                           # M12.3-WP3 #1040：ImapClient RFC822.SIZE 预检（超限/缺失只取头字段生成头部占位、
                           # 不发 BODY.PEEK[]）；adapter 连接/轮询传入 inbound_raw.max_message_bytes 快照
                           # 退避 §5.4；gmail_api.cr 为备选，未实现）
  wecom/                   # aibot_longconn.cr / app_callback.cr / crypto.cr（自实现 AES-CBC）
  lark/                    # ws_longconn.cr / webhook.cr
src/routing/
  binding.cr               # 路由表（most-specific，纯函数 + 快照原子替换）
src/sessions/
  context_history.cr       # M12.7-WP2 #1155：完整历史/话题段取数边界（不提前 .last(window)，WindowSlice 显式丢弃范围；load_topic 摘要+open 段原文）
  search/transcript_indexer.cr  # 会话全文检索后台索引器（M11.5-WP2 #972，契约 transcript-full-text-search.md
                                # §4.3/§4.6）：独立 supervisor 子树（start/stop；周期 1s、单批 500 行/50ms 预算、
                                # 批间 20ms 让出、失败退避封顶 60s、格式版本不等重建、drain 同步追平）；gateway 在
                                # wire_compaction 装配，run 启动 / shutdown 与 IdleSealer 同停 / reload 复用实例
  compaction/               # 话题段压缩（M4x-TopicSeg-WP1/WP2 起；M11.6 #980–#982 配置与触发；M11.7 #1213 终态封口）：
                            # settings.cr：Settings.resolve（配置链/token 阈值，默认 enabled=true / ratio=0.8 / context_window=32000 / 阈值 25600；#980）；
                            # token_estimate.cr：TokenEstimate 唯一估算实现（文本/列表/消息；旧 IdleSealer/LLMCompactor/RequestMetrics 委托，#980）；token_trigger.cr：TokenTrigger 判定（四条件与锚点取 open 段倒数第二条；#981）；
                            # segment_sealer.cr：SegmentSealer 共用封口过程（闲置/token//new/run 终态四路，CompactionRunner → compactor → commit seal_segment；前后复核 open 段 id，冲突抛 SealConflict；#1213 可选 min_tokens；#981；#1160 透传 source/event_id；#1157 透传 CompactionOutcome/元数据与审计）；
                            # run_terminal_sealer.cr：RunTerminalSealer 五步（无 open 段返回/空段跳过/小段无摘要直封/共用封口出摘要/锚点取快照最后一条原文 id；#1213，契约 compaction-run-terminal-seal.md §4.4）；Result{outcome, segment_id}；
                            # idle_sealer.cr / llm_compactor.cr / compactor.cr：闲置扫描 supervisor（30s；#1160 scan debug scanned=N sealed=M，封口 source=idle）、LLM 摘要器（成功 info model/input_entries/input_chars/summary_tokens，截断 info 保留）与 SessionCompactor / CompactionRunner 协议；
                            # context_compactor{,_support,_runner}.cr（M12.7-WP4 #1157）：CompactionRuntime/BuiltinCompactor/CompactorSnapshot/CompactionOutcome 契约运行时、插件 seam、on_error 有界回退与失败审计、CompactionRunner#run_compaction（before→runtime→宿主 commit→after）；
                            # lifecycle/archive_compaction.cr（#1157）：归档压缩同运行时，摘要转写行与成功审计同事务（不半写）；lifecycle/lifecycle.cr 的 GC 归档导出 M12.10-WP2 #1169 改 v2 信封（schema_version=2/transcripts+id 映射/segments 12 字段闭集，open 已封口）
src/agents/
  agent.cr                 # Agent 实例（大脑：人格+记忆+会话库+工具集+模型）
  identity_prompt.cr       # M11.8-WP1 #1215：IdentityFacts 单一投影、IdentityPrompt.build 身份块纯函数、
                           # Identity::Settings 配置继承与 fallback 候选身份改写（契约 agent-identity-prompt.md §4–§6）
  context/                 # M12.7-WP1 #1154：contract.cr ContextBuilder/SessionCompactor 契约类型/错误码/宿主校验；
                           # settings.cr 配置继承（默认→顶层 context→agents.<id>.context），context_contract.cr 入口
                           # M12.7-WP2 #1155：builtin_builder.cr 内置尾部窗口/扩窗与不可删段；token_budget.cr 宿主估算/预算/审计；bounded_retrieval.cr 有界检索限额/超时/缓存与 Q3 策略；memory_retrieval.cr FTS5 适配；M12.7-WP3 #1156：turn_runtime.cr 每轮快照/失败回退/冲突审计、agent_execution.cr 逐轮执行；M12.7-WP4 #1157：turn_audit{,_verify}.cr 规范化上下文审计与重放
  self_config_view.cr      # M12.9-WP1 #1164：SelfConfigView 自身生效配置纯投影器（schema_version/agent_id、
                           # model/limits/tools/skills 四分区闭集与来源层；不读文件/ENV；契约 agent-config-self-view.md §4）
  agent_roster.cr          # M12.4-WP2 #1049：AgentRoster::Entry（id/display_name/category/tags）与
                           # entries(agents) 配置投影纯函数（按 id 字典序、无 registry/磁盘/会话 IO）；
                           # 模型工具 agents.list 与管理面 agents.list 共用四字段投影
                           # M12.4-WP3 #1050：prompt/render_prompt 紧凑名册纯渲染（32 条/4 KiB/64 标量截断/
                           # tags 8/净化/字节稳定；header `## Agent roster`、行
                           # `- id=… display_name=… [category=…] [tags=…]`；由 turn 配置快照驱动，仅生效面含
                           # agents.list 时注入；M12.4-WP4 #1051 文档回写）
  provider_secret_status.cr # M12.9-WP1 #1164：provider 密钥 configured|missing 共享判定（ProvidersView/SelfConfigView 共用）
  runtime.cr               # AgentRuntime：turn 轮次循环、provider 调用分流与 usage 校准出口（M11.6-WP3 #982）——
                           # on_usage(session_key, round, model, usage) 仅成功且 usage 到达时回调、异常只 warn；
                           # 装配 on_usage 或 metrics_sink 任一时走流式 consume_stream（仅 on_usage 用空 sink tracker，
                           # 不产生 TUI 指标事件），两者都未装配保持非流式 complete；last_usage_fallback_count 透出
  request_metrics.cr       # RequestMetrics：流式请求 tracker（usage / 成功 attempt model / fallback_count 归属回填，
                           # estimate_tokens 委托 TokenEstimate；M7.5-WP2 #452 + #980/#982）
  pool.cr                  # per-session worker 池（并发上限、会话分片队列）
  session/                 # 会话管理（键含账号维度；SQLite+JSONL 双写）【A4 升级】
  memory/                  # 五层记忆文件原语与配置（layer/store/sensitive/settings/injection/
                           # history/notes/notes_watcher/consolidator）：SOUL/MEMORY/USER/HISTORY
                           # 读写、启动注入、每日笔记 FTS5 索引与 LLM 巩固【A5】；管理面
                           # memory.* 服务在 src/admin/service/memory.cr + memory_entries.cr
  skills/                  # SKILL.md 机制【A7，升格为主要扩展通道】
  subagent.cr              # SubagentManager：ownership 找回 + 命名信号量（M3-WP3；
                           # DSL 面已移除【§8.2 #187】，内部构件待求助原语设计复用）
src/orchestration/
  dsl/                     # 触发→条件→动作 YAML 解析与校验；dsl.cr 的 CompactionPolicy / parse_compaction /
                           # Validator.validate_compaction 处理顶层 compaction.seal_on_run_end（缺省 true、
                           # 键闭集与布尔校验，disabled workflow 不校验；M11.7-WP1 #993，契约 §4.6）
                           # trigger_security.cr：webhook trigger.security 值对象 TriggerSecurity /
                           # TriggerRateLimit 与解析/纯校验（M12.2-WP1 #1026，契约 §4.1/§4.2）：mode
                           # none|hmac、容差 300s(1..3600)、rate_limit 默认 5/10，错误定位
                           # workflow.<id>.trigger.security.<field>
  engine.cr                # 持久 Task 状态机（效应三明治、phase checkpoint）；M11.7-WP2 #1213：run 起始登记
                           # register_run_session（Engine#start/#replay 在 run 行落库后、#resume_interrupted 续跑
                           # 段开头按适用判定 touch，失败只 warn）与终态单一出口 emit_run_terminal 的第二挂接
                           # on_run_terminal_seal（回执评估之后、异常隔离只 warn，不改变 run 终态/账本/回执）
  run_end_compaction.cr    # RunEndCompaction 纯函数适用判定（M11.7-WP1 #993，契约 §4.1/§4.2/§4.6）：
                           # UNATTENDED_TRIGGERS（cron/event/webhook/account）、HOOK_SESSION_KEY 形状、
                           # applicable? 四条件、seal_enabled?、agent_id（空回落 main）、internal_session?
  run_recovery.cr          # Run 恢复层（M5.1-WP4）：恢复裁决纯函数 + Run 结果三态
                           # （成功/失败/outcome_unknown）——effectful 中断（memo running）
                           # 不自动重放，走人工/下一检查点复核；复用 intent/checkpoint/
                           # lease/memo 既有基座，无新表（commitments-calendar-integration.md §5.3）
  evaluator.cr             # Checkpoint 评估器（M5.2-WP1）：到点不等于打扰——评估五选一
                           # （休眠/重排/提醒/审批/行动）+ 完成收口；同因同版本不重推、
                           # 升级四条件、跨版本 supersede（不变式 1）；
                           # 纯函数 evaluate + Applier 副作用面
  capture.cr               # 一句话捕获解析器（M5.3-WP1）：Outcome/Source/跟进依据
                           # 三件套，创建入口 T01–T04 定初始态（话术规则面）；
                           # capture_grammar.cr：确定性中文文法与墙钟换算底座
                           # （不接 LLM；DST 缺口拒绝转澄清不平移）；
                           # capture_clarification.cr：T07 补全重判 + Applier
                           # 入库/补全（needs_clarification 必带缺失字段与
                           # clarify_by，补全走 update 不新建）
  scheduler/               # persistent_scheduler.cr：持久调度器——窗口展开（稳定身份
                           # slot=inst:<utc>/gap:<wall>@<tz> 去重）、原子 claim、补跑策略
                           # skip/coalesce/catch_up（M5.1-WP3；替换进程内 cron 内存表）
  calendar/                # 外部日历/TODO 只读同步与重估层（M6.1–M6.3；契约 calendar-adapter-contract.md）：
                           # adapter.cr：ReadOnlyCalendarAdapter 五操作抽象 + 11 项三值 CapabilityMatrix
                           # （禁全字段写与双向同步）；http_transport.cr：可注入 HTTP 传输抽象与 LiveHttpTransport；
                           # sync_engine.cr：全量→增量→410 清游标重建、观测域内差集删除、partial_failure/unknown
                           # fail-closed 与 ChangeCoalescer 短时批量合并（只落镜像并派发评估触发，不改 Commitment）；
                           # ics_parser.cr：RFC 5545 无损解析器（折行/VALARM 隔离/未知属性/TimeSemantics 时区）；
                           # caldav_adapter.cr：CalDAV 只读适配器（PROPFIND/REPORT/multiget/ETag 冲突检测，M6.2-WP1）；
                           # google_calendar_adapter.cr：Google Calendar REST v3 只读适配器（syncToken 末页前推、
                           # 410 重建、watch 提示与过期重建、重复三层身份与原文无损、ETag 前提探测，M6.2-WP2；未真机验证标实验）；
# Google 的 `fetch_delta` 另有一条现实分支：格式非法的 syncToken 返回的是
# 400 `Invalid sync token value`（不是 410），同样映射为游标失效以触发全量重建；
# 其余 400 仍是未知错误（M6.9-WP3 真机实测，回归在
# spec/orchestration/calendar/google_sync_token_invalid_spec.cr）。
                           # microsoft_graph_adapter.cr：Microsoft Graph v1.0 只读适配器（calendarView/delta 时间窗绑定、
                           # To Do 独立资源建模、Immutable ID、系列/场次/例外不按 iCalUId 归并、订阅过期重建与 ETag/changeKey 探测，
                           # M6.2-WP3；未真机验证标实验）；
                           # revaluation.cr：外部变化→评估→重估链路（显式 ExternalLink 影响判定、准备窗与匿名忙碌容量重算、
                           # 失效未投递提醒撤销、默认锁定与涉及他人必确认、「旧计划→新建议→原因」三段展示，M6.3-WP1）；
                           # privacy_view.cr：隐私档裁切（跨账户默认 busy_only 禁透详情与纯忙碌容量窗口）、对象六元可观测性、
                           # 四失败态视图/管理面汇总与连接器停用服务（projection_policy 显式选择、不删本地意图，M6.3-WP2）；
                          # 停用与凭据失效分列：后者走 auth 退避可自愈，恢复入口 external.collections.restore（#524）
                           # connector.cr：MirrorConnector 值对象 + 作用域策略（provider 差异收敛在装配层，引擎不分叉）；
                           # sync_runner.cr：只读镜像同步驱动（列集合→白名单→sync_account→隐私档回写，整轮互斥、
                           # 唤醒合并、按代退出；契约 §9.13）；oauth_token_provider.cr：OAuth refresh_token 刷新器
                           # （缓存与过期、400/401/403 → AuthRevokedError、其余 fail-closed）
  triggers/                # cron【A10】/ event / webhook / 账号生命周期事件
  approvals/               # 审批节点（超时 deny、无人值守 deny、hardline）
  ledger.cr                # append-only 事件账本 + 预算记账
  collaboration/           # message_agent + loop guard【§8】；目标存在性只认配置真值：
                           # Gateway `build_collaboration_messenger` 注入 target_exists 回调读当前
                           # @config（M12.4-WP1 #1048；不再持有 AgentRegistry），deliver 经
                           # gateway_collaboration.cr 的独立 admission 分支（duplicate 视同受理）；
                           # 工具面由 GatewayDispatch#attenuated_registry 按 agent.tools.allow 裁剪
                           # （#185/#186，装配未接线即不可见）
  notices/                 # 公告广播核心（M12.6-WP1 #1065；契约 agent-broadcast-notices.md §5.2）：
                           # notices.cr/types.cr/errors.cr/admission.cr/broadcaster.cr——Broadcast /
                           # BroadcastDelivery / BroadcastReceipt、指纹与幂等/重试/聚合、确定性
                           # delivery_id、Targets 快照与上限校验；落库委托 notice_store.cr
                           # delivery.cr（M12.6-WP2 #1066）：notice 内部 Delivery 载荷——
                           # channel_type=notice/peer=system、agent:<to>:internal:notice:system、
                           # notice:<broadcast_id>:<agent_id>；content 首行与尾标记、payload 构造/
                           # 解析、UTF-8/控制字符清理，无 from_agent/expect_reply=false；health_merger.cr（M12.6-WP4 #1068）：健康过滤/窗口合并/冷却/注入时钟
src/tools/
  registry.cr              # 注册表【A9 升级：replay/risk 类型级字段、allowlist、脱敏】
  executor.cr              # ReAct ToolExecutor + Observer【A6】
  view_projection.cr       # M12.9-WP1 #1164：工具面只读投影共享原语（allow 归一化/来源与副作用词/Face 差集序列化；
                           # ToolsView 与 SelfConfigView 共用，契约 agent-config-self-view.md §4.4）
  config_view_self_tool.cr # M12.9-WP2 #1165/WP3 #1166：config.view_self 只读工具（四分区/默认摘要、无 agent_id，turn 身份派生与审计；WP3 验收见 spec 10 §10.13/m12-gate M12.9）
  agents_list_tool.cr      # M12.4-WP2 #1049 / WP4 #1051：agents.list 只读名册工具（Safe/Low/ReadOnly；每次读
                           # Config::CURRENT.get.agents，字段闭集 id/display_name/category/tags，按 id 升序；
                           # 无参数，非空 args invalid_args/Permanent；不进前台/只读子任务默认档）
                           # message_raw_tool.cr：当前会话原件只读工具 message.raw（M12.3-WP2 #1039，契约 §5.4）——
                           # 清单/结构/part 分页/单个附件解出，[UNTRUSTED_MAIL_RAW] 边界，当前会话隔离、
                           # FileWrite 自记账仅附件解出；不进 Reception::READ_ONLY_TOOLS，前台档/只读子任务默认排除
                           # M12.3-WP3 #1040：已清理 event_id 墓碑使 message.raw 返回 raw_unavailable
                           # topic_tools.cr：话题段取回只读工具 session.topics / session.topic_read
                           # （越权口径同 session.read；M4x-TopicSeg-WP4 #542，契约 §6）
                           # session_search_tool.cr：当前会话只读全文检索工具 session.search（M11.5-WP3 #973，
                           # 契约 transcript-full-text-search.md §4.4）：query ≤200 字符、limit 默认 10 上限 20、
                           # 范围固定 ToolContext#session_key（不符回 scope_denied）；executor.cr 的
                           # memory.search / memory.save 拒收保留 kind=session
  web/                     # 网页搜索与抓取工具面（M7.6，契约 web-search-fetch.md；
                           # 契约定案见 §4.2.2）：
                           # config.cr 值对象与纯函数校验（两个能力独立启用、默认关闭）、
                           # ip_literal.cr / transport_guard.cr 模型 URL 的私网与钉扎守卫、
                           # fetcher.cr / extractor.cr / cache.cr / web_fetch_tool.cr 为抓取链
                           # （M7.6-WP2 #482）；web_search_tool.cr / search_cache.cr 与
                           # search/provider.cr（抽象 + 规范化值对象）、search/searxng.cr
                           # （SearXNG JSON provider）为搜索链（M7.6-WP3 #483）。
                           # 两个能力共用 Config 快照与「按能力独立注册」的装配入口，
                           # 装配接线（executor.cr）尚不在已交付包内
src/providers/             # Provider 实例池 + 规格表【A1/A2】；crystal_llm_provider.cr 为
                           # crystal_llm 适配层（每实例复制独立 CrystalLLM::Context，多 agent
                           # 的 api_key/base_url 互不污染，LLM 异常统一转 Completion.error）
bench/                     # 运行基准 harness 与场景（M6.6，新增目录由 WP1 落地；不进入生产 DSL）
  results/                 # 经验收的摘要 JSON；逐事件样本只在固定基准机产物目录，不进 Git
  schema/                  # 版本化结果 schema 与验证入口（具体形状由 WP1 交付）
src/admin/
  service/mcp_view.cr     # MCP Client 只读管理视图（M12-WP3 #1018）：mcp.servers.list/get、
                          # mcp.bridge.tools.list、mcp.calls.get 单点实现；读当前 RuntimeSnapshot/
                          # Manager 状态、桥接投影与有界调用记录，不直读 SQLite/vault、不主动建连；
                          # 安全配置白名单摘要、有界脱敏 discovery_errors/错误、schema 摘要与可见性
  service/command_handlers/mcp_read.cr  # 四条 GET 命令 handler（registry 编译期发现，默认 token 认证）；
                          # 既有 mcp.tools.* Server Facade 帧不在 registry、语义不变
  service/inbound_drops.cr # M12.3-WP3 #1040：inbound.drops.list 只读服务（limit 1..200/session_key 过滤/元数据闭集，无正文）；
                           # command_handlers/inbound_drops.cr 默认需 token；IPC/HTTP 同源（M12.10 后基线 84 条，#1058 后 85 条）
  service/result.cr       # M12.5-WP3 #1057：Result 可选 code 稳定类别；command_handlers/agents.cr 增
                           # agents.get（GET，默认 token），IPC error 帧带 code、HTTP 响应形状不变（84 条基线）
  service/notices.cr      # M12.6-WP3 #1067：notices.broadcast/list 语义（Commands 84 条、IPC CAPABILITIES/HTTP 路由、默认 token）；command_handlers/notices.cr
                           # Gateway 注入 NoticesService（未注入 501）；参数闭集/幂等/409/limit/摘要详情，日志不含正文
  service/messages.cr     # M12.5-WP4 #1058：messages.send 语义（85 条基线、POST 默认 token、幂等 TTL300s/1024 LRU、审计无正文）；scheduling 增注入 source cli；CLI message send
  service/transcript_search.cr  # 管理面 sessions.search 服务层单点（M11.5-WP4 #974，契约 §4.4）：全局 /
                                # session_key / agent_id / 交集检索、参数校验、会话状态与摘录；IPC 与 HTTP 共用；service/sessions.cr 的 sessions.segments / sessions.read segment_seq 同源（M12.10-WP1 #1168）
  commitment_admin.cr      # 承诺与提醒管理面（M5.3-WP2 / M6.3-WP2）：命令闭集
                           # commitments.list/get/create/update/pause/snooze/
                           # complete/cancel、checkpoints/deliveries/reminders.list、
                           # today.view/dayend 与 external.objects.list/failures.list/
                           # connectors.disable——IPC/HTTP 双入口同一语义实现；
                           # 状态迁移只经矩阵入口，snooze 必须形成新时间或条件；
                           # create 的 needs_clarification 须带非空 missing_fields
                           # 与合法 clarify_by（#414），缺字段 400 而非撞 DB CHECK 500
  external_mirror_admin.cr  # 并入 CommitmentAdmin 的外部镜像可观测面（契约 §9.13）：external.collections.list
                           # （集合通道 + 驱动状态 + provider 验证标注，游标值与订阅 id 不出管理面）与
                           # external.sync.trigger（异步唤醒，未装配 503 / 未运行 409）；闭包由 gateway 注入
  ipc/                     # NDJSON 协议（hello/caps/8MiB 帧，autobot 713ed632 模式）+ reload 命令【§11】；session_archive.cr（M12.10-WP2 #1169）：SessionArchive v1/v2 解析、ArchiveDocument 段视图（段摘要+段范围原文定位）与 replay 兼容；M12.10-WP3 #1170 验收 spec 见 spec/admin/m12_10_wp3_acceptance_spec.cr 与 spec/sessions/lifecycle/m12_10_archive_acceptance_spec.cr
  http/                    # HTTP API + 回调面 + SSE；commitment_http.cr 承诺命令路由（token 闸后）；
                           # hook_auth.cr：M12.2-WP2 #1027 HookPolicy/HookAuthOutcome 值对象；server.cr
                           # 按策略分流 /hooks（hmac 验签/强制 Idempotency-Key/审计回调；none/legacy 保持原闸序）
                           # hook_observability.cr：M12.2-WP3 #1028 HookMetrics（per-hook token bucket 经
                           # RateLimiter、八计数器、非回环 bind 判定、只读 snapshot）；service 层
                           # command_handlers/metrics.cr + Commands#metrics_hooks 提供 IPC/HTTP 同源 metrics.hooks
  tui/                     # TUI：终端底座 termisu（MIT 零传递依赖，避开 AGPL 的 crysterm）+ 自写
                           # backdrop 适配层与 widget 层（M7.8 #579–#584）
src/mcp/                   # MCP 协议支持（M8.3）：protocol/transport/client/server/bridge；
                           # stdio + Streamable HTTP、OAuth 2.1、工具/资源/提示词桥接
                           # auth/client_token_ref.cr：Client token_ref `mcp/<server>/<alias>` 稳定别名
                           # 静态校验（不调用 TokenRef.parse，不丢 issuer/resource；M12-WP1 #1016）
                           # M12-WP2 #1017：client/manager.cr 每 server 监督 fiber/状态/目录/并发/调用记录；
                           # server_runtime.cr、runtime_snapshot.cr（generation prepare/commit/seal/drain）、
                           # auth/client_auth.cr + guarded_http.cr（bound ref/刷新一次/401 不退化为无鉴权）、
                           # transport/destination_guard.cr（连接时 DNS/IP/重定向护栏）、bridge 逐条隔离与
                           # 通用 resource/prompt 工具；tools/face.cr MCP 来源投影与 default-deny 精确 allow
src/plugins/               # 可选脚本层（§12）：manifest/包校验/registry、进程 runner、JSON-like 协议、
                           # 白名单 capability、精确 hook 索引、watchdog、版本生命周期 service
                           # M3-WP6（#18）：zip（流式限额读写）、package（白名单/穿越拒绝）、
                           # installer（状态机/原子指针/registry.json）、migration（排空/检查点不变量）、
                           # service（CLI+管理面统一命令面）、dev_watch（开发目录 watch）
                           # context_extensions.cr（M12.7-WP1 #1154）：provides/capability/llm hook 冲突选择校验
                           # context_{protocol,plugin_adapters,bridge,gateway_wiring}.cr（M12.7-WP5 #1158）：动作协议/宿主校验、builder/compactor 适配、有界 FTS5 capability、Gateway resolver 自动装配
```

**autobot 可复用件承接表**（A1-A10，autobot 笔记 §10）：

| 件 | 去向 | 改造点 |
|---|---|---|
| A1 Provider 抽象+规格表 | `src/providers/` | 单实例→实例池 |
| A2 HttpProvider 双格式适配 | `src/providers/` | 直接搬（超时/重试/429/错误兜底齐备） |
| A3 有界 Channel 总线模式 | `src/platform/bus/` | 加账号维度路由（B3 架构改造） |
| A4 Session JSONL | `src/agents/session/` | key 加账号维度（B4）；升级为 SQLite+JSONL 双写 |
| A5 Memory 双文件+巩固 | `src/agents/memory/` | 五层 Markdown（SOUL/MEMORY/USER/HISTORY/每日笔记）+ 启动注入/笔记索引/巩固；巩固改用 agent 绑定的 provider 实例 |
| A6 ReAct ToolExecutor+Observer | `src/tools/executor.cr` | 直接搬 |
| A7 SKILL.md 机制 | `src/agents/skills/` | 升格为主扩展通道（B6 缓解） |
| A8 渠道 Markdown 转换器 | `src/channels/common/` | 直接搬（纯函数、与账号无关） |
| A9 工具注册表骨架 | `src/tools/registry.cr` | session_key 含账号；加 replay/risk 字段 |
| A10 cron 三态调度 | `src/orchestration/triggers/` | owner 加账号维度（B7）；投递进对应 worker |

### 13.1 外部依赖（`shard.yml`）

运行时依赖只有四项，全部按「来源 + 版本策略」显式登记，新增依赖须回写本表：

| 依赖 | 来源 | 版本策略 | 用途 |
|---|---|---|---|
| `db` | `crystal-lang/crystal-db` | `~> 0.15` | 持久层抽象 |
| `sqlite3` | `crystal-lang/crystal-sqlite3` | `~> 0.24` | SQLite(WAL) + FTS5 驱动 |
| `file_watcher` | `naqvis/file_watcher` | `branch: main`（上游无 tag） | 配置热更新的文件监听（§11） |
| `crystal_llm` | `ShiningRay/crystal-llm`（fork） | 不锁版本（上游无稳定 release） | Provider 适配层（`src/providers/crystal_llm_provider.cr`） |

`crystal_llm` 是 ruby_llm 的 Crystal 移植：改动先落 fork，再定期向上游 `stevegeek/crystal-llm` 提 PR；上游出稳定
release 后锁定版本号并更新本表。适配层支持 `openai`/`anthropic`/`deepseek`/`openrouter`，`base_url` 可覆盖；未列入
provider 名由 `apply_provider_config` 抛异常，公开 `complete` 捕获返回 `Completion.error`，不静默回落。
