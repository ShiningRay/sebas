# 微信运行时适配器（M10.2-WP4 #878；weixin-qqbot-telegram-channel-onboarding.md
# §5.2/§5.3/§7）：受监督 fiber 长轮询 + 回复上下文 + 出站分片簿 + 恢复。
#
# 启动顺序（§7）：恢复 cursor/context/outbox → `notifystart` → 补投 inbox/
# outbox → `getupdates`；`notifystart` 成功前不得驱动出站（`started_gate` 闸）。
# 停止顺序：停止闸在途长轮询（有界 drain）→ `notifystop`。
#
# 单轮写入顺序（§5.2）：同一 SQLite 事务保存原始消息、新游标与 dispatched=0
# → 提交后发布 Bus → 消费者确认后置 dispatched=1（`weixin_save_incoming` 返回
# 新行、`weixin_mark_dispatched` 确认）。三类崩溃窗口恢复：落库前崩溃（游标未
# 进=平台重放）、落库后未发布 / 发布后未确认（dispatched=0 → 启动与运行期补投）。
#
# 消息契约（§5.2）：跳过 `message_type=2`（Bot 自发）与未完成 item；文本来自
# `item_list[].text_item.text`（官方 iLink 字段，2026-12 实测核对）；`group_id` 记
# unsupported 不冒充群聊；`event_id = weixin:<account_id>:<message_id>`（缺 ID 用
# account/peer/create_time_ms/seq/item ID/规范化原文派生哈希；仍无稳定身份进隔离区
# 并报错）；`message_id`/`msg_id`/`svr_id` 按 uint64 字符串保真（不经浮点或有符号
# 截断）。协议字段/头对齐官方插件 `@tencent-weixin/openclaw-weixin` 2.4.10：
# `getupdates` 响应消息数组为 `msgs`，`sendmessage` 请求体为 `{msg:{...}, base_info}`。
#
# 回复上下文（§5.3）：`context_token` 实体经 vault 按 event 加密持久化
# （`ctx:<event_id>`），自最后使用 24h 过期；回复只在目标 peer/来源 peer/
# account 三者一致时附加，缺失或不一致 → `context_missing` 不静默发送。
# 出站确定性 `client_id`（由 idempotency_key+chunk_index 派生）、文本 4000
# 字符分片、per-chunk outbox UNIQUE 幂等、未知态落 unknown 不盲重发。
#
# `ret=-14`：暂停并持久化冷却（health=degraded）；冷却结束转
# `reauthorization_required` 停止自愈提示重扫（冷却 30 分钟，本地策略）。
require "base64"
require "http"
require "json"
require "digest/sha256"
require "random/secure"
require "../../platform/bus/bus"
require "../../platform/config/schema"
require "../../platform/store/store"
require "../../platform/store/weixin_store"
require "../../version"
require "../base"

module Sebas
  module Channels
    module Weixin
      Log = ::Sebas::Log.for("channels.weixin.runtime")

      GETUPDATES_PATH  = "/ilink/bot/getupdates"
      SENDMESSAGE_PATH = "/ilink/bot/sendmessage"
      NOTIFYSTART_PATH = "/ilink/bot/msg/notifystart"
      NOTIFYSTOP_PATH  = "/ilink/bot/msg/notifystop"

      # iLink 公共头/`base_info` 协议常量（对齐官方插件 2.4.10；调研文档 §1.3）。
      ILINK_APP_ID             = "bot"
      ILINK_APP_CLIENT_VERSION = 132_106_i64 # 0x00020A0A = (2<<16)|(4<<8)|10
      CHANNEL_VERSION          = "2.4.10"
      BOT_AGENT                = "Sebas/#{::Sebas::VERSION}"

      POLL_INTERVAL_SECONDS =    1
      LONG_POLL_TIMEOUT_S   =   35
      API_TIMEOUT_S         =   15
      CHUNK_CHARS           = 4000
      RET_14_COOLDOWN_S     = 1800
      RETENTION_INTERVAL_S  = 3600

      # bot_token 缺失（运行期 fail-loud；不跨域引用 onboarding 错误类）。
      class MissingCredentialError < ::Exception
      end

      class Transport
        record HttpResult, status : Int32, body : String

        def post_json(url : String, body : Hash(String, JSON::Any),
                      token : String, timeout_s : Int32) : HttpResult
          client = HTTP::Client.new(URI.parse(url))
          client.read_timeout = timeout_s.seconds
          resp = client.post(url, headers: headers(token), body: body.to_json)
          HttpResult.new(resp.status_code, resp.body)
        end

        # 官方插件同款公共头：AuthorizationType/随机 X-WECHAT-UIN/App 标识（§1.3）。
        def headers(token : String) : HTTP::Headers
          HTTP::Headers{
            "Content-Type"            => "application/json",
            "Authorization"           => "Bearer #{token}",
            "AuthorizationType"       => "ilink_bot_token",
            "X-WECHAT-UIN"            => Base64.strict_encode(Random::Secure.rand(UInt32).to_s),
            "iLink-App-Id"            => ILINK_APP_ID,
            "iLink-App-ClientVersion" => ILINK_APP_CLIENT_VERSION.to_s,
          }
        end
      end

      class RuntimeAdapter < ChannelAdapter
        Log = ::Sebas::Log.for("channels.weixin.adapter")

        getter health : String = "offline"

        @ret14_until : Int64 = 0

        def initialize(@account : ::Sebas::Platform::Config::WeixinAccount,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store,
                       @vault : ::Sebas::Platform::Keys::EncryptedFileVault,
                       @transport : Transport = Transport.new,
                       @clock : Proc(Int64) = -> { ::Time.utc.to_unix },
                       @sleeper : Proc(Int32, Nil) = ->(s : Int32) { sleep s.seconds },
                       @agent_id : String = "main")
          super("weixin", @account.id)
          @wx_store = ::Sebas::Platform::Store::WeixinStore.new(@store.db)
          @running = Atomic(Bool).new(false)
          @started_gate = Atomic(Bool).new(false)
          @buf = ""
          @ret14_until = 0_i64
          @reauth_required = false
        end

        def transport=(t : Transport) : Nil
          @transport = t
        end

        def reauthorization_required? : Bool
          @reauth_required
        end

        def started? : Bool
          @started_gate.get
        end

        # 规范化公开代理（uint64 保真与跳过规则的唯一观测面——normalize 为
        # 私有实现细节）。
        def normalize_public(messages : JSON::Any?) : Array({String, String})
          normalize(messages)
        end

        def credential_fingerprint : String
          Digest::SHA1.hexdigest("weixin:#{@account.id}:#{@account.bot_id}")
        end

        # ---- 启动/停止（幂等；顺序见文件头）----

        def start : Nil
          return if @running.swap(true)
          @wx_store.ensure_runtime_schema
          spawn(name: "sebas-weixin-runtime-#{@account.id}") { run_loop }
        end

        def stop : Nil
          @running.set(false)
          @health = "stopped"
          notify(NOTIFYSTOP_PATH)
        end

        # 微信出站必须经 send_with_context 携带回复上下文（§5.3）：
        # 无上下文直发缺省拒绝，防止绕过授权上下文发送。
        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          SendResult.error("context_missing: 微信出站须经 send_with_context 携带回复上下文")
        end

        def reply_context_required? : Bool
          true
        end

        # ---- 出站：上下文闸 + 4000 分片 + per-chunk outbox ----

        def send_with_context(event_id : String, peer : String, account_id : String,
                              content : String, idempotency_key : String) : SendResult
          return SendResult.error("context_missing: notifystart 未成功，出站闸关闭") unless started?
          ctx = @wx_store.weixin_context_find(event_id, ::Time.utc)
          return SendResult.error("context_missing: event #{event_id} 无回复上下文") if ctx.nil?
          if ctx.peer != peer || ctx.account_id != account_id
            return SendResult.error("context_missing: 目标 peer/账号与来源不一致，不得复用授权上下文")
          end
          ctx_token = @vault.get("weixin", account_id, "ctx:#{event_id}")
          if ctx_token.nil? || ctx_token.empty?
            return SendResult.error("context_missing: event #{event_id} 的 context_token 已过期")
          end
          return SendResult.error("ret=-14 冷却中，出站暂停") if cooling?

          key = "weixin:#{account_id}:#{idempotency_key}"
          results = [] of SendResult
          self.class.content_chunks(content).each_with_index do |chunk, idx|
            client_id = self.class.deterministic_client_id(key, idx)
            unless @wx_store.weixin_outbox_enqueue(key, idx, client_id,
                     chunk, event_id, ::Time.utc)
              next # 已入簿（重放）→ 不重复发送
            end
            r = dispatch_chunk(client_id, ctx_token, peer, chunk, key, idx)
            results << r
          end
          results.empty? ? SendResult.success : results.all?(&.ok?) ? SendResult.success : SendResult.error("weixin send 存在失败分片")
        end

        private def dispatch_chunk(client_id : String, ctx_token : String, peer : String,
                                   chunk : String, key : String, idx : Int32) : SendResult
          row = @wx_store.weixin_outbox_pending.find do |pending_row|
            pending_row.idempotency_key == key && pending_row.chunk_index == idx
          end
          return SendResult.error("outbox 行缺失") if row.nil?
          result = @transport.post_json(
            base_url + SENDMESSAGE_PATH,
            sendmessage_body(client_id, peer, chunk, ctx_token),
            bot_token, API_TIMEOUT_S)
          if result.status >= 200 && result.status < 300
            parsed = safe_json(result.body)
            ret = parsed.try { |payload| payload["ret"]?.try(&.as_i?) }
            if parsed && (ret.nil? || ret == 0)
              @wx_store.weixin_outbox_settle(row.id, "sent")
              return SendResult.success
            end
            if parsed && ret
              @wx_store.weixin_outbox_settle(row.id, "failed")
              errmsg = parsed["errmsg"]?.try(&.as_s?) || parsed["err_msg"]?.try(&.as_s?)
              return SendResult.error("weixin sendmessage ret=#{ret} #{errmsg}".strip)
            end
            # 未知态（响应丢失/不可解析）→ 落 unknown 不盲重发（§5.3）
            @wx_store.weixin_outbox_settle(row.id, "unknown")
            SendResult.error("weixin sendmessage 未知态（已落 outbox）")
          else
            @wx_store.weixin_outbox_settle(row.id, "failed")
            SendResult.error("weixin sendmessage HTTP #{result.status}")
          end
        end

        # 官方 iLink 出站形状（`{msg:{...}, base_info}`，text_item.text）。
        private def sendmessage_body(client_id : String, peer : String, content : String,
                                     ctx_token : String?) : Hash(String, JSON::Any)
          msg = {
            "from_user_id"  => JSON::Any.new(""),
            "to_user_id"    => JSON::Any.new(peer),
            "client_id"     => JSON::Any.new(client_id),
            "message_type"  => JSON::Any.new(2_i64),
            "message_state" => JSON::Any.new(2_i64),
            "item_list"     => JSON::Any.new([JSON::Any.new({
              "type"      => JSON::Any.new(1_i64),
              "text_item" => JSON::Any.new({"text" => JSON::Any.new(content)}),
            })]),
          }
          unless ctx_token.nil? || ctx_token.empty?
            msg["context_token"] = JSON::Any.new(ctx_token)
          end
          {
            "msg"       => JSON::Any.new(msg),
            "base_info" => base_info,
          }
        end

        # 请求公共字段 `base_info`（§1.3）：channel_version + bot_agent。
        private def base_info : JSON::Any
          JSON::Any.new({
            "channel_version" => JSON::Any.new(CHANNEL_VERSION),
            "bot_agent"       => JSON::Any.new(BOT_AGENT),
          })
        end

        # 保守 4000 字符分片（尽量在换行边界切，保留换行）。
        def self.content_chunks(content : String, limit : Int32 = CHUNK_CHARS) : Array(String)
          return [content] if content.size <= limit
          chunks = [] of String
          rest = content
          until rest.empty?
            take = rest[0...limit]
            if rest.size > limit && (brk = take.rindex("\n")) && brk > limit / 2
              take = rest[0...brk + 1]
            end
            chunks << take
            rest = rest[take.size..]
          end
          chunks
        end

        # 确定性 client_id（§5.3）：由 (idempotency_key, chunk_index) 派生。
        def self.deterministic_client_id(key : String, idx : Int32) : String
          "wx-" + Digest::SHA256.hexdigest("#{key}:#{idx}")[0, 24]
        end

        # ---- 主循环（顺序见文件头）----

        private def run_loop : Nil
          @buf = @wx_store.weixin_cursor(@account.id) # 恢复 cursor
          notify(NOTIFYSTART_PATH) && @started_gate.set(true)
          drain_pending
          @health = "online"
          last_sweep = @clock.call
          while @running.get
            return finish_reauth if @reauth_required
            if cooling?
              @health = "degraded"
              @sleeper.call(POLL_INTERVAL_SECONDS)
              next
            end
            poll_once
            if @clock.call - last_sweep > RETENTION_INTERVAL_S
              @wx_store.weixin_retention_sweep(::Time.utc, @vault)
              last_sweep = @clock.call
            end
            @sleeper.call(POLL_INTERVAL_SECONDS)
          end
          notify(NOTIFYSTOP_PATH)
        end

        private def finish_reauth : Nil
          @health = "reauthorization_required"
          Log.warn { "weixin 冷却结束转 reauthorization_required：请重新扫码绑定" }
          notify(NOTIFYSTOP_PATH)
        end

        private def cooling? : Bool
          @clock.call < @ret14_until
        end

        # 补投：未确认 inbox（落库后未发布/发布后未确认）原样重放 + pending
        # outbox（崩在发送与收口之间）重发（§7 补投顺序）。
        private def drain_pending : Nil
          @wx_store.weixin_unpublished(@account.id).each do |row|
            publish_inbound(::JSON.parse(row.raw), row.event_id)
            @wx_store.weixin_mark_dispatched(row.event_id)
          rescue ex
            Log.error(exception: ex) { "weixin 补投失败（保留待重试）：#{row.event_id}" }
            break
          end
          @wx_store.weixin_outbox_pending.each do |row|
            retry_pending_outbox(row, bot_token)
          rescue ex
            Log.warn { "weixin outbox 补投失败（保留 pending）：#{ex.message}" }
          end
        end

        # 补投单条 pending outbox（复杂度拆出，避免 drain_pending 超阈值）。
        private def retry_pending_outbox(row : ::Sebas::Platform::Store::WeixinStore::WeixinOutboxRow,
                                         bot_token : String) : Nil
          ctx = row.ctx_event_id.try { |eid| @wx_store.weixin_context_find(eid, ::Time.utc) }
          if ctx.nil?
            Log.warn { "weixin outbox 补投缺上下文，落 failed：#{row.id}" }
            @wx_store.weixin_outbox_settle(row.id, "failed")
            return
          end
          ctx_token = @vault.get("weixin", @account.id, "ctx:#{row.ctx_event_id}")
          result = @transport.post_json(
            base_url + SENDMESSAGE_PATH,
            sendmessage_body(row.client_id, ctx.peer, row.content, ctx_token),
            bot_token, API_TIMEOUT_S)
          parsed = safe_json(result.body) if result.status >= 200 && result.status < 300
          ret = parsed.try { |payload| payload["ret"]?.try(&.as_i?) }
          if result.status >= 200 && result.status < 300 && parsed && (ret.nil? || ret == 0)
            @wx_store.weixin_outbox_settle(row.id, "sent")
          elsif parsed && ret
            @wx_store.weixin_outbox_settle(row.id, "failed")
          else
            @wx_store.weixin_outbox_settle(row.id, "unknown")
          end
        end

        private def notify(path : String) : Bool
          result = @transport.post_json(
            base_url + path, {"base_info" => base_info},
            bot_token, API_TIMEOUT_S)
          ok = result.status >= 200 && result.status < 300
          Log.warn { "weixin #{path} 失败：HTTP #{result.status}" } unless ok
          ok
        rescue ex
          Log.warn { "weixin #{path} 异常：#{ex.message}" }
          false
        end

        private def base_url : String
          @account.api_base_url.presence ||
            ::Sebas::Platform::Config::WEIXIN_DEFAULT_API_BASE
        end

        private def bot_token : String
          token = @vault.get("weixin", @account.id, "bot_token")
          raise MissingCredentialError.new(
            "weixin bot_token 缺失（account=#{@account.id}）") if token.nil?
          token
        end

        # ---- 单轮长轮询 ----

        private def poll_once : Nil
          result = @transport.post_json(
            base_url + GETUPDATES_PATH,
            {"get_updates_buf" => JSON::Any.new(@buf), "base_info" => base_info},
            bot_token, LONG_POLL_TIMEOUT_S)
          unless result.status >= 200 && result.status < 300
            @health = "offline"
            Log.warn { "weixin getupdates HTTP #{result.status}" }
            return
          end
          body = safe_json(result.body)
          return if body.nil?
          ret = body["ret"]?.try(&.as_i?)
          if ret == -14
            @ret14_until = @clock.call + RET_14_COOLDOWN_S
            @health = "degraded"
            Log.warn { "weixin ret=-14：暂停入站/出站 #{RET_14_COOLDOWN_S}s" }
            return
          end
          if ret && ret != 0
            @health = "offline"
            errmsg = body["errmsg"]?.try(&.as_s?) || body["err_msg"]?.try(&.as_s?)
            Log.warn { "weixin getupdates ret=#{ret} #{errmsg}" }
            return
          end
          new_buf = body["get_updates_buf"]?.try(&.as_s?)
          @buf = new_buf if new_buf && !new_buf.empty?
          msgs = body["msgs"]?.try(&.as_a?) || [] of JSON::Any
          Log.debug { getupdates_debug(msgs) }
          entries = normalize(body["msgs"]?)
          accepted = @wx_store.weixin_save_incoming(@account.id, @buf, entries)
          accepted.each do |event_id|
            publish_and_confirm(event_id)
          end
          @health = "online"
        rescue ex
          @health = "offline"
          Log.warn { "weixin poll 异常：#{ex.message}" }
        end

        # debug 预览：保留 from 与文本（每条至多 120 字符），不输出 context_token。
        private def getupdates_debug(msgs : Array(JSON::Any)) : String
          preview = msgs.map do |message|
            text = message["item_list"]?.try(&.as_a?).try do |items|
              items.compact_map { |entry| entry["text_item"]?.try(&.["text"]?.try(&.as_s?)) }.first?
            end || ""
            "#{message["from_user_id"]?.try(&.as_s?) || "?"}[id=#{message["message_id"]?.try(&.as_s?) || message["message_id"]?.try(&.as_i64?)}]: #{::Sebas.debug_text(text, 120)}"
          end.join(" | ")
          suffix = preview.empty? ? "" : " | #{preview}"
          "weixin getupdates (account=#{@account.id}): msgs=#{msgs.size} buf=#{@buf.bytesize}B#{suffix}"
        end

        private def publish_and_confirm(event_id : String) : Nil
          row = @wx_store.weixin_unpublished(@account.id, 1).find { |pending_row| pending_row.event_id == event_id }
          raw_text = row.try(&.raw) || ""
          return if raw_text.empty?
          publish_inbound(::JSON.parse(raw_text), event_id)
          @wx_store.weixin_mark_dispatched(event_id)
        end

        # ---- 消息规范化（uint64 字符串保真）----

        private def normalize(messages : JSON::Any?) : Array({String, String})
          entries = [] of {String, String}
          list = messages.try(&.as_a?) || return entries
          list.each do |msg|
            normalized = normalize_one(msg)
            entries << {normalized, msg.to_json} if normalized
          end
          entries
        end

        # nil = 跳过（Bot 自发/未完成/群聊 unsupported/无稳定身份隔离区）。
        private def normalize_one(msg : JSON::Any) : String?
          return if msg["message_type"]?.try(&.as_i?) == 2
          if msg["group_id"]?.try(&.as_s?).presence
            Log.info { "weixin 入站群聊消息记 unsupported（不冒充群聊）" }
            return
          end
          list_items = msg["item_list"]?
          items = list_items && list_items.as_a? ? list_items.as_a : [] of JSON::Any
          complete = items.any? do |entry|
            entry["type"]?.try(&.as_i?) == 1 &&
              entry["text_item"]?.try(&.["text"]?.try(&.as_s?).presence)
          end
          return unless complete # 未完成/非文本 item
          content = normalized_content(msg)
          peer = msg["from_user_id"]?.try(&.as_s?).to_s
          message_id = u64_text(msg["message_id"]?) || u64_text(msg["msg_id"]?) ||
                       u64_text(msg["svr_id"]?)
          event_id = message_id ? "weixin:#{@account.id}:#{message_id}" : derived_event_id(msg, peer, content)
          unless event_id
            Log.error { "weixin 入站消息无稳定身份，进隔离区（account=#{@account.id}）" }
            return
          end
          context_token = msg["context_token"]?.try(&.as_s?).presence
          if context_token
            @vault.set("weixin", @account.id, "ctx:#{event_id}", context_token)
            @wx_store.weixin_context_save(event_id, @account.id, peer, nil, ::Time.utc)
          end
          event_id
        end

        private def normalized_content(msg : JSON::Any) : String
          list = msg["item_list"]?
          items = list && list.as_a? ? list.as_a : [] of JSON::Any
          items.each do |entry|
            next unless entry["type"]?.try(&.as_i?) == 1
            text = entry["text_item"]?.try(&.["text"]?.try(&.as_s?).presence)
            return text if text
          end
          ""
        end

        # uint64 保真：字符串形式原样保留；JSON 整数在 Int64 范围内由 Crystal
        # 精确解析，可安全使用；浮点或超出 Int64 数字可能已被上游截断——
        # 拒绝并回落派生哈希。
        private def u64_text(node : JSON::Any?) : String?
          return unless node
          if value = node.as_i64?
            return value.to_s if value >= 0
          end
          s = node.as_s?
          s && s.matches?(/\A\d+\z/) ? s : nil
        end

        # 派生哈希（§5.2）：account/peer/create_time_ms/seq/item ID/规范化原文；
        # 全缺 → nil（隔离区）。
        private def derived_event_id(msg : JSON::Any, peer : String, content : String) : String?
          create_ms = u64_text(msg["create_time_ms"]?)
          seq = u64_text(msg["seq"]?)
          item_id = msg["item_list"]?.try(&.as_a?).try do |items|
            items.compact_map { |e| u64_text(e["item_id"]?) }.first?
          end
          normalized = content.strip.gsub(/\s+/, " ").presence
          parts = [create_ms, seq, item_id, normalized].compact
          return if parts.empty?
          digest = Digest::SHA256.hexdigest("#{@account.id}:#{peer}:#{parts.join(":")}")
          "weixin:#{@account.id}:d-#{digest[0, 24]}"
        end

        private def publish_inbound(raw : JSON::Any, event_id : String) : Nil
          content = normalized_content(raw)
          peer = raw["from_user_id"]?.try(&.as_s?).to_s
          message_id = u64_text(raw["message_id"]?)
          target = ::Sebas::Platform::Bus::ConversationTarget.new(
            channel_type: "weixin",
            account_id: @account.id,
            conversation_type: "p2p",
            conversation_id: peer,
            sender_id: peer,
            message_id: message_id,
          )
          inbound = target.to_inbound(event_id: event_id, content: content)
          @bus.publish(inbound)
        end

        private def safe_json(body : String) : JSON::Any?
          ::JSON.parse(body)
        rescue
          nil
        end
      end
    end
  end
end
