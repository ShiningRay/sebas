# frozen_string_literal: true

require "../../log"
require "./context_audit_store"

# 话题段存储（M4x-TopicSeg-WP1 #539；契约 topic-segment-compaction.md §2/§3/§4）。
#
# 会话 = 按时间排列的话题段序列；段是 transcripts 上的**逻辑分区**，原文永不
# 改写/删除。本文件只交付段机制与随段发生的 sessions.status dormant⇄active
# 迁移；摘要内容的生成（LLM 压缩器 #424）、闲置封口作业（WP2）、turn 前缀
# 组装（WP3）与取回工具（WP4）不在本包——封口时摘要字段由调用方注入。
#
# 原文范围约定：
# - sealed 段覆盖本会话 `first_transcript_id ≤ id ≤ last_transcript_id` 的转写；
# - open 段尚无尾：`last_transcript_id` 恒为 0（哨兵，上界开放），取原文用
#   `id ≥ first_transcript_id`；
# - 段首尾相接：下一段 first = 上一段 last + 1，会话首段 first = 1——存量历史
#   整体落入首段，不留空洞；允许空段（封口锚点恰为 first - 1）。
#
# 原子性（契约 §10）：段变更与 sessions.status 迁移在同一事务内提交。
# - 唤醒 ensure_open：保证 open 段存在（已有则沿用），dormant → active；
# - 封口 seal：open 段按锚点置 sealed；锚点之后已有新原文（封口期间来了新消息）
#   时紧接着开启下一段承接，会话保持 active，否则无 open 段 → dormant；
# - 归档 archive：当时仍 open 的段按转写尾封口（不开下一段）与置 archived 同事务，
#   归档会话不留 open 段；
# - kind='fork_child' 不建段（§4.3）；archived 只读——不开段、不回 active。
module Sebas
  module Platform
    module Store
      # 话题段跳过标记（契约 §4.3）：sessions.kind 取值
      TOPIC_SEGMENT_SKIP_KIND = "fork_child"
      TopicSegmentLog         = Sebas::Log.for("platform.store.topic_segment")

      # ---- 话题段表（契约 §3.1；DDL 唯一定义处同 SCHEMA 约定，MIGRATIONS v12）----
      #
      # 「同会话至多一个 open 段」由部分唯一索引在 DB 级强制；UNIQUE(session_key, seq)
      # 保证会话内序号不重；(session_key, last_transcript_id) 索引供「取最近 N 段」
      # 与「锚点后原文」查询。CHECK 收紧状态取值与范围自洽：sealed 段尾不早于段首
      # 前一位（允许空段）。每条语句均为单语句（crystal-sqlite3 prepared statement
      # 一次只接受一条）。
      TOPIC_SEGMENT_SCHEMA_V12 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS session_topic_segments (
            segment_id          TEXT PRIMARY KEY,
            session_key         TEXT NOT NULL,
            seq                 INTEGER NOT NULL,
            status              TEXT NOT NULL CHECK (status IN ('open', 'sealed')),
            first_transcript_id INTEGER NOT NULL,
            last_transcript_id  INTEGER NOT NULL,
            summary_text        TEXT,
            summary_tokens      INTEGER,
            topic_title         TEXT,
            has_open_items      INTEGER NOT NULL DEFAULT 0,
            model               TEXT,
            created_at          TEXT NOT NULL,
            sealed_at           TEXT,
            CHECK (first_transcript_id >= 1),
            CHECK (last_transcript_id >= 0),
            CHECK (status = 'open' OR last_transcript_id >= first_transcript_id - 1)
          )
          SQL
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_session_topic_segments_session_seq " \
        "ON session_topic_segments (session_key, seq)",
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_session_topic_segments_open " \
        "ON session_topic_segments (session_key) WHERE status = 'open'",
        "CREATE INDEX IF NOT EXISTS idx_session_topic_segments_session_last " \
        "ON session_topic_segments (session_key, last_transcript_id)",
      ]

      record TopicSegment,
        segment_id : String,
        session_key : String,
        seq : Int32,
        status : String,
        first_transcript_id : Int64,
        last_transcript_id : Int64,
        summary_text : String?,
        summary_tokens : Int32?,
        topic_title : String?,
        has_open_items : Bool,
        model : String?,
        created_at : String,
        sealed_at : String?,
        summary_version : String? = nil,
        summary_hash : String? = nil,
        source_hash : String? = nil,
        source_first_message_id : String? = nil,
        source_last_message_id : String? = nil,
        source_message_ids : Array(String) = [] of String,
        first_retained_message_id : String? = nil,
        retained_messages : Int32? = nil,
        dropped_messages : Int32? = nil,
        previous_summary_hash : String? = nil,
        compaction_audit_json : String? = nil do
        def compaction_audit : String?
          @compaction_audit_json
        end
      end

      # 封口时由调用方注入的摘要（契约 §2.3）；本包不生成摘要内容——未注入即全空。
      # 只有摘要正文按位置必填：只带正文即可封口，其余元数据按需补。
      record TopicSegmentSummary,
        summary_text : String?, summary_tokens : Int32? = nil, topic_title : String? = nil,
        has_open_items : Bool = false, model : String? = nil,
        summary_version : String? = nil, summary_hash : String? = nil, source_hash : String? = nil,
        source_first_message_id : String? = nil, source_last_message_id : String? = nil,
        source_message_ids : Array(String) = [] of String,
        first_retained_message_id : String? = nil, retained_messages : Int32? = nil,
        dropped_messages : Int32? = nil, previous_summary_hash : String? = nil,
        compaction_audit : String? = nil do
        def self.none : self
          new(nil)
        end

        def compaction_metadata? : Bool
          version = @summary_version
          !version.nil? && !version.strip.empty?
        end
      end

      # 封口结果：被封口的段，以及锚点后已有新原文时紧接着开启的下一段（无则 nil）。
      record TopicSegmentSeal, sealed : TopicSegment, next_open : TopicSegment?

      # Store include 本 module 获得话题段读写（include 行在 store.cr class Store 内）。
      module TopicSegmentStoreMethods
        TOPIC_SEGMENT_COLUMNS =
          "segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, " \
          "summary_text, summary_tokens, topic_title, has_open_items, model, created_at, sealed_at, " \
          "summary_version, summary_hash, source_hash, source_first_message_id, " \
          "source_last_message_id, source_message_ids, first_retained_message_id, " \
          "retained_messages, dropped_messages, previous_summary_hash, compaction_audit"

        # 开段语句（自足、原子）：只对 sessions 行存在、非分身、未归档且当前无 open 段
        # 的会话插入下一段——取号（seq）、段首（上段尾 + 1）与守卫都在语句内，并发方
        # 在写锁上串行，后到者看到先到者的 open 段即不再插入；部分唯一索引兜底。
        # 绑定顺序：段 id 哈希、created_at、session_key（取号）、session_key（守卫）。
        TOPIC_SEGMENT_OPEN_SQL = <<-SQL # ameba:disable Style/MultilineStringLiteral
          INSERT INTO session_topic_segments
            (segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at)
          SELECT 'seg:' || ? || ':' || (t.seq + 1), s.session_key, t.seq + 1, 'open',
                 t.last_transcript_id + 1, 0, ?
          FROM sessions s
          JOIN (SELECT COALESCE(MAX(seq), 0) AS seq, COALESCE(MAX(last_transcript_id), 0) AS last_transcript_id
                  FROM session_topic_segments WHERE session_key = ?) t
          WHERE s.session_key = ? AND s.kind != '#{TOPIC_SEGMENT_SKIP_KIND}' AND s.status != 'archived'
            AND NOT EXISTS (SELECT 1 FROM session_topic_segments o
                             WHERE o.session_key = s.session_key AND o.status = 'open')
          ON CONFLICT DO NOTHING
          SQL

        # 唤醒（契约 §4.1）：保证会话有 open 段——已有则沿用（新消息继续当前段），
        # 无则开启下一段——并把 dormant 翻回 active（废止不可逆口径）。
        # 返回 nil = 该会话不参与话题段：kind='fork_child'（§4.3）、已归档（只读）
        # 或 sessions 行不存在。
        #
        # 开段与状态翻转同事务，写语句先行：事务一开始即持写锁，并发唤醒串行，
        # 不会读到「无 open 段」后双双插入。
        def ensure_open_topic_segment(session_key : String) : TopicSegment?
          segment = nil
          @db.transaction do |tx|
            conn = tx.connection
            insert_next_topic_segment(conn, session_key, ::Time.utc.to_rfc3339(fraction_digits: 9))
            segment = query_open_topic_segment(conn, session_key)
            conn.exec(dormant_to_active_sql, session_key)
          end
          segment
        end

        # 封口（契约 §2.2/§10）：把当前 open 段按 transcript id 锚点置 sealed，并写入
        # 调用方注入的摘要字段。锚点 = 本段纳入的最后一条转写 id；提交时若已有
        # id 大于锚点的新原文（封口期间来了新消息），紧接着开启下一段
        # （first = 锚点 + 1）承接它们，会话保持 active；否则会话无 open 段 → dormant。
        # 返回 nil = 该会话当前没有 open 段（未建段、已全部封口或分身）。
        # 锚点越界（早于段首前一位或晚于转写尾）属调用方错误：抛 StoreError，整事务回滚。
        #
        # 封口摘要只落段行，**不得**再写 role=compaction 转写——gateway 的 role 映射
        # 只转 agent/tool，其余原样透传给 provider（#160 勘误 5）。
        def seal_topic_segment(session_key : String, anchor : Int64,
                               summary : TopicSegmentSummary = TopicSegmentSummary.none,
                               source : String = "unknown", event_id : String? = nil,
                               compaction_audit : CompactionAuditRecord? = nil) : TopicSegmentSeal?
          outcome = nil
          @db.transaction do |tx|
            conn = tx.connection
            open = query_open_topic_segment(conn, session_key)
            next if open.nil?
            tail = conn.query_one?("SELECT MAX(id) FROM transcripts WHERE session_key = ?", session_key, as: Int64?)
            validate_seal_anchor!(open, anchor, tail)
            effective_summary = resolve_compaction_summary!(conn, session_key, summary)

            at = ::Time.utc.to_rfc3339(fraction_digits: 9)
            seal_open_row(conn, open, anchor, effective_summary, at)
            if effective_summary.compaction_metadata?
              if audit = compaction_audit
                insert_compaction_audit_row(conn, audit)
              end
              write_compaction_memo!(conn, open, anchor, effective_summary, at)
            end
            sealed = topic_segment_by_id(conn, open.segment_id)
            next_open = nil
            if (tail_id = tail) && tail_id > anchor
              insert_next_topic_segment(conn, session_key, at)
              next_open = query_open_topic_segment(conn, session_key)
            end
            if next_open
              conn.exec(dormant_to_active_sql, session_key)
            else
              conn.exec(
                "UPDATE sessions SET status = 'dormant' " \
                "WHERE session_key = ? AND status = 'active' AND kind != '#{TOPIC_SEGMENT_SKIP_KIND}'",
                session_key
              )
            end
            outcome = TopicSegmentSeal.new(sealed, next_open)
          end
          if sealed = outcome
            log_topic_segment_sealed(sealed.sealed, source, event_id)
          end
          outcome
        end

        private def log_topic_segment_sealed(sealed : TopicSegment, source : String,
                                             event_id : String?) : Nil
          fields = String.build do |io|
            io << "session_key=" << sealed.session_key
            io << " segment_id=" << sealed.segment_id
            io << " seq=" << sealed.seq
            io << " anchor=" << sealed.last_transcript_id
            if tokens = sealed.summary_tokens
              io << " summary_tokens=" << tokens
            end
            io << " sealed_at=" << (sealed.sealed_at || "")
            io << " source=" << (source.empty? ? "unknown" : source)
            if eid = event_id
              io << " event_id=" << eid unless eid.empty?
            end
          end
          TopicSegmentLog.info { "topic segment sealed: #{fields}" }
        end

        # 归档封口（契约 §4.2「归档时若存在 open 段，先封口再归档」）：同一事务内把
        # 当前 open 段封口——锚点取事务内的转写尾（无转写即段首前一位，允许空段），
        # 不带摘要、**不开下一段**（会话即将只读）——再把会话置 archived。归档压缩
        # 可能很慢，其间新消息经唤醒开的段由此一并封口：并发 touch 要么先于本事务
        # （它开的段随后被封口），要么晚于本事务（看到 archived 不开段），归档会话
        # 不会留下 open 段。返回是否发生 → archived 迁移（已归档或无 sessions 行
        # 返回 false）。锚点校验失败属数据异常：抛 StoreError，整事务回滚；调用方
        # （Lifecycle#archive）以拒绝归档兜底（fail-closed），不得退回裸 UPDATE——
        # 归档会话不得带 open 段落库。
        def archive_topic_segment(session_key : String) : Bool
          affected = false
          @db.transaction do |tx|
            conn = tx.connection
            if open = query_open_topic_segment(conn, session_key)
              tail = conn.query_one?(
                "SELECT MAX(id) FROM transcripts WHERE session_key = ?", session_key, as: Int64?)
              anchor = tail || (open.first_transcript_id - 1)
              validate_seal_anchor!(open, anchor, tail)
              at = ::Time.utc.to_rfc3339(fraction_digits: 9)
              seal_open_row(conn, open, anchor, TopicSegmentSummary.none, at)
            end
            affected = conn.exec(
              "UPDATE sessions SET status = 'archived' WHERE session_key = ? AND status != 'archived'",
              session_key
            ).rows_affected > 0
          end
          affected
        end

        # 当前 open 段（无则 nil）
        def open_topic_segment(session_key : String) : TopicSegment?
          @db.query_one?(
            "SELECT #{TOPIC_SEGMENT_COLUMNS} FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'open'", session_key
          ) do |result_set|
            topic_segment_from(result_set)
          end
        end

        # 按会话内序号取段
        def topic_segment(session_key : String, seq : Int32) : TopicSegment?
          @db.query_one?(
            "SELECT #{TOPIC_SEGMENT_COLUMNS} FROM session_topic_segments " \
            "WHERE session_key = ? AND seq = ?", session_key, seq.to_i64
          ) do |result_set|
            topic_segment_from(result_set)
          end
        end

        # 最近 limit 个 sealed 段，按 seq 倒序（最新在前）
        def sealed_topic_segments(session_key : String, limit : Int32) : Array(TopicSegment)
          raise StoreError.new("sealed_topic_segments limit 必须为正整数") unless limit.positive?
          rows = [] of TopicSegment
          @db.query(
            "SELECT #{TOPIC_SEGMENT_COLUMNS} FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'sealed' ORDER BY seq DESC LIMIT ?",
            session_key, limit.to_i64
          ) do |result_set|
            result_set.each { rows << topic_segment_from(result_set) }
          end
          rows
        end

        # 会话转写当前最大 id（无转写为 nil）：封口锚点的取值口
        def last_transcript_id(session_key : String) : Int64?
          @db.query_one?("SELECT MAX(id) FROM transcripts WHERE session_key = ?", session_key, as: Int64?)
        end

        private def query_open_topic_segment(conn : ::DB::Connection, session_key : String) : TopicSegment?
          conn.query_one?(
            "SELECT #{TOPIC_SEGMENT_COLUMNS} FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'open'", session_key
          ) do |result_set|
            topic_segment_from(result_set)
          end
        end

        private def topic_segment_by_id(conn : ::DB::Connection, segment_id : String) : TopicSegment
          found = conn.query_one?(
            "SELECT #{TOPIC_SEGMENT_COLUMNS} FROM session_topic_segments WHERE segment_id = ?", segment_id
          ) do |result_set|
            topic_segment_from(result_set)
          end
          # 同事务内刚 UPDATE 过该行，读不回即属存储层异常——不静默构造半截结果
          raise StoreError.new("话题段读回失败：#{segment_id}") if found.nil?
          found
        end

        # 封口校验：锚点须落在段首前一位（允许空段——封口时锚点恰为 first - 1）与
        # 转写尾之间，越界属调用方错误/数据异常，抛 StoreError 由事务整体回滚。
        # 上界缺失时锚点晚于尾封口，封口后才写入的原文会被划进已封口段（重叠）。
        private def validate_seal_anchor!(open : TopicSegment, anchor : Int64, tail : Int64?) : Nil
          floor = open.first_transcript_id - 1
          if anchor < floor
            raise StoreError.new("话题段封口锚点早于段首：anchor=#{anchor} " \
                                 "first=#{open.first_transcript_id} (#{open.segment_id})")
          end
          # 无转写的空段：锚点只能是段首前一位
          upper = tail || floor
          if anchor > upper
            raise StoreError.new("话题段封口锚点晚于转写尾：anchor=#{anchor} " \
                                 "tail=#{tail.inspect} (#{open.segment_id})")
          end
        end

        private def insert_next_topic_segment(conn : ::DB::Connection, session_key : String, at : String) : Nil
          conn.exec(TOPIC_SEGMENT_OPEN_SQL, topic_segment_hash(session_key), at, session_key, session_key)
        end

        # dormant → active：只翻 dormant（archived 不动），分身不参与（§4.3）
        private def dormant_to_active_sql : String
          "UPDATE sessions SET status = 'active' " \
          "WHERE session_key = ? AND status = 'dormant' AND kind != '#{TOPIC_SEGMENT_SKIP_KIND}'"
        end

        # 段 id = seg:<session_key 的 sha256 前 32 位>:<seq>（契约 §3.1：哈希或序号）
        private def topic_segment_hash(session_key : String) : String
          ::Digest::SHA256.hexdigest(session_key)[0, 32]
        end

        private def topic_segment_from(result_set : ::DB::ResultSet) : TopicSegment
          TopicSegment.new(
            result_set.read(String),                            # segment_id
            result_set.read(String),                            # session_key
            result_set.read(Int64).to_i32,                      # seq
            result_set.read(String),                            # status
            result_set.read(Int64),                             # first_transcript_id
            result_set.read(Int64),                             # last_transcript_id
            result_set.read(String?),                           # summary_text
            result_set.read(Int64?).try(&.to_i32),              # summary_tokens
            result_set.read(String?),                           # topic_title
            result_set.read(Int64) != 0,                        # has_open_items
            result_set.read(String?),                           # model
            result_set.read(String),                            # created_at
            result_set.read(String?),                           # sealed_at
            result_set.read(String?),                           # summary_version
            result_set.read(String?),                           # summary_hash
            result_set.read(String?),                           # source_hash
            result_set.read(String?),                           # source_first_message_id
            result_set.read(String?),                           # source_last_message_id
            parse_source_message_ids(result_set.read(String?)), # source_message_ids
            result_set.read(String?),                           # first_retained_message_id
            result_set.read(Int64?).try(&.to_i32),              # retained_messages
            result_set.read(Int64?).try(&.to_i32),              # dropped_messages
            result_set.read(String?),                           # previous_summary_hash
            result_set.read(String?)                            # compaction_audit_json
          )
        end
      end
    end
  end
end
