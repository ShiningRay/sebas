require "db"
require "sqlite3"
require "json"
require "./schema_migrations"
require "./commitments_store"
require "./wake_store"
require "./run_recovery_store"
require "./external_mirror_store"
require "./expectations_store"
require "./task_effects_store"
require "./steer_store"
require "./scheduling_overlay_store"
require "./telegram_store"
require "./slack_store"
require "./weixin_store"
require "./session_query_store"
require "./tui_submission_store"
require "./topic_segment_store"
require "./topic_segment_view"
require "./projection_store"
require "./transcript_source_store"
require "./search_text"
require "./transcript_search_store"
require "./notice_store"
require "./inbound_raw_store"
require "./inbound_drops_store"
require "./inbound_raw_sweep"
require "./context_audit_store"
require "./context_audit_methods"
require "./topic_segment_compaction"
require "../bus/message_source"
require "../bus/inbound_sanitize"
require "digest/sha256"
require "../../log"
require "../../sessions/scheduling/policy"
require "../../sessions/scheduling/envelope"

# 持久层（M0-WP3）：SQLite(WAL) 主存储 + JSONL 转录双写 + FTS5 检索（design.md §6/§7.2/§7.3）
#
# 效应三明治（§7.2 拒绝事件溯源）：
#   执行前 intents 落库 → 执行中每 phase 尾 checkpoint → 执行后结果落库
# 幂等三件套（§7.3）：
#   提交级 requestId（intents.id 主键）/ 工具级 replay 二分（M0-WP6）/ 决策级 memo first-write-wins
module Sebas
  module Platform
    module Store
      class StoreError < ::Exception; end

      # 崩溃循环防护上限（§7.3，Pi §4）：连续被打断 N 次的任务终止而非再跑
      DEFAULT_RESTART_LIMIT = 5

      # run 终态集合（runs.list state=terminal / 重放前置共用口径）
      TERMINAL_RUN_STATUSES = %w[done failed stopped cancelled interrupted]

      record TaskRow,
        id : String, parent_id : String?, kind : String, status : String,
        phase : Int32, restart_count : Int32, owner_task_id : String?

      # run 行（M9.2-WP4 #711 runs.list state 过滤）：只取 runs 视图需要的三列。
      record RunRow, id : String, status : String, updated_at : String

      # run 行 + payload（runs.list 展示归属会话用）：tasks.payload 是 run 归属
      # 会话的唯一落库处（engine.start / engine.replay 写入 `session` 键），
      # 单查询连同三列一起取回，避免列表逐行再查。
      record RunRowWithPayload, id : String, status : String, updated_at : String, payload : String?

      # source（消息来源元数据）：外部渠道入站的 user 行携带，其余行为 nil
      record TranscriptRow, id : Int64, session_key : String, role : String, content : String, created_at : String,
        source : Bus::MessageSource? = nil

      record SearchRow, kind : String, key : String, body : String

      # 逐条执行（crystal-sqlite3 prepared statement 一次只接受一条语句）
      SCHEMA = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS intents (
            id         TEXT PRIMARY KEY,
            kind       TEXT NOT NULL,
            payload    TEXT,
            status     TEXT NOT NULL DEFAULT 'pending',
            created_at TEXT NOT NULL
          )
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS tasks (
            id             TEXT PRIMARY KEY,
            parent_id      TEXT REFERENCES tasks(id),
            kind           TEXT NOT NULL,
            status         TEXT NOT NULL DEFAULT 'running',
            phase          INTEGER NOT NULL DEFAULT 0,
            payload        TEXT,
            result         TEXT,
            restart_count  INTEGER NOT NULL DEFAULT 0,
            owner_task_id  TEXT,
            created_at     TEXT NOT NULL,
            updated_at     TEXT NOT NULL
          )
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS transcripts (
            id          INTEGER PRIMARY KEY AUTOINCREMENT,
            session_key TEXT NOT NULL,
            role        TEXT NOT NULL,
            content     TEXT NOT NULL,
            created_at  TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_transcripts_session ON transcripts(session_key, id)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS memos (
            key        TEXT PRIMARY KEY,
            value      TEXT NOT NULL,
            created_at TEXT NOT NULL
          )
          SQL
        "CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(" \
        "kind UNINDEXED, key UNINDEXED, body, tokenize='unicode61')",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS ledger (
            id      INTEGER PRIMARY KEY AUTOINCREMENT,
            ts      TEXT NOT NULL,
            run_id  TEXT NOT NULL,
            kind    TEXT NOT NULL,
            payload TEXT
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_ledger_run ON ledger(run_id, id)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS leases (
            task_id    TEXT PRIMARY KEY,
            owner      TEXT NOT NULL,
            expires_at TEXT NOT NULL
          )
          SQL
        # ---- 会话输入调度（session-input-scheduling.md §5.1；M3-WP1）----
        #
        # 唯一约束即契约：event_id 唯一（一批多事件共享 batch，event 不双归属）、
        # batch_id + position 唯一（批内顺序不可重排）。
        <<-SQL,
          CREATE TABLE IF NOT EXISTS session_inputs (
            event_id          TEXT PRIMARY KEY,
            session_key       TEXT NOT NULL,
            source            TEXT NOT NULL,
            sender            TEXT NOT NULL,
            received_seq      INTEGER NOT NULL,
            received_at       TEXT NOT NULL,
            source_occurred_at TEXT,
            payload           TEXT NOT NULL,
            policy_snapshot   TEXT NOT NULL,
            status            TEXT NOT NULL DEFAULT 'accepted',
            batch_id          TEXT
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_session_inputs_batch ON session_inputs(batch_id, received_seq)",
        "CREATE INDEX IF NOT EXISTS idx_session_inputs_session_seq ON session_inputs(session_key, received_seq)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS session_batches (
            batch_id        TEXT PRIMARY KEY,
            session_key     TEXT NOT NULL,
            status          TEXT NOT NULL DEFAULT 'collecting',
            policy_snapshot TEXT NOT NULL,
            first_seq       INTEGER NOT NULL,
            last_seq        INTEGER NOT NULL,
            seal_reason     TEXT,
            created_at      TEXT NOT NULL,
            sealed_at       TEXT
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_session_batches_session ON session_batches(session_key, status)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS session_batch_members (
            event_id TEXT PRIMARY KEY,
            batch_id TEXT NOT NULL,
            position INTEGER NOT NULL
          )
          SQL
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_session_batch_members_order ON session_batch_members(batch_id, position)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS session_steers (
            steer_id         TEXT PRIMARY KEY,
            session_key      TEXT NOT NULL,
            target_turn_id   TEXT NOT NULL,
            target_generation INTEGER NOT NULL,
            payload          TEXT NOT NULL,
            status           TEXT NOT NULL DEFAULT 'accepted',
            reason           TEXT,
            dispatch_event_id TEXT,
            created_at       TEXT NOT NULL,
            updated_at       TEXT NOT NULL
          )
          SQL
        # steer 查询索引（M4.5-WP4 CodeRabbit）：expire_due 100ms 轮询按
        # status 扫描；drain/submit 按 session+status 过滤——终态行不删，
        # 无索引则全表扫描随增长劣化（IF NOT EXISTS 对存量库生效）
        <<-SQL,
          CREATE INDEX IF NOT EXISTS idx_session_steers_status_created
            ON session_steers (status, created_at)
          SQL
        <<-SQL,
          CREATE INDEX IF NOT EXISTS idx_session_steers_session_status
            ON session_steers (session_key, status, created_at)
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS scheduling_meta (
            id       INTEGER PRIMARY KEY CHECK (id = 1),
            revision INTEGER NOT NULL
          )
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS scheduling_overlays (
            scope       TEXT PRIMARY KEY,
            patch_yaml  TEXT NOT NULL,
            revision    INTEGER NOT NULL,
            operator    TEXT NOT NULL,
            updated_at  TEXT NOT NULL
          )
          SQL
        "CREATE TABLE IF NOT EXISTS sessions (" \
        "session_key     TEXT PRIMARY KEY, " \
        "agent_id        TEXT NOT NULL, " \
        "kind            TEXT NOT NULL DEFAULT 'user', " \
        "fork_id         TEXT, " \
        "status          TEXT NOT NULL DEFAULT 'active', " \
        "last_active_at  TEXT NOT NULL, " \
        "created_at      TEXT NOT NULL, " \
        "archived_path   TEXT)",
        "CREATE TABLE IF NOT EXISTS expectations (" \
        "id             TEXT PRIMARY KEY, " \
        "members_final  INTEGER NOT NULL DEFAULT 0, " \
        "fork_id        TEXT NOT NULL, " \
        "parent_task_id TEXT NOT NULL REFERENCES tasks(id), " \
        "parent_session TEXT NOT NULL, " \
        "mode           TEXT NOT NULL, " \
        "deadline       TEXT NOT NULL, " \
        "members        TEXT NOT NULL, " \
        "settled_count  INTEGER NOT NULL DEFAULT 0, " \
        "status         TEXT NOT NULL DEFAULT 'open', " \
        "result         TEXT, " \
        "created_at     TEXT NOT NULL, " \
        "updated_at     TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_expectations_fork ON expectations(fork_id)",
        # ---- Telegram 适配器（M3-WP8；m8 提案 §4.2 第 5 点）----
        #
        # telegram_accounts：每账号轮询状态。persisted_offset=最后确认的 update_id
        # （0 = 从未确认）；last_update_at=最近一次非空 getUpdates 响应到达时刻
        # （空响应不刷新）；reset_mode=空闲重置模式跨崩溃延续位。
        <<-SQL,
          CREATE TABLE IF NOT EXISTS telegram_accounts (
            account_id       TEXT PRIMARY KEY,
            persisted_offset INTEGER NOT NULL DEFAULT 0,
            last_update_at   TEXT,
            reset_mode       INTEGER NOT NULL DEFAULT 0
          )
          SQL
        # telegram_updates：写入顺序纪律三步的持久底座。event_id 主键（确定性
        # 派生 `tg:<account_id>:<sha256(update_id || ":" || content_fingerprint)>`）；
        # (account_id, content_fingerprint) 唯一索引=跨重置周期内容排重兜底；
        # dispatched 由消费者侧置位；status='pending'|'dead_letter'（dead_letter
        # 被两条扫描路径排除）；retry_count 仅供 record_intent 失败计数（调度器
        # 扩展 #252 消费）；bus_publish_timeout_count 为 bus 饱和观测计数。
        <<-SQL,
          CREATE TABLE IF NOT EXISTS telegram_updates (
            event_id            TEXT PRIMARY KEY,
            account_id          TEXT NOT NULL,
            update_id           INTEGER NOT NULL,
            content_fingerprint TEXT NOT NULL,
            raw_payload         TEXT NOT NULL,
            dispatched          INTEGER NOT NULL DEFAULT 0,
            status              TEXT NOT NULL DEFAULT 'pending',
            retry_count         INTEGER NOT NULL DEFAULT 0,
            bus_publish_timeout_count INTEGER NOT NULL DEFAULT 0,
            created_at          TEXT NOT NULL
          )
          SQL
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_telegram_updates_fp ON telegram_updates(account_id, content_fingerprint)",
        "CREATE INDEX IF NOT EXISTS idx_telegram_updates_pending ON telegram_updates(account_id, status, update_id)",
      ]

      # ---- M5.1-WP2 承诺与提醒四表（DDL 唯一定义处同 SCHEMA 约定）----
      #
      # time-semantics-storage.md §5 草案前四表（wake_schedules/occurrences 归
      # M5.1-WP3），字段与约束逐条对应；不变式 1（同一意图最多一个未决通知）
      # 由部分唯一索引快路径 + 三个触发器 DB 级强制（「已被 supersedes 豁免」
      # 无法用纯部分唯一索引表达，见 §5 注）。每条语句均为单语句（crystal-sqlite3
      # prepared statement 一次只接受一条）。
      COMMITMENTS_SCHEMA_V2 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS commitments (
            id                  TEXT PRIMARY KEY,
            outcome             TEXT NOT NULL,
            source              TEXT NOT NULL,
            owner               TEXT NOT NULL,
            state               TEXT NOT NULL CHECK (state IN
                                  ('dormant','needs_clarification','waiting_condition','ready',
                                   'active','at_risk','overdue','completed','cancelled')),
            due_at              TEXT,
            prepare_window      TEXT,
            due_wall            TEXT,
            due_tz              TEXT,
            completion_condition TEXT,
            followup_policy     TEXT,
            remind_policy       TEXT,
            plan_version        INTEGER NOT NULL DEFAULT 1,
            paused              INTEGER NOT NULL DEFAULT 0,
            missing_fields      TEXT,
            clarify_by          TEXT,
            next_wake_at        TEXT,
            wake_anchor_stale   INTEGER NOT NULL DEFAULT 0,
            ambiguous_local_time INTEGER NOT NULL DEFAULT 0,
            created_at          TEXT NOT NULL,
            updated_at          TEXT NOT NULL,
            CHECK (state != 'needs_clarification' OR
                   (missing_fields IS NOT NULL AND missing_fields != '[]' AND clarify_by IS NOT NULL)),
            CHECK ((due_wall IS NULL) = (due_tz IS NULL)),
            CHECK (NOT (due_wall IS NOT NULL AND due_at IS NOT NULL))
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_commitments_owner_state ON commitments (owner, state)",
        "CREATE INDEX IF NOT EXISTS idx_commitments_next_wake ON commitments (next_wake_at) WHERE next_wake_at IS NOT NULL",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS checkpoints (
            id              TEXT PRIMARY KEY,
            commitment_id   TEXT NOT NULL REFERENCES commitments(id),
            reason          TEXT NOT NULL CHECK (reason IN
                              ('time_due','condition_check','external_change','manual')),
            condition       TEXT,
            context_version INTEGER NOT NULL,
            result          TEXT NOT NULL CHECK (result IN
                              ('silent','notified','action_required','condition_met','condition_failed')),
            next_action     TEXT CHECK (next_action IN ('reschedule','escalate','none')),
            evaluated_at    TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_checkpoints_commitment ON checkpoints (commitment_id, evaluated_at)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS reminders (
            id              TEXT PRIMARY KEY,
            commitment_id   TEXT NOT NULL REFERENCES commitments(id),
            why             TEXT NOT NULL,
            escalate_budget INTEGER NOT NULL DEFAULT 0,
            due_at          TEXT,
            state           TEXT NOT NULL DEFAULT 'pending'
                              CHECK (state IN ('pending','delivered','cancelled')),
            created_at      TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_reminders_commitment ON reminders (commitment_id, state)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS notification_deliveries (
            id             TEXT PRIMARY KEY,
            reminder_id    TEXT NOT NULL REFERENCES reminders(id),
            commitment_id  TEXT NOT NULL REFERENCES commitments(id),
            trigger_reason TEXT NOT NULL,
            plan_version   INTEGER NOT NULL,
            channel        TEXT NOT NULL,
            state          TEXT NOT NULL CHECK (state IN
                             ('scheduled','sent','seen','actioned','superseded','expired','unknown')),
            supersedes     TEXT REFERENCES notification_deliveries(id),
            sent_at        TEXT,
            created_at     TEXT NOT NULL
          )
          SQL
        # 不变式 1 快路径：scheduled 永远至多一条；sent/seen 与 supersedes 豁免
        # 由下方触发器判定（纯部分唯一索引无法表达豁免，见 §5 注）
        "CREATE UNIQUE INDEX IF NOT EXISTS uq_deliveries_scheduled " \
        "ON notification_deliveries (commitment_id) WHERE state = 'scheduled'",
        <<-SQL,
          CREATE TRIGGER IF NOT EXISTS trg_deliveries_invariant1_insert
          BEFORE INSERT ON notification_deliveries
          WHEN NEW.state IN ('scheduled','sent','seen') AND EXISTS (
            SELECT 1 FROM notification_deliveries d
            WHERE d.commitment_id = NEW.commitment_id
              AND d.state IN ('scheduled','sent','seen')
              AND d.id IS NOT NEW.supersedes
              AND NOT EXISTS (SELECT 1 FROM notification_deliveries s
                              WHERE s.supersedes = d.id)
          )
          BEGIN
            SELECT RAISE(ABORT, '不变式 1：同一意图已存在未决投递（scheduled/sent/seen 且无替代者）');
          END;
          SQL
        # 触发器 2a：从非未决态转入未决态时，NEW 自身已有替代者则拒绝。独立触发器
        # 而非 invariant1_update 的 WHEN 条件——放进 WHEN 只会「抑制触发」（条件为
        # 假 → 不检查 → 更新照常成功），而这里需要的是「拒绝更新」。
        <<-SQL,
          CREATE TRIGGER IF NOT EXISTS trg_deliveries_no_pending_with_successor
          BEFORE UPDATE OF state, supersedes, commitment_id ON notification_deliveries
          WHEN NEW.state IN ('scheduled','sent','seen')
            AND OLD.state NOT IN ('scheduled','sent','seen')
            AND EXISTS (SELECT 1 FROM notification_deliveries s
                        WHERE s.supersedes = NEW.id)
          BEGIN
            SELECT RAISE(ABORT, '不变式 1：该投递已有替代者，不得转入未决态');
          END;
          SQL
        # 触发器 2b：进入未决态/替代关系或归属变化时，同意图不得已存在其他未决投递
        <<-SQL,
          CREATE TRIGGER IF NOT EXISTS trg_deliveries_invariant1_update
          BEFORE UPDATE OF state, supersedes, commitment_id ON notification_deliveries
          WHEN NEW.state IN ('scheduled','sent','seen')
            AND (
              OLD.state NOT IN ('scheduled','sent','seen')
              OR OLD.supersedes IS NOT NEW.supersedes
              OR OLD.commitment_id IS NOT NEW.commitment_id
            )
            AND EXISTS (
            SELECT 1 FROM notification_deliveries d
            WHERE d.commitment_id = NEW.commitment_id AND d.id != NEW.id
              AND d.state IN ('scheduled','sent','seen')
              AND d.id IS NOT NEW.supersedes
              AND NOT EXISTS (SELECT 1 FROM notification_deliveries s
                              WHERE s.supersedes = d.id
                                AND s.id IS NOT NEW.id)
          )
          BEGIN
            SELECT RAISE(ABORT, '不变式 1：同一意图已存在未决投递（scheduled/sent/seen 且无替代者）');
          END;
          SQL
        "CREATE INDEX IF NOT EXISTS idx_deliveries_reminder ON notification_deliveries (reminder_id, state)",
      ]

      # ---- M5.1-WP3 持久调度两表（time-semantics-storage.md §5 草案收尾两表）----
      #
      # 与草案的偏差（v3 未发布，趁未发布入列不违反「禁改已发布版本」§6.6）：
      # ① `catch_up_policy` 列——卡面验收②要求「按配置策略补跑可指认」而草案
      #    无配置落点；② `expanded_to` 列——coalesce/skip 的错过簇在代表行之外
      #    不落行，展开进度须独立于「代表行 due_at」持久化（#348 review：代表
      #    行被认领转终态后，以 MAX(due_at) 作进度锚会把整个簇降级为逐条唤醒）。
      # 其余字段与约束逐条对应草案。occurrences 的 slot 唯一约束即去重契约
      # （重叠窗口重展开映射同一 slot 不重复入库，§4.4 稳定身份）。
      WAKE_SCHEMA_V3 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS wake_schedules (
            id            TEXT PRIMARY KEY,
            kind          TEXT NOT NULL CHECK (kind IN ('once','cron','interval','event','poll')),
            spec          TEXT NOT NULL,
            tz            TEXT,
            starts_at     TEXT,
            ends_at       TEXT,
            enabled       INTEGER NOT NULL DEFAULT 1,
            catch_up_policy TEXT NOT NULL DEFAULT 'coalesce'
                            CHECK (catch_up_policy IN ('skip','coalesce','catch_up')),
            expanded_to   TEXT,
            created_at    TEXT NOT NULL
          )
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS occurrences (
            id            TEXT PRIMARY KEY,
            schedule_id   TEXT NOT NULL REFERENCES wake_schedules(id),
            slot          TEXT NOT NULL,
            due_at        TEXT,
            state         TEXT NOT NULL CHECK (state IN
                            ('pending','claimed','done','skipped','merged','invalid','superseded')),
            original_wall TEXT,
            original_tz   TEXT,
            source_wall   TEXT,
            source_tz     TEXT,
            resolves_slot TEXT,
            claimed_by    TEXT,
            claim_expires_at TEXT,
            generated_for TEXT,
            created_at    TEXT NOT NULL,
            UNIQUE (schedule_id, slot),
            CHECK (state NOT IN ('pending','claimed','done','merged')
                   OR (due_at IS NOT NULL AND original_wall IS NULL)),
            CHECK (state != 'invalid'
                   OR (original_wall IS NOT NULL AND original_tz IS NOT NULL AND due_at IS NULL)),
            CHECK (due_at IS NOT NULL OR (original_wall IS NOT NULL AND original_tz IS NOT NULL))
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_occurrences_due ON occurrences (state, due_at)",
      ]

      # ---- M10-WP2 #830：occurrences 扩展为恢复记录载体（unattended-recovery.md
      # §5，Q1 裁决「复用 occurrences 扩展，不新建 RecoveryCase 表」）----
      #
      # 恢复记录 = occurrences 行：state 扩四个持久恢复态（retry_wait / waiting_user /
      # reconciling / needs_attention），新增 recovery_payload 承载恢复描述
      # （RunRecoveryPayload JSON——只含 id/稳定码/计数等安全字段，禁止参数正文）。
      # SQLite 不能改 CHECK，走表重建：建新表（含扩展约束）→ 整表拷贝 → 换名 →
      # 重建索引，单迁移事务内完成。既有三组 CHECK 语义逐字保留，另加两组恢复
      # 约束：① 恢复态必带 payload；② payload 只允许出现在恢复态/共享 lease 态
      # （claimed）/用户处置终态（skipped、superseded——记录进终态仍保留描述供
      # all 视图审计），wake 专有态（pending/done/merged/invalid）不带 payload。
      # retry_wait 沿用「due 集合」约束（due_at 必填、original_wall 必空），被
      # wake 到期扫描看到的唯一入口仍受 s.enabled=1 JOIN 保护——恢复记录挂在
      # enabled=0 的共享 schedule（run_recovery_store.RECOVERY_SCHEDULE_ID）下，
      # expand_all 与 due_occurrences 均不可见（#830 持久层隔离契约）。
      OCCURRENCES_RECOVERY_SCHEMA_V19 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS occurrences_v19 (
            id            TEXT PRIMARY KEY,
            schedule_id   TEXT NOT NULL REFERENCES wake_schedules(id),
            slot          TEXT NOT NULL,
            due_at        TEXT,
            state         TEXT NOT NULL CHECK (state IN
                            ('pending','claimed','done','skipped','merged','invalid','superseded',
                             'retry_wait','waiting_user','reconciling','needs_attention')),
            original_wall TEXT,
            original_tz   TEXT,
            source_wall   TEXT,
            source_tz     TEXT,
            resolves_slot TEXT,
            claimed_by    TEXT,
            claim_expires_at TEXT,
            generated_for TEXT,
            recovery_payload TEXT,
            created_at    TEXT NOT NULL,
            UNIQUE (schedule_id, slot),
            CHECK (state NOT IN ('pending','claimed','done','merged','retry_wait')
                   OR (due_at IS NOT NULL AND original_wall IS NULL)),
            CHECK (state != 'invalid'
                   OR (original_wall IS NOT NULL AND original_tz IS NOT NULL AND due_at IS NULL)),
            CHECK (due_at IS NOT NULL OR (original_wall IS NOT NULL AND original_tz IS NOT NULL)),
            CHECK (state NOT IN ('retry_wait','waiting_user','reconciling','needs_attention')
                   OR recovery_payload IS NOT NULL),
            CHECK (recovery_payload IS NULL OR state IN
                   ('retry_wait','waiting_user','reconciling','needs_attention','claimed',
                    'skipped','superseded'))
          )
          SQL
        "INSERT INTO occurrences_v19 " \
        "(id, schedule_id, slot, due_at, state, original_wall, original_tz, source_wall, " \
        "source_tz, resolves_slot, claimed_by, claim_expires_at, generated_for, created_at) " \
        "SELECT id, schedule_id, slot, due_at, state, original_wall, original_tz, source_wall, " \
        "source_tz, resolves_slot, claimed_by, claim_expires_at, generated_for, created_at " \
        "FROM occurrences",
        "DROP TABLE occurrences",
        "ALTER TABLE occurrences_v19 RENAME TO occurrences",
        "CREATE INDEX IF NOT EXISTS idx_occurrences_due ON occurrences (state, due_at)",
      ]

      # ---- M5.2-WP4 延期历史表（commitments-calendar-integration.md §3.4）----
      #
      # 日终四操作（完成/改期/缩范围/退回 Inbox）的可查询迁移序列：「延期历史」
      # = 本表按 commitment_id 的有序记录，由 history(commitment_id) 读取；不落
      # 外部日历（Projection 不落外部日历同源口径）。
      TODAY_SCHEMA_V5 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS commitment_transitions (
            id             INTEGER PRIMARY KEY AUTOINCREMENT,
            commitment_id  TEXT NOT NULL REFERENCES commitments(id),
            op             TEXT NOT NULL CHECK (op IN ('complete','reschedule','narrow','to_inbox')),
            from_state     TEXT NOT NULL,
            to_state       TEXT NOT NULL,
            old_planned_at TEXT,
            new_planned_at TEXT,
            reason         TEXT,
            operated_at    TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_commitment_transitions ON commitment_transitions (commitment_id, id)",
      ]

      # ---- M6.1-WP1 外部日历/TODO 只读镜像与 ExternalLink 四表 ----
      #
      # 契约：calendar-adapter-contract.md §3（六类同步元数据与五元组复合主键）、
      # §3.1（版本与游标分列独立存储、资源级 RawSnapshot 留存）、§6.1（sync_state
      # 四态映射）、§7（隐私档默认 busy_only 与对象六元可观测字段）。
      # ① 禁 UID 跨平台主键：external_mirror_instances 复合主键五元组
      #   (provider, account_id, collection_id, resource_id, original_recurrence_key)，
      #   uid 仅建普通索引；
      # ② 分列防覆盖：第 4 类资源版本归 external_mirror_resources，第 5 类同步
      #   游标与第 6 类变更订阅归 external_collections，物理分表互不覆盖；
      # ③ M6 反蔓延硬护栏：sync_direction DB CHECK 锁定 'inbound_read_only'；
      # ④ §6.1 映射 DB 强制：external_links 的 last_reconcile_status 与 sync_state
      #   满足四组对应关系，矛盾态写不进去；
      # ⑤ 无悬空外键：全部 REFERENCES 落在 v6 四表内部。
      EXTERNAL_MIRROR_SCHEMA_V6 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS external_collections (
            provider              TEXT NOT NULL CHECK (provider IN ('caldav','google','microsoft','todoist')),
            account_id            TEXT NOT NULL CHECK (account_id != ''),
            collection_id         TEXT NOT NULL CHECK (collection_id != ''),
            name                  TEXT,
            collection_type       TEXT NOT NULL DEFAULT 'calendar'
                                    CHECK (collection_type IN ('calendar','todo_list')),
            access                TEXT NOT NULL DEFAULT 'read_only'
                                    CHECK (access IN ('read_only','read_write')),
            default_tz            TEXT,
            declared_components   TEXT,
            delta_mode            TEXT NOT NULL DEFAULT 'delta'
                                    CHECK (delta_mode IN ('delta','window_full_scan')),
            privacy_profile       TEXT NOT NULL DEFAULT 'busy_only'
                                    CHECK (privacy_profile IN ('busy_only','details')),
            sync_direction        TEXT NOT NULL DEFAULT 'inbound_read_only'
                                    CHECK (sync_direction IN ('inbound_read_only')),
            cursor_kind           TEXT CHECK (cursor_kind IS NULL OR cursor_kind IN
                                    ('caldav_sync_token','google_sync_token','graph_delta_link')),
            cursor_value          TEXT,
            cursor_scope          TEXT,
            watch_id              TEXT,
            watch_resource_id     TEXT,
            watch_expiration      TEXT,
            last_reconcile_status TEXT CHECK (last_reconcile_status IS NULL OR last_reconcile_status IN
                                    ('synced','stale','conflicted','partial_failure','unknown','revoked')),
            last_reconciled_at    TEXT,
            enabled               INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            created_at            TEXT NOT NULL,
            updated_at            TEXT NOT NULL,
            PRIMARY KEY (provider, account_id, collection_id),
            CHECK (cursor_value IS NULL OR (cursor_kind IS NOT NULL AND cursor_scope IS NOT NULL AND cursor_scope != '')),
            CHECK (cursor_kind IS NULL OR (cursor_value IS NOT NULL AND cursor_value != '')),
            CHECK (cursor_scope IS NULL OR (cursor_kind IS NOT NULL AND cursor_value IS NOT NULL AND cursor_value != ''))
          )
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS external_mirror_resources (
            provider          TEXT NOT NULL CHECK (provider IN ('caldav','google','microsoft','todoist')),
            account_id        TEXT NOT NULL CHECK (account_id != ''),
            collection_id     TEXT NOT NULL CHECK (collection_id != ''),
            resource_id       TEXT NOT NULL CHECK (resource_id != ''),
            resource_href     TEXT,
            etag              TEXT,
            change_key        TEXT,
            sequence          INTEGER,
            remote_updated_at TEXT,
            raw_content_type  TEXT NOT NULL CHECK (raw_content_type != ''),
            raw_encoding      TEXT NOT NULL DEFAULT 'utf-8' CHECK (raw_encoding != ''),
            raw_payload       TEXT NOT NULL CHECK (length(raw_payload) > 0),
            raw_sha256        TEXT NOT NULL CHECK (length(raw_sha256) = 64),
            raw_fetched_at    TEXT NOT NULL,
            deleted_at        TEXT,
            created_at        TEXT NOT NULL,
            updated_at        TEXT NOT NULL,
            PRIMARY KEY (provider, account_id, collection_id, resource_id),
            FOREIGN KEY (provider, account_id, collection_id)
              REFERENCES external_collections (provider, account_id, collection_id)
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_external_mirror_resources_live " \
        "ON external_mirror_resources (provider, account_id, collection_id, deleted_at)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS external_mirror_instances (
            provider                TEXT NOT NULL CHECK (provider IN ('caldav','google','microsoft','todoist')),
            account_id              TEXT NOT NULL CHECK (account_id != ''),
            collection_id           TEXT NOT NULL CHECK (collection_id != ''),
            resource_id             TEXT NOT NULL CHECK (resource_id != ''),
            original_recurrence_key TEXT NOT NULL DEFAULT '',
            uid                     TEXT,
            series_id               TEXT,
            kind                    TEXT NOT NULL CHECK (kind IN ('event','todo')),
            busy                    INTEGER CHECK (busy IS NULL OR busy IN (0, 1)),
            all_day                 INTEGER NOT NULL DEFAULT 0 CHECK (all_day IN (0, 1)),
            start_at                TEXT,
            end_at                  TEXT,
            wall_start              TEXT,
            wall_tz                 TEXT,
            todo_state              TEXT,
            ambiguous_local_time    INTEGER NOT NULL DEFAULT 0 CHECK (ambiguous_local_time IN (0, 1)),
            deleted_at              TEXT,
            created_at              TEXT NOT NULL,
            updated_at              TEXT NOT NULL,
            PRIMARY KEY (provider, account_id, collection_id, resource_id, original_recurrence_key),
            FOREIGN KEY (provider, account_id, collection_id, resource_id)
              REFERENCES external_mirror_resources (provider, account_id, collection_id, resource_id),
            CHECK (all_day = 0 OR wall_tz IS NULL)
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_external_mirror_instances_uid " \
        "ON external_mirror_instances (provider, account_id, collection_id, uid)",
        "CREATE INDEX IF NOT EXISTS idx_external_mirror_instances_window " \
        "ON external_mirror_instances (provider, account_id, collection_id, start_at, end_at)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS external_links (
            id                      TEXT PRIMARY KEY CHECK (id != ''),
            subject_type            TEXT NOT NULL CHECK (subject_type IN
                                      ('commitment','task','event','work_session')),
            subject_id              TEXT NOT NULL CHECK (subject_id != ''),
            provider                TEXT NOT NULL CHECK (provider IN ('caldav','google','microsoft','todoist')),
            account_id              TEXT NOT NULL CHECK (account_id != ''),
            collection_id           TEXT NOT NULL CHECK (collection_id != ''),
            resource_id             TEXT NOT NULL CHECK (resource_id != ''),
            original_recurrence_key TEXT NOT NULL DEFAULT '',
            writer                  TEXT NOT NULL DEFAULT 'external' CHECK (writer IN ('external','sebas')),
            access                  TEXT NOT NULL DEFAULT 'read_only' CHECK (access IN ('read_only','read_write')),
            sync_direction          TEXT NOT NULL DEFAULT 'inbound_read_only'
                                      CHECK (sync_direction IN ('inbound_read_only')),
            privacy_profile         TEXT NOT NULL DEFAULT 'busy_only'
                                      CHECK (privacy_profile IN ('busy_only','details')),
            sync_state              TEXT NOT NULL DEFAULT 'synced'
                                      CHECK (sync_state IN ('synced','stale','failed','revoked')),
            last_reconcile_status   TEXT NOT NULL DEFAULT 'synced'
                                      CHECK (last_reconcile_status IN
                                      ('synced','stale','conflicted','partial_failure','unknown','revoked')),
            last_reconciled_at      TEXT,
            created_at              TEXT NOT NULL,
            updated_at              TEXT NOT NULL,
            UNIQUE (subject_type, subject_id, provider, account_id, collection_id, resource_id, original_recurrence_key),
            FOREIGN KEY (provider, account_id, collection_id, resource_id, original_recurrence_key)
              REFERENCES external_mirror_instances
              (provider, account_id, collection_id, resource_id, original_recurrence_key),
            CHECK (
              (last_reconcile_status = 'synced' AND sync_state = 'synced') OR
              (last_reconcile_status IN ('stale','conflicted') AND sync_state = 'stale') OR
              (last_reconcile_status IN ('partial_failure','unknown') AND sync_state = 'failed') OR
              (last_reconcile_status = 'revoked' AND sync_state = 'revoked')
            )
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_external_links_subject " \
        "ON external_links (subject_type, subject_id, sync_state)",
        "CREATE INDEX IF NOT EXISTS idx_external_links_instance " \
        "ON external_links (provider, account_id, collection_id, resource_id, original_recurrence_key)",
        "CREATE INDEX IF NOT EXISTS idx_external_links_collection " \
        "ON external_links (provider, account_id, collection_id, sync_state)",
      ]

      # ---- schema 版本化迁移（time-semantics-storage.md §6；M5.1-WP1）----
      #
      # v1 基线快照 = 上述幂等建表 SCHEMA + 两条存量列补齐 ALTER（原内联 MIGRATIONS）。
      # 存量旧库（user_version=0 但表已存在）应用 v1：CREATE IF NOT EXISTS 全部
      # no-op、ALTER 按需真正补列（新库撞 duplicate column 幂等跳过）——零手工
      # 动作直达基线；新库直达最新。执行与回滚语义见 SchemaMigrator。
      # 后续表结构变更只追加新版本条目，禁改已发布版本的语句（§6.6）。
      # v2（M5.1-WP2）：承诺与提醒四表（COMMITMENTS_SCHEMA_V2）。
      # v3（M5.1-WP3）：持久调度两表（WAKE_SCHEMA_V3）。
      # v4（M5.2-WP3）：notification_deliveries 追加 message_id 列（卡面「接线
      # ChannelAdapter#send 并落 message_id」的持久落点；渠道投递回执）。
      # v5（M5.2-WP4）：延期历史表 commitment_transitions（日终四操作的可查询
      # 迁移序列：前后状态/操作类型/旧新计划时间/原因/时刻，卡面「留延期历史」）。
      # v6（M6.1-WP1）：外部日历/TODO 只读镜像与 ExternalLink 四表（EXTERNAL_MIRROR_SCHEMA_V6）。
      # v7（M6.2-WP1）：external_mirror_instances 追加 wall_end 列（全天/浮动时间结束边界，
      # 供观测窗交集判定消费；只追加不修改已合入 main 的 v6，遵循 §6.6）。
      # v8（M6.6-WP2）：session_batches 追加可空 dispatched_at / settled_at 列（批次阶段
      # 墙钟，runtime-benchmark.md §3.1：Queued→Running 写 dispatched_at、Running→
      # Done/Failed 写 settled_at、Running→Queued 回退清空二者；批次级对账墙钟，
      # 不用于精确段耗时差值）。
      WEIXIN_RUNTIME_SCHEMA_V21 = [
        "CREATE TABLE IF NOT EXISTS weixin_cursor (account_id TEXT PRIMARY KEY, buf TEXT NOT NULL DEFAULT '', updated_at TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS weixin_inbox (id INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, event_id TEXT NOT NULL UNIQUE, raw TEXT NOT NULL, dispatched INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_weixin_inbox_pending ON weixin_inbox(account_id, dispatched, created_at)",
        "CREATE TABLE IF NOT EXISTS weixin_context (event_id TEXT PRIMARY KEY, account_id TEXT NOT NULL, peer TEXT NOT NULL, run_id TEXT, last_used_at TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_weixin_context_lru ON weixin_context(account_id, last_used_at)",
        "CREATE TABLE IF NOT EXISTS weixin_outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, idempotency_key TEXT NOT NULL, chunk_index INTEGER NOT NULL, client_id TEXT NOT NULL, content TEXT NOT NULL, ctx_event_id TEXT, status TEXT NOT NULL DEFAULT 'pending', created_at TEXT NOT NULL, updated_at TEXT NOT NULL, UNIQUE(idempotency_key, chunk_index))",
        "CREATE INDEX IF NOT EXISTS idx_weixin_outbox_pending ON weixin_outbox(status, created_at)",
      ]

      # v22（M11-WP3 #929）：sessions 追加会话级对话形态 conversation_type。
      # 存量行默认 'unknown'——升级前没有对话目标事实，不推断（Q2=A）；新行的
      # touch 显式写入入站 ConversationTarget 的值（显式 NULL 留给投影按 peer
      # 形态分类器回退）。列上的 DEFAULT 只服务存量行与未显式列值的旧 INSERT。
      SESSIONS_CONVERSATION_TYPE_SCHEMA_V22 = [
        "ALTER TABLE sessions ADD COLUMN conversation_type TEXT DEFAULT 'unknown'",
      ]

      MIGRATIONS = [
        Migration.new(1, SCHEMA + [
          "ALTER TABLE expectations ADD COLUMN members_final INTEGER NOT NULL DEFAULT 0",
          "ALTER TABLE session_steers ADD COLUMN dispatch_event_id TEXT",
        ], baseline_snapshot: true),
        Migration.new(2, COMMITMENTS_SCHEMA_V2),
        Migration.new(3, WAKE_SCHEMA_V3),
        Migration.new(4, [
          "ALTER TABLE notification_deliveries ADD COLUMN message_id TEXT",
        ]),
        Migration.new(5, TODAY_SCHEMA_V5),
        Migration.new(6, EXTERNAL_MIRROR_SCHEMA_V6),
        Migration.new(7, [
          "ALTER TABLE external_mirror_instances ADD COLUMN wall_end TEXT",
        ]),
        Migration.new(8, [
          "ALTER TABLE session_batches ADD COLUMN dispatched_at TEXT",
          "ALTER TABLE session_batches ADD COLUMN settled_at TEXT",
        ]),
        # v9（M6.7-WP2）：sessions 表成为 sessions.list 的事实来源后，
        # 默认过滤（status = active/dormant）与 kind 过滤会走全表扫描——
        # 补两个索引（status 区分度低但配合 last_active_at 排序仍省扫描；
        # kind 用于分身/前台分区）。索引只加不减，旧库随迁移自动补建。
        Migration.new(9, [
          "CREATE INDEX IF NOT EXISTS idx_sessions_status ON sessions(status)",
          "CREATE INDEX IF NOT EXISTS idx_sessions_kind ON sessions(kind)",
        ]),
        # v10（M6.7-WP1 #410）：分身会话生命周期接线（提案 §3.2 / §3.6）。
        # 索引：归档 UPDATE 与回放查询都按 fork_id + kind 命中（§10 风险 4）。
        # 回填取「迁移」形态而非一次性管理命令（§3.6 二选一）：随升级自动生效、
        # 幂等、无需运维记得手工执行一次；管理命令还得额外占用管理面命令名。
        # ① 补行：已存在的 fork 成员任务若没有 sessions 行，按成员任务 id 反推
        #    §3.2.1 的五段会话键补建——status 直接取 archived/active，取决于该
        #    fork 的 join 报告是否已提交（memo 键 join:<fork_id>:written）。
        # ② 补归档：只对已提交 join 报告的分身会话置 archived；判据用 memo 而非
        #    expectations.status——报告行与 memo 同事务提交，有 memo ⇒ 父会话已
        #    能看到结论，不会出现「归档了但父会话看不到结论」的半状态。
        Migration.new(10, [
          "CREATE INDEX IF NOT EXISTS idx_sessions_fork ON sessions(fork_id, kind)",
          <<-SQL,
            INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at)
            SELECT 'agent:' || substr(e.parent_session, 7, instr(substr(e.parent_session, 7), ':') - 1)
                     || ':internal:fork:' || t.id,
                   substr(e.parent_session, 7, instr(substr(e.parent_session, 7), ':') - 1),
                   'fork_child', e.fork_id,
                   CASE WHEN EXISTS (SELECT 1 FROM memos m WHERE m.key = 'join:' || e.fork_id || ':written')
                        THEN 'archived' ELSE 'active' END,
                   t.updated_at, t.updated_at
              FROM expectations e
              JOIN tasks t ON t.kind = 'fork_child' AND t.id LIKE e.fork_id || ':%'
             WHERE instr(substr(t.id, length(e.fork_id) + 2), ':') = 0
            ON CONFLICT(session_key) DO NOTHING
            SQL
          <<-SQL,
            UPDATE sessions SET status = 'archived'
             WHERE kind = 'fork_child' AND status != 'archived'
               AND EXISTS (SELECT 1 FROM memos m WHERE m.key = 'join:' || sessions.fork_id || ':written')
            SQL
        ]),
        # v11（M6.5-WP4 #267）：TUI 入站提交表（提案 §3.1）。event_id 主键即
        # 服务端派生身份；(peer, client_submission_id) 唯一约束保证「同键重发
        # 不二次入 bus」在库层成立，不依赖进程内缓存。status 索引供启动重放
        # 扫描 pending 用（行数少，但仍避免全表扫）。
        Migration.new(11, [
          <<-SQL,
            CREATE TABLE IF NOT EXISTS tui_submissions (
              event_id TEXT PRIMARY KEY,
              peer TEXT NOT NULL,
              client_submission_id TEXT NOT NULL,
              session_key TEXT NOT NULL,
              content TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'pending',
              reason TEXT,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL,
              UNIQUE(peer, client_submission_id)
            )
            SQL
          "CREATE INDEX IF NOT EXISTS idx_tui_submissions_status ON tui_submissions(status, created_at)",
        ]),
        # v12（M4x-TopicSeg-WP1 #539）：话题段表 session_topic_segments（契约
        # topic-segment-compaction.md §3.1）。段是 transcripts 上的逻辑分区，
        # 原文不改写/删除；「同会话至多一个 open 段」由部分唯一索引在 DB 级
        # 强制。DDL 见 topic_segment_store.cr（TOPIC_SEGMENT_SCHEMA_V12）。
        Migration.new(12, TOPIC_SEGMENT_SCHEMA_V12),
        # v13（#524）：external_collections 追加凭据失效四列。
        #
        # 缺陷背景：凭据失效（AuthRevokedError，典型是 OAuth access token 到期）
        # 此前复用「运维停用」位 enabled=0，于是 401 一次就把集合永久钉死——
        # 短路分支再也不打 provider，换有效 token 也救不回来，只能删镜像库。
        # 分列后语义正交：
        #   - enabled=0      运维停用（管理员显式动作，短路是对的）；
        #   - auth_blocked=1 凭据失效（可自愈：退避到期后允许再次探测，
        #                    成功即自动清零，无需人工删库）。
        # 退避与可观测：auth_failed_count / last_auth_error 记录失败计数与
        # 最近错误码，next_auth_probe_at 是下一次允许探测的时刻。
        Migration.new(13, [
          "ALTER TABLE external_collections ADD COLUMN auth_blocked INTEGER NOT NULL DEFAULT 0 " \
          "CHECK (auth_blocked IN (0, 1))",
          "ALTER TABLE external_collections ADD COLUMN auth_failed_count INTEGER NOT NULL DEFAULT 0",
          "ALTER TABLE external_collections ADD COLUMN last_auth_error TEXT",
          "ALTER TABLE external_collections ADD COLUMN next_auth_probe_at TEXT",
        ]),
        # v14（M7.3-WP1 #429）：sessions.list 兼容存量（契约 tui-agent-view.md
        # §4.2/§4.3）。索引供 agent_id 过滤命中；键回填本身是「有转录、无会话行」
        # 的性质，纯 SQL 解析五段键（还要区分 fork/subagent/collaboration 渠道）
        # 既难读又难测，故回填由 Store#initialize 在 v14 首次应用时调用
        # SessionQueryStoreMethods#backfill_session_rows 完成——幂等、
        # 解析失败的键落 unknown 占位并计数告警（不丢键）。
        Migration.new(14, [
          "CREATE INDEX IF NOT EXISTS idx_sessions_agent ON sessions(agent_id)",
        ]),
        # v15（M7.1-WP1 #88）：受控投影批次与批次成员（契约
        # calendar-adapter-contract.md §9.2/§9.3/§9.5）。批次是撤销单元，
        # 成员幂等键全局唯一——同键重放不产生第二条远端实体。
        Migration.new(15, PROJECTION_SCHEMA_V15),
        # v16（M7.1-WP2 #89）：撤销审计与同步态补列——member.sync_state 承载
        # §9.5 的 conflicted/stale，batch.revoked_by/revoked_at 记录撤销发起人
        # 与时刻（撤销本身也是审计记录）。
        Migration.new(16, PROJECTION_SCHEMA_V16),
        Migration.new(17, PROJECTION_SCHEMA_V17),
        # v18（M8.1-WP5 #141）：Slack Socket Mode 事件幂等与恢复。先落库 →
        # 再 ACK → 再入总线（提案 §5.7）：event_id 主键即去重键，dispatched
        # 支撑「ACK 后进程被杀」的启动补投；team_id/channel/ts 供会话与线程
        # 归属，raw_payload 保留原始 envelope 供审计与重放。status 索引供恢复
        # 扫描命中未投递行（行数小，仍避免全表扫）。
        Migration.new(18, [
          <<-SQL,
            CREATE TABLE IF NOT EXISTS slack_accounts (
              account_id TEXT PRIMARY KEY,
              created_at TEXT NOT NULL
            )
            SQL
          <<-SQL,
            CREATE TABLE IF NOT EXISTS slack_events (
              event_id TEXT PRIMARY KEY,
              account_id TEXT NOT NULL,
              team_id TEXT,
              channel TEXT NOT NULL,
              ts TEXT,
              user TEXT,
              text TEXT NOT NULL,
              raw_payload TEXT NOT NULL,
              dispatched INTEGER NOT NULL DEFAULT 0,
              status TEXT NOT NULL DEFAULT 'pending',
              created_at TEXT NOT NULL
            )
            SQL
          "CREATE INDEX IF NOT EXISTS idx_slack_events_pending ON slack_events(dispatched, created_at)",
        ]),
        # v19（M10-WP2 #830）：occurrences 扩展为恢复记录载体——state 扩四个
        # 持久恢复态、新增 recovery_payload 列（Q1：复用 occurrences，不新建
        # RecoveryCase 表）。SQLite 不能改 CHECK，整表重建（单事务，存量行
        # 原样拷贝）。恢复行隔离于 wake 调度器的口径见常量上方注释。
        Migration.new(19, OCCURRENCES_RECOVERY_SCHEMA_V19),
        # v20（来源元数据）：transcripts 追加可空 source 列；DDL、存量回填（带完成
        # 标记，失败留待下次启动重试）与读写在 transcript_source_store.cr。
        Migration.new(20, TRANSCRIPT_SOURCE_SCHEMA_V20),
        Migration.new(21, WEIXIN_RUNTIME_SCHEMA_V21),
        Migration.new(22, SESSIONS_CONVERSATION_TYPE_SCHEMA_V22),
        # v23（M12.6-WP1 #1065）：Agent 广播持久化——broadcasts（一条广播一行）
        # 与 broadcast_deliveries（每目标一行，确定性 delivery_id），见 notice_store.cr。
        Migration.new(23, NOTICE_SCHEMA_V23),
        # v24（M12.3-WP2 #1039）：email 原件留存索引 inbound_raw（元数据 + 相对路径，
        # 文件本体在 data_dir/inbound_raw/ 磁盘，不写 BLOB），见 inbound_raw_store.cr。
        Migration.new(24, INBOUND_RAW_SCHEMA_V24),
        # v25（M12.3-WP3 #1040）：email 丢弃可观测 inbound_drops（只存元数据，
        # 不存正文/原件），见 inbound_drops_store.cr。
        Migration.new(25, INBOUND_DROPS_SCHEMA_V25 + INBOUND_RAW_TOMBSTONE_SCHEMA_V25),
        # v26（M12.7-WP4 #1157）：规范化上下文审计/压缩审计表与话题段摘要元数据列
        # （只追加，不改已发布语句），见 context_audit_store.cr。
        Migration.new(26, CONTEXT_AUDIT_SCHEMA_V26 + TOPIC_SEGMENT_METADATA_MIGRATION_V26),
      ]

      class Store
        include ::Sebas::Platform::TaskEffectsStoreMethods
        include ::Sebas::Platform::SteerStoreMethods
        include ::Sebas::Platform::SchedulingOverlayStoreMethods
        include ::Sebas::Platform::ExpectationStoreMethods
        include ::Sebas::Platform::TelegramStoreMethods
        include ::Sebas::Platform::Store::SlackStoreMethods
        include ::Sebas::Platform::Store::CommitmentStoreMethods
        include ::Sebas::Platform::Store::WakeStoreMethods
        include ::Sebas::Platform::Store::RunRecoveryStoreMethods
        include ::Sebas::Platform::Store::ExternalMirrorStoreMethods
        include ::Sebas::Platform::Store::SessionQueryStoreMethods
        include ::Sebas::Platform::Store::TuiSubmissionStoreMethods
        include ::Sebas::Platform::Store::ProjectionStoreMethods
        include ::Sebas::Platform::Store::TopicSegmentStoreMethods
        include ::Sebas::Platform::Store::TopicSegmentCompactionMethods
        include ::Sebas::Platform::Store::TranscriptSourceStoreMethods
        include ::Sebas::Platform::Store::TranscriptSearchStoreMethods
        include ::Sebas::Platform::Store::NoticeStoreMethods
        include ::Sebas::Platform::Store::InboundRawStoreMethods
        include ::Sebas::Platform::Store::InboundDropsStoreMethods
        include ::Sebas::Platform::Store::InboundRawSweepMethods
        include ::Sebas::Platform::Store::ContextAuditStoreMethods

        getter db : ::DB::Database
        getter path : Path
        getter sessions_dir : Path

        @db : ::DB::Database
        @closed = false
        getter? closed : Bool
        # 用户处置收口回调（M11.4-WP3 #966）：skip / cancel 终态落库后由
        # RecoveryDispatcher 接收并评估收口回执；nil = 未装配（既有行为不变）。
        property on_run_recovery_terminated : Proc(String, String, Nil)? = nil

        def initialize(db_path : String | Path, sessions_dir : String | Path? = nil)
          @path = Path[db_path].expand
          Dir.mkdir_p(@path.parent) unless Dir.exists?(@path.parent)
          @sessions_dir = sessions_dir ? Path[sessions_dir] : @path.parent / "sessions"
          uri = "sqlite3:#{@path.to_s.gsub('\\', '/')}" \
                "?initial_pool_size=1&max_pool_size=1&checkout_timeout=5"
          @db = ::DB.open(uri)
          # Pi 口径（§15.1 WAL）：WAL + synchronous=NORMAL——掉电可丢最新一笔，进程级强杀不丢
          @db.exec("PRAGMA journal_mode=WAL")
          @db.exec("PRAGMA synchronous=NORMAL")
          @db.exec("PRAGMA busy_timeout=5000")
          # schema 版本化迁移（time-semantics-storage.md §6）：读 user_version 逐版本
          # 前推，每版本单事务、失败整体回滚——存量库零手工动作，新库直达最新
          applied = SchemaMigrator.migrate(@db)
          applied_note = applied.empty? ? "" : ", applied #{applied.join(",")}"
          # v14 键回填（#429）：只在本次真正前推到 14 时跑一次，老库升级与
          # 新库都恰好执行一次；之后的键由写路径 touch 落行，不再兜底扫描。
          if applied.includes?(14)
            backfill = backfill_session_rows
            Sebas::Log.info do
              "sessions backfill (migration v14): inserted=#{backfill.inserted} " \
              "unparsable_keys=#{backfill.unparsable}"
            end
            if backfill.unparsable > 0
              Sebas::Log.warn do
                "sessions backfill: #{backfill.unparsable} legacy session key(s) have no parsable " \
                "agent_id; rows kept with agent_id='#{SessionKey::UNKNOWN_AGENT_ID}'"
              end
            end
          end
          # v20 来源回填（来源元数据）：完成标记未落即执行、失败留待下次启动重试。
          # 先算后记——Log 块只在级别放行时才求值，副作用不得放进日志块。
          if sourced = backfill_transcript_sources_if_due(SchemaMigrator.current_version(@db))
            Sebas::Log.info { "transcript source backfill (migration v20): rows=#{sourced}" }
          end
          Sebas::Log.info do
            "store opened: #{@path} (journal_mode=#{@db.scalar("PRAGMA journal_mode")}, " \
            "schema v#{SchemaMigrator.current_version(@db)}#{applied_note})"
          end
        end

        def close : Nil
          @closed = true
          @db.close
        end

        # ---- 提交级幂等：intents（requestId = 入站事件 ID，§7.3）----

        # 意图先落库；同 requestId 二次投递返回 false（不产生第二行、不重跑）
        def record_intent(request_id : String, kind : String, payload : String? = nil) : Bool
          rows = @db.exec(
            "INSERT OR IGNORE INTO intents (id, kind, payload, status, created_at) VALUES (?, ?, ?, 'pending', ?)",
            request_id, kind, payload, now
          ).rows_affected
          rows > 0
        end

        # 启动恢复：未完成 intents（pending/dispatched）→ 重新投递队列（M0-WP8 强杀续跑）
        record IntentRow, id : String, kind : String, payload : String, status : String

        # 前缀查询 intents（触发器/管理面 runs.list 复用）
        def intents_with_prefix(prefix : String) : Array(IntentRow)
          rows = [] of IntentRow
          @db.query("SELECT id, kind, payload, status FROM intents WHERE id LIKE ? || '%' ORDER BY created_at", prefix) do |result_set|
            result_set.each do
              rows << IntentRow.new(result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String))
            end
          end
          rows
        end

        # ---- append-only 事件账本（§7.4；runs 回放审计 M2-WP6 消费）----

        record LedgerRow, id : Int64, ts : String, run_id : String, kind : String, payload : String

        def ledger_append(run_id : String, kind : String, payload : String = "") : Nil
          @db.exec("INSERT INTO ledger (ts, run_id, kind, payload) VALUES (?, ?, ?, ?)",
            now, run_id, kind, payload)
        end

        def ledger_replay(run_id : String) : Array(LedgerRow)
          rows = [] of LedgerRow
          @db.query("SELECT id, ts, run_id, kind, payload FROM ledger WHERE run_id = ? ORDER BY id", run_id) do |result_set|
            result_set.each do
              rows << LedgerRow.new(result_set.read(Int64), result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String))
            end
          end
          rows
        end

        # ---- 任务 lease（§7.4：租约+过期回收）----

        # 获取租约：已存在且未过期 → false；过期/不存在 → 取得（重派口径）
        def lease_acquire(task_id : String, owner : String, ttl : Time::Span = 60.seconds) : Bool
          existing = @db.query_one?("SELECT owner, expires_at FROM leases WHERE task_id = ?", task_id) do |result_set|
            {result_set.read(String), result_set.read(String)}
          end
          if existing
            _, expires = existing
            return false if ::Time.parse_rfc3339(expires) > ::Time.utc # 未过期：他人持有
            @db.exec("DELETE FROM leases WHERE task_id = ?", task_id)  # 过期回收
          end
          @db.exec("INSERT INTO leases (task_id, owner, expires_at) VALUES (?, ?, ?)",
            task_id, owner, (::Time.utc + ttl).to_rfc3339)
          true
        end

        def lease_heartbeat(task_id : String, owner : String, ttl : Time::Span = 60.seconds) : Bool
          changed = @db.exec("UPDATE leases SET expires_at = ? WHERE task_id = ? AND owner = ?",
            (::Time.utc + ttl).to_rfc3339, task_id, owner).rows_affected
          changed > 0
        end

        def lease_release(task_id : String, owner : String) : Nil
          @db.exec("DELETE FROM leases WHERE task_id = ? AND owner = ?", task_id, owner)
        end

        # 回收所有过期租约（返回被回收的 task ids）
        def lease_reap_expired : Array(String)
          ids = [] of String
          @db.query("SELECT task_id FROM leases WHERE expires_at <= ?", ::Time.utc.to_rfc3339) do |result_set|
            result_set.each { ids << result_set.read(String) }
          end
          ids.each { |id| @db.exec("DELETE FROM leases WHERE task_id = ?", id) }
          ids
        end

        # run task 状态（不存在返回 nil；不抛行缺失异常）
        def task_status?(task_id : String) : String?
          @db.query_one?("SELECT status FROM tasks WHERE id = ?", task_id, as: String)
        end

        # 任务状态迁移时刻（ISO-8601）：成员「成功先后」的唯一可持久化证据（any 判定）。
        def task_updated_at(task_id : String) : String?
          @db.query_one?("SELECT updated_at FROM tasks WHERE id = ?", task_id, as: String)
        end

        # owner 的全部子任务（Pi ownership 找回口径，M3-WP3）
        def tasks_by_owner(owner_task_id : String) : Array(TaskRow)
          rows = [] of TaskRow
          @db.query("SELECT #{TASK_COLUMNS} FROM tasks WHERE owner_task_id = ? ORDER BY id", owner_task_id) do |result_set|
            result_set.each { rows << read_task(result_set) }
          end
          rows
        end

        # 某 workflow 的非终态 run（M9.2-WP2 #709 delete 的 in-flight 保护，
        # 契约 §3.5）：kind='run' 且 id 前缀 run:<workflow_id>:，状态不在终态集合。
        # 终态集合与 runs 口径一致：done / failed / stopped / cancelled。
        def unfinished_runs_for(workflow_id : String) : Array(String)
          rows = [] of String
          @db.query(
            "SELECT id FROM tasks WHERE kind = 'run' AND id LIKE ? " \
            "AND status NOT IN ('done', 'failed', 'stopped', 'cancelled') ORDER BY id",
            "run:#{workflow_id}:%"
          ) do |result_set|
            result_set.each { rows << result_set.read(String) }
          end
          rows
        end

        # run 行 + payload（runs.list 的唯一取数点）：kind='run'，按 updated_at 倒序。
        # statuses 传终态集合（done/failed/stopped/cancelled/interrupted）即原
        # terminal_runs 口径，传 nil 即原 all_runs 口径（任意状态）；
        # interrupted 是 RunRecovery 待裁决态，单列可见（契约 §3.8）。
        # 无 task 行的纯 intent run 不在本表（runs.get 仍可见）。
        def runs_with_payload(statuses : Array(String)?) : Array(RunRowWithPayload)
          rows = [] of RunRowWithPayload
          sql = "SELECT id, status, updated_at, payload FROM tasks WHERE kind = 'run'"
          sql += " AND status IN (#{statuses.map { "?" }.join(", ")})" if statuses
          sql += " ORDER BY updated_at DESC, id DESC"
          args = statuses || [] of String
          @db.query(sql, args: args) do |result_set|
            result_set.each do
              rows << RunRowWithPayload.new(result_set.read(String), result_set.read(String),
                result_set.read(String), result_set.read(String?))
            end
          end
          rows
        end

        def unfinished_intents : Array(IntentRow)
          rows = [] of IntentRow
          @db.query("SELECT id, kind, payload, status FROM intents WHERE status IN ('pending', 'dispatched') ORDER BY created_at") do |result_set|
            result_set.each do
              rows << IntentRow.new(result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String))
            end
          end
          rows
        end

        def intent_status(request_id : String) : String?
          @db.query_one?("SELECT status FROM intents WHERE id = ?", request_id, as: String)
        end

        def finish_intent(request_id : String, status : String) : Nil
          raise StoreError.new("unknown intent #{request_id}") unless {"dispatched", "done", "failed"}.includes?(status)
          @db.exec("UPDATE intents SET status = ? WHERE id = ?", status, request_id)
        end

        # ---- 任务树：phase checkpoint（重放单位 = phase，§7.2）----

        def create_task(id : String, kind : String, parent_id : String? = nil,
                        owner_task_id : String? = nil, payload : String? = nil) : TaskRow
          @db.exec(
            "INSERT INTO tasks (id, parent_id, kind, status, phase, payload, restart_count, owner_task_id, created_at, updated_at) " \
            "VALUES (?, ?, ?, 'running', 0, ?, 0, ?, ?, ?)",
            id, parent_id, kind, payload, owner_task_id, now, now
          )
          task!(id)
        end

        # phase 尾 commit checkpoint：崩溃后从最后一个 checkpoint 续跑
        def checkpoint(task_id : String, phase : Int32) : Nil
          changed = @db.exec("UPDATE tasks SET phase = ?, updated_at = ? WHERE id = ?", phase, now, task_id).rows_affected
          raise StoreError.new("unknown task #{task_id}") if changed == 0
        end

        def complete_task(task_id : String, result : String? = nil) : Nil
          changed = @db.exec("UPDATE tasks SET status = 'done', result = ?, updated_at = ? WHERE id = ?",
            result, now, task_id).rows_affected
          raise StoreError.new("unknown task #{task_id}") if changed == 0
        end

        def fail_task(task_id : String, error : String? = nil) : Nil
          changed = @db.exec("UPDATE tasks SET status = 'failed', result = ?, updated_at = ? WHERE id = ?",
            error, now, task_id).rows_affected
          raise StoreError.new("unknown task #{task_id}") if changed == 0
        end

        # 控制命令 /stop（M6.5-WP3 #266）：turn 任务落终态 stopped——区别于
        # failed（模型/工具出错）与 done（正常终答），审计上可区分人工中止。
        def stop_task(task_id : String, note : String? = nil) : Nil
          changed = @db.exec("UPDATE tasks SET status = 'stopped', result = ?, updated_at = ? WHERE id = ?",
            note, now, task_id).rows_affected
          raise StoreError.new("unknown task #{task_id}") if changed == 0
        end

        def task(id : String) : TaskRow
          task!(id)
        end

        # 启动恢复：running 状态的任务视为被打断（崩溃续跑入口，M0-WP8 演练用）。
        # restart_count+1；达到 restartLimit 的任务终止为 failed（崩溃循环防护）。
        # 返回可续跑任务（含最近 checkpoint phase）。
        def recover!(restart_limit : Int32 = DEFAULT_RESTART_LIMIT) : Array(TaskRow)
          @db.exec("UPDATE tasks SET status = 'interrupted', restart_count = restart_count + 1, updated_at = ? WHERE status = 'running'", now)
          @db.exec("UPDATE tasks SET status = 'failed', result = 'restart limit exceeded', updated_at = ? WHERE status = 'interrupted' AND restart_count >= ?", now, restart_limit)
          resumed = query_tasks("status = 'interrupted'")
          Sebas::Log.info { "recover: #{resumed.size} interrupted task(s) resumable" }
          resumed
        end

        # 引擎恢复执行入口：interrupted → running（再次崩溃由 recover! 记入 restart_count）
        def resume_task(task_id : String) : Nil
          changed = @db.exec("UPDATE tasks SET status = 'running', updated_at = ? WHERE id = ?", now, task_id).rows_affected
          raise StoreError.new("unknown task #{task_id}") if changed == 0
        end

        TASK_COLUMNS = "id, parent_id, kind, status, phase, restart_count, owner_task_id"

        EXPECTATION_COLUMNS = "id, fork_id, parent_task_id, parent_session, mode, deadline, members, settled_count, status, result, created_at, updated_at"

        private def query_tasks(where : String) : Array(TaskRow)
          rows = [] of TaskRow
          @db.query("SELECT #{TASK_COLUMNS} FROM tasks WHERE #{where}") do |result_set|
            result_set.each { rows << read_task(result_set) }
          end
          rows
        end

        private def task!(id : String) : TaskRow
          @db.query_one("SELECT #{TASK_COLUMNS} FROM tasks WHERE id = ?", id) { |result_set| read_task(result_set) }
        end

        # 位置式读取（crystal-db 不支持任意 record 的 as: 映射）
        private def read_task(result_set : ::DB::ResultSet) : TaskRow
          id = result_set.read(String)
          parent_id = result_set.read(String?)
          kind = result_set.read(String)
          status = result_set.read(String)
          phase = result_set.read(Int64).to_i32
          restart_count = result_set.read(Int64).to_i32
          owner_task_id = result_set.read(String?)
          TaskRow.new(id, parent_id, kind, status, phase, restart_count, owner_task_id)
        end

        # ---- 决策级幂等：memo first-write-wins（§7.3）----

        # join.report 落库、memo 幂等标记与分身会话归档的原子提交（#152 CodeRabbit
        # + #410）：同一事务内多条语句（max_pool_size=1，块内复用 checkout 的方法
        # 会死锁，故实现为单方法而非通用 transaction 块）。
        # 归档（#410 §3.2）：先按成员会话键补行（touch 未覆盖时兜底），再把该
        # fork 下所有分身会话置为 archived——报告行与归档状态同事务可见，任一步
        # 失败整体回滚（不留「有报告无归档」的半状态）。
        # 附带 JSONL 归档（append_transcript 同款双写；JSONL 失败抛错前 DB 已提交，
        # 重放被 memo 挡住——缺 JSONL 行可由 DB 权威重建，另卡）。
        def write_join_report(session_key : String, content : String, memo_key : String,
                              memo_value : String, fork_id : String,
                              member_session_keys : Array(String)) : Nil
          written : TranscriptRow? = nil
          @db.transaction do |tx|
            conn = tx.connection
            created = ::Time.utc.to_rfc3339
            result = conn.exec("INSERT INTO transcripts (session_key, role, content, created_at) VALUES (?, ?, ?, ?)",
              session_key, "system", content, created)
            written = TranscriptRow.new(result.last_insert_id, session_key, "system", content, created)
            conn.exec("INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?) " \
                      "ON CONFLICT(key) DO UPDATE SET value = excluded.value", memo_key, memo_value, created)
            archive_fork_members(conn, fork_id, member_session_keys, created)
            append_jsonl(session_key, "system", content, created)
          end
          # 提交后再发事件（持锁路径内不 publish；见 #265 契约）
          emit_transcript_appended(written) if written
        end

        # 分身会话归档（#410 §3.2）的两句 SQL 都跑在调用方事务的连接上：不新开
        # 事务、不经 @db checkout（max_pool_size=1 池死锁），也不调
        # Lifecycle::Store#archive（那会触发 session.end hook 与 compaction，
        # 分身结论已随 join.report 进父会话，无需压缩路径）。
        private def archive_fork_members(conn : ::DB::Connection, fork_id : String,
                                         member_session_keys : Array(String), at : String) : Nil
          member_session_keys.each do |member_key|
            # 补行：touch 未装配/失败时成员会话行不存在，直接建为 archived
            # （既有行保持原 status/kind，随后的 UPDATE 统一收口）
            agent_id = member_key.split(":")[1]? || "unknown"
            conn.exec(
              "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
              "VALUES (?, ?, 'fork_child', ?, 'archived', ?, ?) ON CONFLICT(session_key) DO NOTHING",
              member_key, agent_id, fork_id, at, at)
          end
          conn.exec("UPDATE sessions SET status = 'archived' " \
                    "WHERE fork_id = ? AND kind = 'fork_child' AND status != 'archived'", fork_id)
        end

        def memo_put(key : String, value : String) : String
          @db.exec("INSERT OR IGNORE INTO memos (key, value, created_at) VALUES (?, ?, ?)", key, value, now)
          @db.query_one("SELECT value FROM memos WHERE key = ?", key, as: String)
        end

        # 执行权原子认领（M5.1-WP4 #350 review 意见①）：INSERT OR IGNORE 恰一胜——
        # 并发恢复/租约接管竞态下恰一进程获得动作执行权；false = 键已存在
        # （他者持有 running 或历史终态残留），调用方按既存值分派，不盲重放。
        def memo_insert?(key : String, value : String) : Bool
          @db.exec(
            "INSERT OR IGNORE INTO memos (key, value, created_at) VALUES (?, ?, ?)", key, value, now
          ).rows_affected > 0
        end

        def memo_get(key : String) : String?
          @db.query_one?("SELECT value FROM memos WHERE key = ?", key, as: String)
        end

        # 状态机值更新（intent→done/failed）：单写者内覆盖，不影响决策级 memo 的 FWW 语义
        def memo_replace(key : String, value : String) : Nil
          sql = "INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?) " \
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value"
          @db.exec(sql, key, value, now)
        end

        # 删除 memo 条目（M11-WP4 #930 名称缓存刷新成功后清失败退避标记）。
        def memo_delete(key : String) : Nil
          @db.exec("DELETE FROM memos WHERE key = ?", key)
        end

        # 会话转录：SQLite 权威 + JSONL 人可读归档双写（§6.1，A4 升级）。

        # event.transcript.appended 的发布出口（M6.5-WP2，#265）。载荷编码留给
        # 组合根闭包（Admin::IPC.event_line），本层不依赖 admin；nil = 未装配。
        # 只在 DB 提交之后调用：回调里可以安全读库（含其它会话）而不撞池。
        property on_transcript_appended : Proc(String, Hash(String, JSON::Any), Nil)? = nil

        # 返回落库行（含持久游标 id）：调用方可据此做增量对账或转发事件。
        # source：消息来源（外部渠道入站的 user 行必带，内部写入省略）；JSONL
        # 归档与 transcript.appended 事件同步带出。
        def append_transcript(session_key : String, role : String, content : String,
                              source : Bus::MessageSource? = nil) : TranscriptRow
          content = Bus::InboundSanitize.text(content)
          source = sanitized_transcript_source(source)
          row = append_transcript_row(session_key, role, content, source)
          append_jsonl(session_key, role, content, row.created_at, source)
          emit_transcript_appended(row)
          row
        end

        # 入站 scrub 纵深防御（M12.3-WP3 #1040）：来源 subject/sender_name 非法
        # UTF-8 落库/JSONL 前替换为 U+FFFD；合法内容逐字节不变。
        private def sanitized_transcript_source(source : Bus::MessageSource?) : Bus::MessageSource?
          return unless source
          subject = source.subject.try { |value| Bus::InboundSanitize.text(value) }
          sender_name = source.sender_name.try { |value| Bus::InboundSanitize.text(value) }
          return source if subject == source.subject && sender_name == source.sender_name
          Bus::MessageSource.new(source.channel, source.account, source.peer,
            source.conversation_type, source.sender_id, source.thread_id, subject, sender_name)
        end

        # DB 行写入（返回落库行；JSONL 归档与事件由调用方决定是否同批）
        private def append_transcript_row(session_key : String, role : String, content : String,
                                          source : Bus::MessageSource? = nil) : TranscriptRow
          created = now
          result = @db.exec("INSERT INTO transcripts (session_key, role, content, created_at, source) VALUES (?, ?, ?, ?, ?)",
            session_key, role, content, created, source.try(&.to_json))
          TranscriptRow.new(result.last_insert_id, session_key, role, content, created, source)
        end

        private def emit_transcript_appended(row : TranscriptRow) : Nil
          sink = @on_transcript_appended
          return unless sink
          payload = {
            "session_key" => JSON::Any.new(row.session_key),
            "cursor"      => JSON::Any.new(row.id),
            "role"        => JSON::Any.new(row.role),
            "content"     => JSON::Any.new(row.content),
            "created_at"  => JSON::Any.new(row.created_at),
          } of String => JSON::Any
          payload["source"] = JSON.parse(row.source.to_json) if row.source
          begin
            sink.call("transcript.appended", payload)
          rescue ex
            Sebas::Log.warn(exception: ex) { "transcript.appended event skipped (session=#{row.session_key})" }
          end
        end

        private def append_jsonl(session_key : String, role : String, content : String, created : String,
                                 source : Bus::MessageSource? = nil) : Nil
          Dir.mkdir_p(@sessions_dir) unless Dir.exists?(@sessions_dir)
          entry = {ts: created, session_key: session_key, role: role, content: content}
          entry = entry.merge({source: source}) if source
          File.open(jsonl_path(session_key), "a") do |io|
            io.puts(entry.to_json)
          end
        end

        # 管理面：会话键列表（sessions.list）
        def session_keys : Array(String)
          keys = [] of String
          @db.query("SELECT DISTINCT session_key FROM transcripts ORDER BY session_key") do |result_set|
            result_set.each { keys << result_set.read(String) }
          end
          keys
        end

        # after_cursor 非空时只取 id > 游标的行（M6.5-WP2 #265 增量对账）；
        # id 升序即提交顺序，游标因此可与事件里的 cursor 直接比较。
        def transcripts(session_key : String, after_cursor : Int64? = nil) : Array(TranscriptRow)
          rows = [] of TranscriptRow
          sql = "SELECT id, session_key, role, content, created_at, source FROM transcripts WHERE session_key = ?"
          args = [] of ::DB::Any
          args << session_key
          if cursor = after_cursor
            sql += " AND id > ?"
            args << cursor
          end
          @db.query("#{sql} ORDER BY id", args: args) do |result_set|
            result_set.each { rows << read_transcript(result_set) }
          end
          rows
        end

        # 当前最大转写 id（M11.3-WP4 #959：巩固游标首次启用取此值，不回填历史）。
        def max_transcript_id : Int64?
          @db.query_one?("SELECT MAX(id) FROM transcripts", as: Int64?)
        end

        # 位置式读取转写行（crystal-db 不支持任意 record 的 as: 映射）
        private def read_transcript(result_set : ::DB::ResultSet) : TranscriptRow
          id = result_set.read(Int64)
          session_key = result_set.read(String)
          role = result_set.read(String)
          content = result_set.read(String)
          created_at = result_set.read(String)
          TranscriptRow.new(id, session_key, role, content, created_at, read_source(result_set))
        end

        # 会话键含路径非法字符（":" 等），清洗并追加短哈希保证唯一（§3.3）
        private def jsonl_path(session_key : String) : Path
          safe = session_key.gsub(/[^A-Za-z0-9._-]/, "_")
          digest = ::Digest::SHA256.hexdigest(session_key)[0, 8]
          @sessions_dir / "#{safe}-#{digest}.jsonl"
        end

        # ---- FTS5 检索（§6.2）：记忆与会话全文索引 ----

        def index_memory(kind : String, key : String, body : String) : Nil
          # M11.5-WP1 #971：按 key 删除加 kind 限定，删除不再波及同键的他类行
          # （例如会话索引行与 memory 行同键时，memory.save 不得清掉会话行）。
          @db.exec("DELETE FROM search WHERE key = ? AND kind = ?", key, kind)
          @db.exec("INSERT INTO search (kind, key, body) VALUES (?, ?, ?)", kind, key, body)
        end

        # 按 key 删除索引（M11.3-WP3 #958）：kind 可选限定，供笔记删除/改名同步。
        def delete_memory(key : String, kind : String? = nil) : Nil
          if kind
            @db.exec("DELETE FROM search WHERE key = ? AND kind = ?", key, kind)
          else
            @db.exec("DELETE FROM search WHERE key = ?", key)
          end
        end

        # 某类记忆的现有 key（回填/目录 watch 清理陈旧笔记索引用；prefix 为内存过滤）。
        def memory_keys(kind : String, prefix : String = "") : Array(String)
          keys = [] of String
          @db.query("SELECT key FROM search WHERE kind = ? ORDER BY key", kind) do |result_set|
            result_set.each do
              key = result_set.read(String)
              keys << key if prefix.empty? || key.starts_with?(prefix)
            end
          end
          keys
        end

        # 全文检索；可选 kind 过滤（M11.3-WP3 #958）。owner_agent 非空时，
        # kind=note 的行只返回 key 以 "<owner_agent>:" 开头的条目（模型侧归属过滤）。
        # M11.5-WP1 #971：缺省排除 kind='session'（会话行只经 search_transcripts 按
        # 范围读取）；显式 kind='session' 同样收敛为空，与 memory.search 工具侧口径一致。
        def search_memory(query : String, limit : Int32 = 20, kind : String? = nil,
                          owner_agent : String? = nil, offset : Int32 = 0) : Array(SearchRow)
          return [] of SearchRow if query.strip.empty?
          return [] of SearchRow if kind == "session"
          sql = "SELECT kind, key, body FROM search WHERE search MATCH ? AND kind != 'session'"
          args = [] of ::DB::Any
          args << query
          if kind
            sql += " AND kind = ?"
            args << kind
          end
          if owner = owner_agent
            prefix = "#{owner}:"
            sql += " AND (kind != 'note' OR substr(key, 1, ?) = ?)"
            args << prefix.size
            args << prefix
          end
          sql += " ORDER BY rank LIMIT ? OFFSET ?"
          args << limit
          args << offset
          rows = [] of SearchRow
          @db.query(sql, args: args) do |result_set|
            result_set.each { rows << SearchRow.new(result_set.read(String), result_set.read(String), result_set.read(String)) }
          end
          rows
        rescue ex : ::DB::Error | ::SQLite3::Exception
          # FTS5 语法错误（如裸引号）不炸调用方（SQLite3::Exception 非 DB::Error 子类）
          Sebas::Log.warn { "fts query rejected: #{ex.message}" }
          [] of SearchRow
        end

        # 管理面/枚举用的非会话索引行（空 query 场景）：按最近写入（rowid 降序）
        # 返回；owner_agent 非空时 note 仍按 key 前缀做归属过滤（与 search_memory 同口径）。
        # 非 FTS 查询；调用方必须先在服务层校验 limit / offset。
        def memory_entries(kind : String? = nil, owner_agent : String? = nil,
                           limit : Int32 = 20, offset : Int32 = 0) : Array(SearchRow)
          return [] of SearchRow if kind == "session"
          sql = "SELECT kind, key, body FROM search WHERE kind != 'session'"
          args = [] of ::DB::Any
          if kind
            sql += " AND kind = ?"
            args << kind
          end
          if owner = owner_agent
            prefix = "#{owner}:"
            sql += " AND (kind != 'note' OR substr(key, 1, ?) = ?)"
            args << prefix.size
            args << prefix
          end
          sql += " ORDER BY rowid DESC LIMIT ? OFFSET ?"
          args << limit
          args << offset
          rows = [] of SearchRow
          @db.query(sql, args: args) do |result_set|
            result_set.each { rows << SearchRow.new(result_set.read(String), result_set.read(String), result_set.read(String)) }
          end
          rows
        end

        # 与 memory_entries 同过滤口径的总数（管理面分页与枚举头）。
        def memory_entries_count(kind : String? = nil, owner_agent : String? = nil) : Int64
          return 0_i64 if kind == "session"
          sql = "SELECT COUNT(*) FROM search WHERE kind != 'session'"
          args = [] of ::DB::Any
          if kind
            sql += " AND kind = ?"
            args << kind
          end
          if owner = owner_agent
            prefix = "#{owner}:"
            sql += " AND (kind != 'note' OR substr(key, 1, ?) = ?)"
            args << prefix.size
            args << prefix
          end
          @db.query_one(sql, args: args, as: Int64)
        end

        # 与 search_memory 同过滤口径的命中总数（管理面 query 模式分页头）。
        def search_memory_count(query : String, kind : String? = nil,
                                owner_agent : String? = nil) : Int64
          return 0_i64 if query.strip.empty? || kind == "session"
          sql = "SELECT COUNT(*) FROM search WHERE search MATCH ? AND kind != 'session'"
          args = [] of ::DB::Any
          args << query
          if kind
            sql += " AND kind = ?"
            args << kind
          end
          if owner = owner_agent
            prefix = "#{owner}:"
            sql += " AND (kind != 'note' OR substr(key, 1, ?) = ?)"
            args << prefix.size
            args << prefix
          end
          @db.query_one(sql, args: args, as: Int64)
        rescue ex : ::DB::Error | ::SQLite3::Exception
          Sebas::Log.warn { "fts query rejected: #{ex.message}" }
          0_i64
        end

        # ---- 会话输入调度持久化（session-input-scheduling.md §5；M3-WP1）----
        #
        # admission 原子性（契约 §4.2）：去重（event_id 主键）、原文持久化、
        # 加入批次在同一 SQLite 事务内完成，成功才对渠道 ACK。
        # 返回 false = 同 event_id 已存在（重复投递，幂等不重跑）。

        def admit_session_input(env : ::Sebas::Sessions::Scheduling::InputEnvelope, batch : ::Sebas::Sessions::Scheduling::Batch,
                                position : Int64) : Bool
          inserted = false
          @db.transaction do |tx|
            connection = tx.connection
            # 去重先于状态守卫：同 event_id 重投（即使其原批次已被 seal）按幂等
            # 返回 false，不抛错——文档契约「同 event_id 二次投递返回 false」
            dup_rows = connection.exec(
              "INSERT OR IGNORE INTO session_inputs " \
              "(event_id, session_key, source, sender, received_seq, received_at, source_occurred_at, payload, policy_snapshot, status, batch_id) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'batched', ?)",
              env.event_id, env.session_key, env.source, env.sender, env.received_seq,
              env.received_at, env.source_occurred_at, env.payload,
              env.policy_snapshot.to_json, batch.batch_id
            ).rows_affected
            next unless dup_rows > 0
            # 状态守卫在去重之后：新事件才需要批次为 collecting
            stored_status = connection.query_one?(
              "SELECT status FROM session_batches WHERE batch_id = ?", batch.batch_id, as: String)
            unless stored_status == ::Sebas::Sessions::Scheduling::BatchStatus::Collecting.to_s
              raise StoreError.new("batch #{batch.batch_id} is #{stored_status || "missing"}, not collecting — admission rejected")
            end
            inserted = true
            connection.exec(
              "INSERT INTO session_batch_members (event_id, batch_id, position) VALUES (?, ?, ?)",
              env.event_id, batch.batch_id, position
            )
            # 扩展批次的持久序号范围（批次记录须反映其实际覆盖的接收序）
            connection.exec(
              "UPDATE session_batches SET last_seq = MAX(last_seq, ?) WHERE batch_id = ?",
              env.received_seq, batch.batch_id
            )
          end
          inserted
        end

        # 去重前置探测（admission 序：先探重再建批，避免 duplicate 路径留孤儿批次；
        # 竞态仍由 admit_session_input 的 event_id 主键原子守卫兜底）
        # admission 解析结果回查（M4.5-WP6/#176）：replay 时按 event_id 取
        # envelope 的 session_key 作为 admitted_session——binding 热换不影响
        # 在途/未完成事件归属（无 envelope 行返回 nil，调用方回落 binding 解析）
        def session_input_session_key(event_id : String) : String?
          @db.query_one?(
            "SELECT session_key FROM session_inputs WHERE event_id = ?", event_id, as: String
          )
        end

        # 最近一次 admission 的原始事件载荷（M11-WP3 #929）：Lifecycle#touch 在
        # 首次登记会话时据此取入站 ConversationTarget 的会话形态，避免各渠道
        # 调用方各传一份。无输入（如 sessions.ensure 预登记）返回 nil。
        def latest_session_input_payload(session_key : String) : String?
          @db.query_one?(
            "SELECT payload FROM session_inputs WHERE session_key = ? " \
            "ORDER BY received_seq DESC, received_at DESC LIMIT 1",
            session_key, as: String
          )
        end

        def session_input?(event_id : String) : Bool
          count = @db.query_one("SELECT COUNT(*) FROM session_inputs WHERE event_id = ?", event_id, as: Int64)
          count.positive?
        end

        def create_session_batch(batch : ::Sebas::Sessions::Scheduling::Batch) : Nil
          @db.exec(
            "INSERT INTO session_batches (batch_id, session_key, status, policy_snapshot, first_seq, last_seq, seal_reason, created_at, sealed_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            batch.batch_id, batch.session_key, batch.status.to_s, batch.policy_snapshot.to_json,
            batch.first_seq, batch.last_seq, batch.seal_reason, batch.created_at, batch.sealed_at
          )
        end

        # 新批 admission 原子原语（批次行 + 首个输入同事务）：消除「批次行已建、
        # 输入未落」的崩溃窗口——该窗口会留下孤儿空批并占用 batch_id 序号
        # （下一条同序号 admit 撞批次主键，admission 永久毒化）。
        # 返回 false = 输入 event_id 已存在（主键守卫兜底），事务内已回滚。
        def admit_new_batch(batch : ::Sebas::Sessions::Scheduling::Batch, env : ::Sebas::Sessions::Scheduling::InputEnvelope,
                            position : Int64) : Bool
          inserted = false
          @db.transaction do |tx|
            connection = tx.connection
            connection.exec(
              "INSERT INTO session_batches (batch_id, session_key, status, policy_snapshot, first_seq, last_seq, seal_reason, created_at, sealed_at) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
              batch.batch_id, batch.session_key, batch.status.to_s, batch.policy_snapshot.to_json,
              batch.first_seq, batch.last_seq, batch.seal_reason, batch.created_at, batch.sealed_at
            )
            dup_rows = connection.exec(
              "INSERT OR IGNORE INTO session_inputs " \
              "(event_id, session_key, source, sender, received_seq, received_at, source_occurred_at, payload, policy_snapshot, status, batch_id) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'batched', ?)",
              env.event_id, env.session_key, env.source, env.sender, env.received_seq,
              env.received_at, env.source_occurred_at, env.payload,
              env.policy_snapshot.to_json, batch.batch_id
            ).rows_affected
            # crystal-db 语义：事务块正常返回即提交，仅异常才回滚——守卫路径必须
            # raise DB::Rollback 显式回滚（否则批次行残留并毒化该 batch_id 序号）
            raise ::DB::Rollback.new unless dup_rows > 0
            inserted = true
            connection.exec(
              "INSERT INTO session_batch_members (event_id, batch_id, position) VALUES (?, ?, ?)",
              env.event_id, batch.batch_id, position
            )
            connection.exec(
              "UPDATE session_batches SET last_seq = MAX(last_seq, ?) WHERE batch_id = ?",
              env.received_seq, batch.batch_id
            )
          end
          inserted
        end

        # 受守卫批次收敛（批次迁移 + 成员输入迁移同一事务）：守卫失败（状态已变）
        # 整组回滚返回 false——陈旧回调/恢复改判不会留下半收敛状态。
        # moves 逐条执行：only 为 nil 迁移全部 from 态成员，否则仅迁移列表内 event_id。
        # 批次墙钟（runtime-benchmark.md §3.1）：Running→Done/Failed 在同一 UPDATE 内
        # 顺带写 settled_at（不加每事件 UPDATE）；Running→Queued 回退在同一 UPDATE 清空
        # dispatched_at 与 settled_at，下次派发重写 dispatched_at。墙钟仅作批次级对账，
        # 不用于精确段耗时差值（精确耗时归 harness 单调时钟采样）。
        record MemberMove, from : ::Sebas::Sessions::Scheduling::InputStatus,
          to : ::Sebas::Sessions::Scheduling::InputStatus, only : Array(String)?

        # 私有哨兵：批次守卫失败时中止事务（DB::Transaction 自动回滚）
        private class SettleConflict < ::Exception; end

        def settle_batch(batch_id : String, batch_from : ::Sebas::Sessions::Scheduling::BatchStatus,
                         batch_to : ::Sebas::Sessions::Scheduling::BatchStatus,
                         moves : Array(MemberMove), seal_reason : String? = nil) : Bool
          committed = false
          begin
            @db.transaction do |tx|
              connection = tx.connection
              if seal_reason
                changed = connection.exec(
                  "UPDATE session_batches SET status = ?, seal_reason = ?, sealed_at = ? WHERE batch_id = ? AND status = ?",
                  batch_to.to_s, seal_reason, now, batch_id, batch_from.to_s
                ).rows_affected
              elsif batch_from == ::Sebas::Sessions::Scheduling::BatchStatus::Running &&
                    batch_to == ::Sebas::Sessions::Scheduling::BatchStatus::Queued
                # Running→Queued 回退（恢复改判 / dispatch 交接失败）：清空阶段墙钟，
                # settled_at 归空后由下次 Running→Done/Failed 重写；dispatched_at 一并
                # 清空由下次 Queued→Running 重写（attempt 语义不把上次 dispatched 覆盖成一次）
                changed = connection.exec(
                  "UPDATE session_batches SET status = ?, dispatched_at = NULL, settled_at = NULL " \
                  "WHERE batch_id = ? AND status = ?",
                  batch_to.to_s, batch_id, batch_from.to_s
                ).rows_affected
              elsif batch_from == ::Sebas::Sessions::Scheduling::BatchStatus::Running &&
                    (batch_to == ::Sebas::Sessions::Scheduling::BatchStatus::Done ||
                    batch_to == ::Sebas::Sessions::Scheduling::BatchStatus::Failed)
                # Running→Done/Failed 收敛：settled_at 与状态同语句落库（既有事务内）
                changed = connection.exec(
                  "UPDATE session_batches SET status = ?, settled_at = ? WHERE batch_id = ? AND status = ?",
                  batch_to.to_s, now, batch_id, batch_from.to_s
                ).rows_affected
              else
                changed = connection.exec(
                  "UPDATE session_batches SET status = ? WHERE batch_id = ? AND status = ?",
                  batch_to.to_s, batch_id, batch_from.to_s
                ).rows_affected
              end
              raise SettleConflict.new("batch #{batch_id} not in #{batch_from}") unless changed > 0
              moves.each do |move|
                if only = move.only
                  only.each do |event_id|
                    connection.exec(
                      "UPDATE session_inputs SET status = ? WHERE event_id = ? AND status = ?",
                      move.to.to_s, event_id, move.from.to_s
                    )
                  end
                else
                  connection.exec(
                    "UPDATE session_inputs SET status = ? WHERE status = ? AND event_id IN " \
                    "(SELECT event_id FROM session_batch_members WHERE batch_id = ?)",
                    move.to.to_s, move.from.to_s, batch_id
                  )
                end
              end
              committed = true
            end
          rescue SettleConflict
          end
          committed
        end

        # 受守卫的状态迁移：WHERE status = from 保证迁移表由调用方（纯函数）裁决，
        # 返回 false = 状态已变（seal/新输入竞态由唯一约束 + 本守卫双保险）。
        # Queued→Running 在同一 UPDATE 写 dispatched_at（批次派发墙钟起点）；
        # Running→Queued 回退在同方法清空 dispatched_at/settled_at。
        def transition_session_batch(batch_id : String, from : ::Sebas::Sessions::Scheduling::BatchStatus,
                                     to : ::Sebas::Sessions::Scheduling::BatchStatus, seal_reason : String? = nil) : Bool
          if seal_reason
            changed = @db.exec(
              "UPDATE session_batches SET status = ?, seal_reason = ?, sealed_at = ? WHERE batch_id = ? AND status = ?",
              to.to_s, seal_reason, now, batch_id, from.to_s
            ).rows_affected
          elsif from == ::Sebas::Sessions::Scheduling::BatchStatus::Queued &&
                to == ::Sebas::Sessions::Scheduling::BatchStatus::Running
            changed = @db.exec(
              "UPDATE session_batches SET status = ?, dispatched_at = ? WHERE batch_id = ? AND status = ?",
              to.to_s, now, batch_id, from.to_s
            ).rows_affected
          elsif from == ::Sebas::Sessions::Scheduling::BatchStatus::Running &&
                to == ::Sebas::Sessions::Scheduling::BatchStatus::Queued
            changed = @db.exec(
              "UPDATE session_batches SET status = ?, dispatched_at = NULL, settled_at = NULL WHERE batch_id = ? AND status = ?",
              to.to_s, batch_id, from.to_s
            ).rows_affected
          elsif from == ::Sebas::Sessions::Scheduling::BatchStatus::Running &&
                (to == ::Sebas::Sessions::Scheduling::BatchStatus::Done ||
                to == ::Sebas::Sessions::Scheduling::BatchStatus::Failed)
            changed = @db.exec(
              "UPDATE session_batches SET status = ?, settled_at = ? WHERE batch_id = ? AND status = ?",
              to.to_s, now, batch_id, from.to_s
            ).rows_affected
          else
            changed = @db.exec(
              "UPDATE session_batches SET status = ? WHERE batch_id = ? AND status = ?",
              to.to_s, batch_id, from.to_s
            ).rows_affected
          end
          changed > 0
        end

        def transition_session_input(event_id : String, from : ::Sebas::Sessions::Scheduling::InputStatus,
                                     to : ::Sebas::Sessions::Scheduling::InputStatus) : Bool
          changed = @db.exec("UPDATE session_inputs SET status = ? WHERE event_id = ? AND status = ?",
            to.to_s, event_id, from.to_s).rows_affected
          changed > 0
        end

        # 批内成员整体迁移（dispatch/done 面）：以 members 关系批量迁移，返回迁移行数
        def transition_batch_inputs(batch_id : String, from : ::Sebas::Sessions::Scheduling::InputStatus,
                                    to : ::Sebas::Sessions::Scheduling::InputStatus) : Int64
          @db.exec(
            "UPDATE session_inputs SET status = ? WHERE status = ? AND event_id IN " \
            "(SELECT event_id FROM session_batch_members WHERE batch_id = ?)",
            to.to_s, from.to_s, batch_id
          ).rows_affected
        end

        # 本会话持久接收序号（契约 §4.2：以本地持久接收序保序，外部时间戳仅元数据）。
        # 同会话 admission 由 SessionScheduler 互斥串行，MAX+1 无竞态。
        def next_session_seq(session_key : String) : Int64
          @db.query_one(
            "SELECT COALESCE(MAX(received_seq), 0) + 1 FROM session_inputs WHERE session_key = ?",
            session_key, as: Int64
          )
        end

        # 会话待发批次（first_seq 序，head dispatch 用）
        def pending_batches(session_key : String) : Array(SessionBatchRow)
          query_batches("status IN ('sealed', 'queued') AND session_key = ?", session_key)
        end

        # 有界容量负载（契约 §6）：会话未完成批次（collecting/sealed/queued）数与成员字节量。
        # bytes 用 CAST BLOB 后 LENGTH 保证 UTF-8 字节口径。
        record PendingLoad, batches : Int64, bytes : Int64

        def pending_load(session_key : String) : PendingLoad
          batches = @db.query_one(
            "SELECT COUNT(*) FROM session_batches WHERE session_key = ? AND status IN ('collecting', 'sealed', 'queued')",
            session_key, as: Int64
          )
          bytes = @db.query_one(
            "SELECT COALESCE(SUM(LENGTH(CAST(i.payload AS BLOB))), 0) FROM session_batch_members m " \
            "JOIN session_inputs i ON i.event_id = m.event_id " \
            "JOIN session_batches b ON b.batch_id = m.batch_id " \
            "WHERE b.session_key = ? AND b.status IN ('collecting', 'sealed', 'queued')",
            session_key, as: Int64
          )
          PendingLoad.new(batches, bytes)
        end

        record SessionBatchRow, batch_id : String, session_key : String, status : String,
          policy_snapshot : String, first_seq : Int64, last_seq : Int64, seal_reason : String?,
          dispatched_at : String? = nil, settled_at : String? = nil

        record SessionInputRow, event_id : String, session_key : String, source : String,
          sender : String, received_seq : Int64, received_at : String,
          source_occurred_at : String?, payload : String, policy_snapshot : String,
          status : String, batch_id : String?

        record SessionSteerRow, steer_id : String, session_key : String, target_turn_id : String,
          target_generation : Int64, payload : String, status : String, reason : String?,
          created_at : String = "", dispatch_event_id : String? = nil

        private def now : String
          ::Time.utc.to_rfc3339
        end
      end # class Store（闭合迁自切分——SteerStoreMethods 段独立文件）
    end
  end
end
