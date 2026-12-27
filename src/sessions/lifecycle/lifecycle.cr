# frozen_string_literal: true

require "json"
require "../../plugins/hook_bus"
require "../../platform/bus/bus"
require "../../platform/store/session_query_store"
require "../compaction/compactor"
require "file_utils"
require "./archive_compaction"

# 会话生命周期治理（M4.4-WP3，Q8 拆分第二块；提案 M4 门槛）：
# sessions 元数据表（store 第 9 表）+ 状态机 active/dormant/archived +
# 休眠阈值 + 归档命令 + 回收 GC（人工确认非自动删）。
# 不绑 compaction（design.md §6.1 未实现，M4.4 裁断：不等、不绑）。
module Sebas
  module Sessions
    module Lifecycle
      Log = ::Sebas::Log.for("sessions.lifecycle")

      record SessionRow, session_key : String, agent_id : String, kind : String,
        fork_id : String?, status : String, last_active_at : String,
        created_at : String, archived_path : String?

      DEFAULT_DORMANT_DAYS = 14
      # 休眠阈值业务上限（约 273 年）：Time.utc - N.days 超过约 50 万天即越过
      # Crystal Time 可表示下界抛 ArgumentError（实测边界在 50 万～100 万天），
      # 100_000 留 5 倍安全余量（CodeRabbit 五/六轮）
      MAX_DORMANT_DAYS = 100_000

      class LifecycleError < ::Exception; end

      # 状态机：active ⇄ dormant → archived（人工确认）；archived 可查不可写
      # （transcripts 只读保留，写路径拒绝）；回收 = 归档会话的 transcripts 导出
      # archived_path 后删除（人工确认参数显式开启）。
      # dormant 有两个生产者：mark_dormant（时间阈值）与话题段封口（封口后无 open
      # 段，M4x-TopicSeg-WP1）；任一来源的 dormant 在新消息到来时经话题段唤醒翻回
      # active（不可逆口径已废止）。sessions.dormant 是否也封口尚未裁决（#160 勘误 4），
      # 本包不改 mark_dormant 的行为。
      STATUSES = %w[active dormant archived]

      class Store
        include ArchiveCompaction
        @base_dir : Path?

        def initialize(@store : ::Sebas::Platform::Store::Store, base_dir : Path | String? = nil)
          # base_dir 构造时绝对化（相对 data_dir 输入与后续展开共用同一基）
          @base_dir = base_dir ? Path[base_dir].expand : nil
        end

        # 分隔符归一仅限 Windows（Unix 反斜杠是合法文件名字符，不得替换——CWE-22）
        private def normalize_separators(path : String) : String
          {% if flag?(:windows) %}
            path.gsub("\\", "/")
          {% else %}
            path
          {% end %}
        end

        # upsert：admission 时登记/刷新 last_active_at（archived 不回退）
        # hook 门面（M3-WP5，#17）：session.start/end 注入；缺省 disabled
        property hook_bus : ::Sebas::Plugins::HookBus = ::Sebas::Plugins::HookBus.disabled
        # 压缩 runner（M3-WP5 review）：归档路径的真实触发点——生产装配
        # （gateway）注入；nil = 压缩未装配（hook 语义经 runner 覆盖，无生产
        # 压缩器时 compactor 缺省实现为「全量转写拼接」——接口完整、无假 hook）
        property compaction_runner : ::Sebas::Sessions::Compaction::CompactionRunner? = nil
        property session_compactor : ::Sebas::Sessions::Compaction::SessionCompactor? = nil
        # 归档事件 sink（M6.7-WP3，#412）：archive 出口与 GC 每行提交后发
        # `event.session.archived`。协议帧编码由组合根侧闭包完成
        # （Admin::IPC.event_line），本层不依赖 admin；nil = 未装配（生产装配
        # 归 #505 类装配卡），不阻断归档/GC。
        property on_archive : Proc(String, Hash(String, JSON::Any), Nil)? = nil

        def touch(session_key : String, agent_id : String, kind : String = "user",
                  fork_id : String? = nil, conversation_type : String? = nil) : Nil
          # 纳秒精度：默认 to_rfc3339 无小数秒，同秒相等会使 < 阈值判定失效
          now = ::Time.utc.to_rfc3339(fraction_digits: 9)
          # 会话级对话形态（M11-WP3 #929）：只在首次 touch（INSERT）落值；更新
          # 路径不改写它——升级前已有的会话保持 unknown，不推断、不回填。
          stored_type = conversation_type.try do |value|
            ::Sebas::Platform::Bus::ConversationTarget.normalize_conversation_type(value)
          end
          # 调用方未显式给形态时（gateway 各入站路径统一走这里）：外部会话取最近
          # 一次 admission 的入站 ConversationTarget；无输入（sessions.ensure 预登记）
          # 回退 peer 形态分类器。内部账号/渠道键不落形态（source 为 null）。
          stored_type = infer_conversation_type(session_key) if stored_type.nil? && kind == "user"
          # 两段式 upsert（M3-WP5 review）：先 DO NOTHING 原子插入，以影响
          # 行数判定真实插入——并发首次 touch 只有其一发送 session.start，
          # 不再依赖写前读取快照（get-exec 间协程切换会双发）
          inserted = @store.db.exec(
            "INSERT INTO sessions (session_key, agent_id, kind, fork_id, conversation_type, status, last_active_at, created_at) " \
            "VALUES (?, ?, ?, ?, ?, 'active', ?, ?) " \
            "ON CONFLICT(session_key) DO NOTHING",
            session_key, agent_id, kind, fork_id, stored_type, now, now
          ).rows_affected > 0
          unless inserted
            @store.db.exec(
              "UPDATE sessions SET last_active_at = ?, agent_id = ?, kind = ?, " \
              "fork_id = COALESCE(?, fork_id) WHERE session_key = ?",
              now, agent_id, kind, fork_id, session_key
            )
          end
          # 话题段唤醒（M4x-TopicSeg-WP1，契约 §4.1/§4.3）：非分身会话新消息到来
          # 即保证存在 open 段，dormant 翻回 active；分身跳过
          wake_topic_segment(session_key) unless kind == ::Sebas::Platform::Store::TOPIC_SEGMENT_SKIP_KIND
          # session.start（M3-WP5，#17 §12.11）：新会话上下文建立后仅通知；
          # 发送条件=本次写入的真实插入结果（仅插入触发，冲突更新不触发）
          if inserted
            begin
              hook_bus.observe("session.start", ::JSON.parse("{}"),
                ::JSON.parse(%({"session_key": #{session_key.to_json}})))
            rescue ex
              Log.warn(exception: ex) { "session.start hook skipped (already admitted, session=#{session_key})" }
            end
          end
        end

        # 话题段唤醒：开段失败不阻塞 admission（契约 §10「失败不阻塞 turn」的
        # observe 隔离口径）——无段时会话照常收发，下一条消息再试
        private def wake_topic_segment(session_key : String) : Nil
          @store.ensure_open_topic_segment(session_key)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "topic segment wake skipped (session=#{session_key})" }
        end

        # 首次 touch 的会话形态（M11-WP3 #929）：外部会话取最近一次 admission
        # 的入站事件 → ConversationTarget；没有入站事件时按五段键的渠道 / peer
        # 形态分类器回退；非外部会话返回 nil（source 投影为 null）。
        private def infer_conversation_type(session_key : String) : String?
          parts = ::Sebas::Platform::Store::SessionKey.source_parts(session_key)
          return unless parts
          if payload = @store.latest_session_input_payload(session_key)
            begin
              event = ::Sebas::Platform::Bus::InboundMessage.from_json(payload)
              return ::Sebas::Platform::Bus::ConversationTarget.from_message(event).conversation_type
            rescue ex
              Log.warn(exception: ex) do
                "conversation_type inference skipped: unparsable session input payload (session=#{session_key})"
              end
            end
          end
          ::Sebas::Platform::Bus::ConversationTarget.classify(parts[:channel_type], parts[:conversation_id])
        end

        def get(session_key : String) : SessionRow?
          @store.db.query_one?(
            "SELECT session_key, agent_id, kind, fork_id, status, last_active_at, created_at, archived_path " \
            "FROM sessions WHERE session_key = ?", session_key) do |result_set|
            SessionRow.new(
              result_set.read(String), result_set.read(String), result_set.read(String),
              result_set.read(String?), result_set.read(String), result_set.read(String),
              result_set.read(String), result_set.read(String?)
            )
          end
        end

        def list(status : String? = nil) : Array(SessionRow)
          rows = [] of SessionRow
          if status
            @store.db.query(
              "SELECT session_key, agent_id, kind, fork_id, status, last_active_at, created_at, archived_path " \
              "FROM sessions WHERE status = ? ORDER BY last_active_at DESC", status) do |result_set|
              result_set.each do
                rows << SessionRow.new(
                  result_set.read(String), result_set.read(String), result_set.read(String),
                  result_set.read(String?), result_set.read(String), result_set.read(String),
                  result_set.read(String), result_set.read(String?)
                )
              end
            end
          else
            @store.db.query(
              "SELECT session_key, agent_id, kind, fork_id, status, last_active_at, created_at, archived_path " \
              "FROM sessions ORDER BY last_active_at DESC") do |result_set|
              result_set.each do
                rows << SessionRow.new(
                  result_set.read(String), result_set.read(String), result_set.read(String),
                  result_set.read(String?), result_set.read(String), result_set.read(String),
                  result_set.read(String), result_set.read(String?)
                )
              end
            end
          end
          rows
        end

        # 休眠判定：last_active_at 距今超阈值天数 → dormant（仅 active 可休眠）。
        # 只翻 status、不封口：sessions.dormant 与话题段语义的关系尚未裁决（#160
        # 勘误 4），本包不改其行为——dormant 已可逆，新消息到来即翻回 active。
        def mark_dormant(older_than_days : Int32 = DEFAULT_DORMANT_DAYS) : Array(String)
          cutoff = (::Time.utc - older_than_days.days).to_rfc3339(fraction_digits: 9)
          dormant = [] of String
          @store.db.query(
            "SELECT session_key FROM sessions WHERE status = 'active' AND last_active_at < ?",
            cutoff) do |result_set|
            while result_set.move_next
              dormant << result_set.read(String)
            end
          end
          # 条件 UPDATE 原子化查改（查与写间 touch 刷新 last_active_at 的会话不误标）
          dormant.select! do |key|
            @store.db.exec(
              "UPDATE sessions SET status = 'dormant' WHERE session_key = ? AND status = 'active' AND last_active_at < ?",
              key, cutoff).rows_affected > 0
          end
          dormant
        end

        # 归档（人工确认由调用方/admin 命令承担）：dormant/active → archived。
        # 归档前先处置话题段（契约 §4.2，见 compact_before_archive）：有 open 段
        # 先封口、段已全部 sealed 则不重复压缩；其余情形走归档压缩（M3-WP5
        # review：session.compact.* 的生产触发点）——runner+compactor 已装配则
        # 真实执行；压缩失败不阻断归档（observe 口径），仅记日志。置 archived 与
        # 归档压缩期间新开段的封口同事务（seal_and_archive）：归档会话不留 open 段；
        # 存储层封口失败则拒绝归档（fail-closed，返回 false）。
        def archive(session_key : String, reason : String = "manual") : Bool
          # 重复归档幂等（M3-WP5 review）：已归档直接 no-op——压缩与
          # session.compact.* 不重复执行；终态仍以事务内条件 UPDATE 原子判定兜底
          return false if archived?(session_key)
          compact_before_archive(session_key)
          affected = seal_and_archive(session_key)
          if affected
            # session.end（M3-WP5，#17 §12.11）：归档为明确会话边界，带 reason；
            # observe 隔离，失败不阻断归档——已确定的提交结果不被覆盖
            begin
              hook_bus.observe("session.end", ::JSON.parse("{}"),
                ::JSON.parse(%({"session_key": #{session_key.to_json}, "reason": "archived"})))
            rescue ex
              Log.warn(exception: ex) { "session.end hook skipped (already archived, session=#{session_key})" }
            end
            # 归档原因落 memo（M6.7-WP3，#412）：GC 二次事件回读同一 reason；
            # FWW 首写为准，字段缺失时 GC 回退 "manual"
            begin
              @store.memo_put(archive_reason_memo_key(session_key), reason)
            rescue ex
              Log.warn(exception: ex) { "archive reason memo skipped (session=#{session_key})" }
            end
            # event.session.archived（M6.7-WP3，#412）：UPDATE 已返回即提交，
            # 发布在持锁路径之外；archived_path 归档时刻为 null（GC 后二次事件）
            emit_archived_event(session_key, reason, nil)
          end
          affected
        end

        # 封口当前 open 段（契约 §2.2/§10）：摘要由调用方注入，本层不生成摘要内容
        # （LLM 压缩器属 #424）。封口后无 open 段即 dormant；锚点后已有新原文时
        # 下一段已开启、会话保持 active。返回 nil = 当前无 open 段。
        # 封口摘要只落段行，不得再写 role=compaction 转写（#160 勘误 5）。
        def seal_segment(session_key : String, anchor : Int64,
                         summary : ::Sebas::Platform::Store::TopicSegmentSummary = ::Sebas::Platform::Store::TopicSegmentSummary.none,
                         source : String = "unknown", event_id : String? = nil,
                         compaction_audit : ::Sebas::Platform::Store::CompactionAuditRecord? = nil) : ::Sebas::Platform::Store::TopicSegmentSeal?
          @store.seal_topic_segment(session_key, anchor, summary, source, event_id, compaction_audit)
        end

        # 归档前的话题段处置（契约 §4.2；M4x-TopicSeg-WP1 调整「archive 必跑
        # compaction」口径）：
        # - 有 open 段：先按当前尾部封口（不带摘要），再走既有归档压缩；
        # - 段已全部 sealed：摘要已在封口时落段，不重复压缩；
        # - 没有任何段（存量未分段会话 / 分身）：维持既有口径，照常压缩。
        private def compact_before_archive(session_key : String) : Nil
          had_open = seal_open_segment_on_archive(session_key)
          all_sealed = !had_open && !@store.sealed_topic_segments(session_key, 1).empty?
          run_compaction_on_archive(session_key) unless all_sealed
        end

        # 返回归档前是否存在 open 段。封口失败不阻断归档（与压缩同一 observe
        # 隔离口径），仅记日志——此时会话仍有 open 段，照常走压缩。
        private def seal_open_segment_on_archive(session_key : String) : Bool
          open = @store.open_topic_segment(session_key)
          return false if open.nil?
          begin
            anchor = @store.last_transcript_id(session_key) || (open.first_transcript_id - 1)
            @store.seal_topic_segment(session_key, anchor, source: "archive")
          rescue ex : ::Exception
            Log.warn(exception: ex) { "seal on archive failed (session=#{session_key}); archiving continues" }
          end
          true
        end

        # 置 archived（Store#archive_topic_segment）：与归档压缩期间新开的 open 段的
        # 封口同一事务。存储层失败（锚点校验 / DB 错误）时 fail-closed：拒绝归档返回
        # false——宁可不归档，不让归档会话带 open 段落库（契约 §4.2）；也不上抛：
        # IPC 分发帧循环不消化 handler 异常，裸抛会带崩 gateway 进程。false 走 admin
        # 既有 error 响应（「not found or already archived」语义偏宽），真实原因在日志。
        private def seal_and_archive(session_key : String) : Bool
          @store.archive_topic_segment(session_key)
        rescue ex : ::Exception
          Log.error(exception: ex) { "archive refused: topic segment seal failed (session=#{session_key}); session left unarchived" }
          false
        end

        # 归档原因 memo 键（M6.7-WP3，#412）：archive 落、GC 读，二次事件
        # 复用同一 reason；FWW，重复归档 no-op 不覆盖
        private def archive_reason_memo_key(session_key : String) : String
          "archive:#{session_key}:reason"
        end

        # event.session.archived（M6.7-WP3，#412）：字段派生自 sessions 行
        # （kind/fork_id），archived_path 归档时刻为 null、GC 完成后带真实
        # 导出路径。与 hook_bus.observe 同 observe 隔离口径：sink 异常不阻断
        # 已确定的归档/GC 结果；行读取失败（异常竞态）不发半缺字段事件。
        private def emit_archived_event(session_key : String, reason : String, archived_path : String?) : Nil
          sink = @on_archive
          return unless sink
          row = get(session_key)
          return unless row
          payload = {
            "session_key"   => JSON::Any.new(row.session_key),
            "kind"          => JSON::Any.new(row.kind),
            "fork_id"       => JSON::Any.new(row.fork_id),
            "archived_path" => JSON::Any.new(archived_path),
            "reason"        => JSON::Any.new(reason),
          }
          begin
            sink.call("session.archived", payload)
          rescue ex
            Log.warn(exception: ex) { "session.archived event skipped (session=#{session_key})" }
          end
        end

        # 写路径拒绝：archived 会话不可写（append_transcript 前置检查用）
        def archived?(session_key : String) : Bool
          row = get(session_key)
          row.try(&.status) == "archived"
        end

        # 回收 GC（人工确认 archive_confirm=true 才执行；非自动删）：
        # 归档会话 transcripts 导出 JSON 后删除行（单事务：标记+删除原子，
        # 防 archived_path 已写而 transcripts 残留），返回清理数。
        # 导出序列化用 JSON.build（inspect 产生 Crystal 字面量非合法 JSON）；
        # 导出文件名中的非法字符（含 Windows 禁用的 :）替换为 _。
        # 目录限定（base_dir 注入时）：归档目录必须真实落于基目录之下。
        # 两层：词法 expand 拦 ../（CWE-22）；File.realpath 复核拦中间组件
        # symlink（CWE-59，词法检查不解析链接）。检查与写入同用 realpath
        # 原生值——归一仅用于比较（见 normalize_separators）。拒收返回 nil。
        private def resolve_archive_dir(archive_dir : String) : Path?
          archive_base = @base_dir
          return Path[archive_dir] unless archive_base
          base_s = normalize_separators(begin
            File.realpath(archive_base)
          rescue File::Error
            archive_base.expand.to_s
          end).chomp('/')
          # 解析「最深已存在祖先」的 realpath，尾部词法段回拼——
          # 不存在的段无 symlink 可指，且避免为越界路径预创建目录
          lexical = Path[archive_dir].expand(archive_base)
          suffix = [] of String
          probe = lexical
          until Dir.exists?(probe) || probe.parent == probe
            suffix.unshift(probe.parts.last)
            probe = probe.parent
          end
          return unless Dir.exists?(probe) # 回溯到根都不存在（基目录缺失）
          real = File.realpath(probe)
          suffix.each { |seg| real = File.join(real, seg) }
          resolved_s = normalize_separators(real)
          return unless resolved_s == base_s || resolved_s.starts_with?(base_s + "/")
          Path[real]
        end

        def gc_archived(archive_dir : String, archive_confirm : Bool) : Int32
          return 0 unless archive_confirm
          dir = resolve_archive_dir(archive_dir)
          return 0 if dir.nil?
          FileUtils.mkdir_p(dir) unless Dir.exists?(dir)
          cleaned = 0
          list("archived").each do |row|
            next if row.archived_path # 已回收过（调用开始时快照判重）
            safe_name = row.session_key.gsub(/[^a-zA-Z0-9._-]/, "_")
            export_path = Path[dir, "#{safe_name}-#{::Random::Secure.hex(4)}.json"]
            tmp_path = Path[dir, ".tmp-#{::Random::Secure.hex(6)}.json"]
            begin
              # 导出先行（JSON.build 产生合法 JSON；temp 名唯一防并发互踩）
              write_archive_export(tmp_path, row.session_key)
              # 单事务三步（CodeRabbit Lat3/Latx）：①事务内重读 status 守卫
              # （重叠调用已把它归档/回收时跳过，防覆盖他人 archived_path）；
              # ②rename 原子发布导出文件（发布失败抛错→事务回滚，transcripts
              # 不丢）；③发布成功后才 DELETE transcripts + 标记 archived_path。
              @store.db.transaction do |tx|
                status = tx.connection.query_one?(
                  "SELECT status FROM sessions WHERE session_key = ?", row.session_key,
                  &.read(String)
                )
                next if status != "archived"
                File.rename(tmp_path, export_path) # 发布（同目录 rename 原子）
                tx.connection.exec("DELETE FROM transcripts WHERE session_key = ?", row.session_key)
                # M11.5-WP2 #972（契约 §4.5）：同一事务内清该会话的会话检索索引行；
                # 事务回滚时索引行随 transcripts 一并保留。
                @store.delete_transcript_search_for_session(tx.connection, row.session_key)
                tx.connection.exec(
                  "UPDATE sessions SET archived_path = ? WHERE session_key = ?",
                  export_path.to_s, row.session_key
                )
              end
              cleaned += 1
              Log.info { "archived session collected: #{row.session_key} -> #{export_path}" }
              # 二次事件（M6.7-WP3，#412 §6.1）：GC 完成后同 session_key 再发
              # 一次，带新 archived_path；reason 回读归档时落库的 memo，缺失
              # 回退 "manual"（特性上线前的存量归档行）
              emit_archived_event(row.session_key,
                @store.memo_get(archive_reason_memo_key(row.session_key)) || "manual",
                export_path.to_s)
            rescue ex : ::Exception
              File.delete(tmp_path) if File.exists?(tmp_path)
              # 失败保留 archived 行与 transcripts（下次 GC 重试）；不吞异常上抛中断其余行
              Log.error(exception: ex) { "archived session collect failed (kept for retry): #{row.session_key}" }
            end
          end
          cleaned
        end

        # M12.10-WP2 #1169：归档导出 v2 信封（schema_version=2 / session_key /
        # transcripts / segments）。transcripts 保留既有条目字段并附 id 作为
        # 归档内 id 映射（供段范围原文定位）；segments 输出该会话全部段行
        # （归档时刻 open 段已封口，不留 open 段），字段闭集同契约 §5.1。
        private def write_archive_export(path : Path, session_key : String) : Nil
          transcripts = @store.transcripts(session_key)
          File.open(path, "w") do |file|
            JSON.build(file) do |json|
              json.object do
                json.field("schema_version", 2)
                json.field("session_key", session_key)
                json.field("transcripts") do
                  json.array do
                    transcripts.each do |entry|
                      json.object do
                        json.field("id", entry.id)
                        json.field("created_at", entry.created_at)
                        json.field("role", entry.role)
                        json.field("content", entry.content)
                        json.field("source", entry.source) if entry.source # 库行随后删除，来源随档保留
                      end
                    end
                  end
                end
                json.field("segments") do
                  json.array do
                    write_archive_segments(json, session_key)
                  end
                end
              end
            end
          end
        end

        private def write_archive_segments(json : JSON::Builder, session_key : String) : Nil
          @store.db.query(
            "SELECT segment_id, seq, status, first_transcript_id, last_transcript_id, " \
            "summary_text, summary_tokens, topic_title, has_open_items, model, created_at, sealed_at " \
            "FROM session_topic_segments WHERE session_key = ? ORDER BY seq ASC",
            session_key
          ) do |result_set|
            result_set.each do
              json.object do
                json.field("segment_id", result_set.read(String))
                json.field("seq", result_set.read(Int64))
                json.field("status", result_set.read(String))
                json.field("first_transcript_id", result_set.read(Int64))
                json.field("last_transcript_id", result_set.read(Int64))
                json.field("summary_text", result_set.read(String?))
                json.field("summary_tokens", result_set.read(Int64?).try(&.to_i32))
                json.field("topic_title", result_set.read(String?))
                json.field("has_open_items", result_set.read(Int64) != 0)
                json.field("model", result_set.read(String?))
                json.field("created_at", result_set.read(String))
                json.field("sealed_at", result_set.read(String?))
              end
            end
          end
        end
      end
    end
  end
end
