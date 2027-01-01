require "json"
require "log"
require "../../log"
require "../../agents/pool"
require "../../platform/bus/bus"
require "../../platform/config/reload"
require "./result"

# messages.send 的唯一语义实现（M12.5-WP4 #1058；契约 sebas-cli-agent-facing.md
# §4.2、协议唯一详表 spec 09「messages.send 协议与裁决」）。IPC 与 HTTP 同源经
# Commands；默认需 token（handler 匿名=false）。
#
# - admission（WP0 #1054 裁决 A）：source/sender 固定 cli，经 Gateway 注入回调
#   走统一 Registry#inject_cli（同一批次/字节预算/容量守卫与 admission.inject
#   审计），不直调 scheduling.admit、不冒充渠道 source。
# - 幂等（Q4=A）：作用域 (agent_id, 生效 session_key, idempotency_key)，进程内
#   有界内存缓存（TTL 300s、容量 1024、LRU），同键同 payload 同 intent、异
#   payload 409、缺键不补键；仅成功 accepted 入缓存，命中只写命令层审计。
# - 脱敏：日志/审计/回执均不含 text 正文、凭据或秘密。
module Sebas
  module Admin
    module Service
      class MessagesService
        Log = Sebas::Log.for("admin.messages")

        SEND_PARAMS     = %w[agent_id text session_key idempotency_key]
        PROTOCOL_PARAMS = %w[type id]

        SOURCE          = "cli"
        SENDER          = "cli"
        DEFAULT_ACCOUNT = "internal"
        DEFAULT_CHANNEL = "cli"
        DEFAULT_PEER    = "local"

        TEXT_MAX_BYTES            = 32_768
        IDEMPOTENCY_KEY_MAX_BYTES =    128
        AGENT_ID_MAX_LENGTH       =     64
        AGENT_ID_PATTERN          = /\A[a-z0-9][a-z0-9_-]*\z/

        # cli 用户消息不进内部系统会话（显式键 channel/account 段命中即 400）：
        # 注入不改变原会话 kind、不冒充 notice/collaboration 等内部来源。
        INTERNAL_SESSION_CHANNELS = %w[notice collaboration hooks subagent fork]
        INTERNAL_SESSION_ACCOUNTS = %w[hooks]

        # Gateway 注入的 admission 回调结果（错误矩阵映射在 send 内统一做）。
        enum AdmitOutcome
          Accepted
          Rejected  # 字节预算/容量 rejected → 409 conflict
          Archived  # 已归档会话 → 409 conflict
          NoSession # 显式会话不存在或不属于目标 agent → 404 not_found
        end

        # (session_key, agent_id, event_id, payload_json, default_key) → outcome
        alias AdmitCallback = Proc(String, String, String, String, Bool, AdmitOutcome)

        @idempotency : MessagesIdempotency

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @admit : AdmitCallback? = nil,
                       idempotency : MessagesIdempotency? = nil)
          @idempotency = idempotency || MessagesIdempotency.new
        end

        def send(params : Params) : Result
          unknown = reject_unknown(params)
          return unknown if unknown
          parsed = parse_input(params)
          return parsed if parsed.is_a?(Result)
          input = parsed
          config = ::Sebas::Platform::Config::CURRENT.get
          unless config.agents.has_key?(input.agent_id)
            return Result.failure("not_found: agent '#{input.agent_id}'", 404, "not_found")
          end
          session_key = input.session_key ||
                        ::Sebas::Agents.session_key(input.agent_id, DEFAULT_ACCOUNT, DEFAULT_CHANNEL, DEFAULT_PEER)
          default_key = input.session_key.nil?
          if key = input.idempotency_key
            verdict = @idempotency.lookup(key, input.agent_id, session_key, input.text)
            case verdict[0]
            when :conflict
              return Result.failure("conflict: idempotency_key cached with different payload", 409, "conflict")
            when :duplicate
              intent_id = verdict[1]
              audit_command(input.agent_id, session_key, intent_id, "duplicate")
              return Result.ok(ack(intent_id, "duplicate", session_key))
            end
          end
          admit_message(input, session_key, default_key, input.idempotency_key)
        end

        private def admit_message(input : SendInput, session_key : String,
                                  default_key : Bool, idempotency_key : String?) : Result
          callback = @admit
          return Result.unavailable("messages.send not wired") unless callback
          intent_id = generate_intent_id(input.agent_id)
          outcome = callback.call(session_key, input.agent_id, intent_id, cli_payload(input.text, intent_id), default_key)
          case outcome
          when .archived?
            Result.failure("conflict: session #{session_key} is archived", 409, "conflict")
          when .no_session?
            Result.failure("not_found: session #{session_key}", 404, "not_found")
          when .rejected?
            Result.failure("conflict: admission rejected for session #{session_key}", 409, "conflict")
          else
            @idempotency.store(idempotency_key, input.agent_id, session_key, input.text, intent_id) if idempotency_key
            audit_command(input.agent_id, session_key, intent_id, "accepted")
            Log.info { "messages.send admitted (agent=#{input.agent_id} session=#{session_key} intent=#{intent_id})" }
            Result.ok(ack(intent_id, "accepted", session_key))
          end
        end

        # 异步 ACK：立即返回，不等待 turn；结果经 sessions.read 读转录。
        private def ack(intent_id : String, status : String, session_key : String) : Hash(String, JSON::Any)
          {
            "intent_id"   => JSON::Any.new(intent_id),
            "status"      => JSON::Any.new(status),
            "session_key" => JSON::Any.new(session_key),
          } of String => JSON::Any
        end

        # 命令层账本（spec 09）：run_id=message:<intent_id>，payload 闭集
        # agent_id/session_key/source/sender/intent_id/status，无正文/凭据。
        private def audit_command(agent_id : String, session_key : String,
                                  intent_id : String, status : String) : Nil
          payload = {
            "agent_id"    => agent_id,
            "session_key" => session_key,
            "source"      => SOURCE,
            "sender"      => SENDER,
            "intent_id"   => intent_id,
            "status"      => status,
          }.to_json
          @store.ledger_append("message:#{intent_id}", "messages.send", payload)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "messages.send audit append failed (intent=#{intent_id})" }
        end

        # intent_id = event_id：cli:<agent_id>:<随机十六进制>；不编码幂等键或正文。
        private def generate_intent_id(agent_id : String) : String
          "cli:#{agent_id}:#{Random::Secure.hex(8)}"
        end

        # canonical Bus::InboundMessage：channel_type=cli、account=internal、
        # peer=local、source.sender_id=cli；消费侧据 channel_type=cli 走专用分支。
        private def cli_payload(text : String, intent_id : String) : String
          message = ::Sebas::Platform::Bus::InboundMessage.new(
            intent_id, SOURCE, DEFAULT_ACCOUNT, DEFAULT_PEER, text,
            nil, nil, nil, ::Sebas::Platform::Bus::SourceContext.new(sender_id: SENDER))
          message.to_json
        end

        private def reject_unknown(params : Params) : Result?
          unknown = params.keys.reject { |key| SEND_PARAMS.includes?(key) || PROTOCOL_PARAMS.includes?(key) }
          return if unknown.empty?
          Result.invalid("unknown field(s): #{unknown.sort.join(", ")}")
        end

        private def parse_input(params : Params) : SendInput | Result
          agent_id = required_agent_id(params)
          return agent_id if agent_id.is_a?(Result)
          text = required_text(params)
          return text if text.is_a?(Result)
          session_key = optional_session_key(params, agent_id)
          return session_key if session_key.is_a?(Result)
          idempotency_key = optional_idempotency_key(params)
          return idempotency_key if idempotency_key.is_a?(Result)
          SendInput.new(agent_id, text, session_key, idempotency_key)
        end

        private def required_agent_id(params : Params) : String | Result
          agent_id = required_string(params, "agent_id")
          return agent_id if agent_id.is_a?(Result)
          return Result.invalid("agent_id must match #{AGENT_ID_PATTERN}") unless agent_id.matches?(AGENT_ID_PATTERN)
          return Result.invalid("agent_id must be at most #{AGENT_ID_MAX_LENGTH} characters") if agent_id.size > AGENT_ID_MAX_LENGTH
          agent_id
        end

        private def required_text(params : Params) : String | Result
          text = required_string(params, "text")
          return text if text.is_a?(Result)
          return Result.invalid("text must not be blank") if text.strip.empty?
          return Result.invalid("text must be at most #{TEXT_MAX_BYTES} bytes") if text.bytesize > TEXT_MAX_BYTES
          text
        end

        private def optional_session_key(params : Params, agent_id : String) : String? | Result
          session_key = optional_non_blank(params, "session_key")
          return session_key if session_key.is_a?(Result)
          invalid = validate_session_key(session_key, agent_id) if session_key
          return invalid if invalid
          session_key
        end

        private def optional_idempotency_key(params : Params) : String? | Result
          idempotency_key = optional_non_blank(params, "idempotency_key")
          return idempotency_key if idempotency_key.is_a?(Result)
          if idempotency_key && idempotency_key.bytesize > IDEMPOTENCY_KEY_MAX_BYTES
            return Result.invalid("idempotency_key must be at most #{IDEMPOTENCY_KEY_MAX_BYTES} bytes")
          end
          idempotency_key
        end

        # 显式键须为合法五段且第二段等于 agent_id；内部系统会话（notice/
        # collaboration/hooks/subagent/fork 与 hooks 账号）拒绝注入。
        private def validate_session_key(key : String, agent_id : String) : Result?
          parts = key.split(":", 5)
          return Result.invalid("session_key must be a five-segment key whose second segment equals agent_id") unless parts.size == 5
          return Result.invalid("session_key segments must be non-empty") if parts.any?(&.empty?)
          return Result.invalid("session_key must start with 'agent:'") unless parts[0] == "agent"
          return Result.invalid("session_key agent segment must equal agent_id") unless parts[1] == agent_id
          return Result.invalid("session_key targets an internal session kind") if INTERNAL_SESSION_CHANNELS.includes?(parts[3])
          return Result.invalid("session_key targets an internal session account") if INTERNAL_SESSION_ACCOUNTS.includes?(parts[2])
          nil
        end

        private def required_string(params : Params, key : String) : String | Result
          raw = params[key]?
          return Result.invalid("#{key} is required") if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("#{key} must be a string") unless value
          value
        end

        # 缺省/null = 未提供（幂等键不补键、不自动生成、不静默）；空白按类型错拒。
        private def optional_non_blank(params : Params, key : String) : String? | Result
          raw = params[key]?
          return unless raw
          return if raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("#{key} must be a string") unless value
          return Result.invalid("#{key} must be a non-empty string") if value.strip.empty?
          value
        end

        private record SendInput, agent_id : String, text : String,
          session_key : String?, idempotency_key : String?
      end

      # 幂等短窗（Q4=A）：作用域 (agent_id, 生效 session_key, idempotency_key)；
      # 进程内有界内存缓存——固定 TTL 300s（自首次 accepted 起算）、容量 1024、
      # LRU 淘汰；不新增持久表，重启清空；比较 text 原文，同键同 payload 同
      # intent、异 payload conflict。仅成功 accepted 入缓存（由 MessagesService
      # 控制），rejected/异常不缓存。
      class MessagesIdempotency
        TTL       = 300.seconds
        CAPACITY  = 1024
        SCOPE_SEP = "\u{1}"

        private record Entry, intent_id : String, text : String, stored_at : Time::Instant

        @entries = {} of String => Entry

        @mutex = Mutex.new

        # → {verdict, intent_id}；verdict ∈ :miss / :duplicate / :conflict
        def lookup(key : String, agent_id : String, session_key : String, text : String) : Tuple(Symbol, String)
          @mutex.synchronize do
            entry = @entries[scope_key(key, agent_id, session_key)]?
            return {:miss, ""} unless entry
            if Time.instant - entry.stored_at > TTL
              @entries.delete(scope_key(key, agent_id, session_key))
              return {:miss, ""}
            end
            # LRU 触碰：Crystal Hash 保插入序，删除重插即移到最新
            scope = scope_key(key, agent_id, session_key)
            @entries.delete(scope)
            @entries[scope] = entry
            entry.text == text ? {:duplicate, entry.intent_id} : {:conflict, entry.intent_id}
          end
        end

        def store(key : String?, agent_id : String, session_key : String, text : String, intent_id : String) : Nil
          return unless key
          scope = scope_key(key, agent_id, session_key)
          @mutex.synchronize do
            @entries.delete(scope)
            @entries[scope] = Entry.new(intent_id, text, Time.instant)
            while @entries.size > CAPACITY
              @entries.delete(@entries.first_key)
            end
          end
        end

        private def scope_key(key : String, agent_id : String, session_key : String) : String
          "#{agent_id}#{SCOPE_SEP}#{session_key}#{SCOPE_SEP}#{key}"
        end
      end
    end
  end
end
