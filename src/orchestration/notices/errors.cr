require "random/secure"

# Agent 广播常量、错误与上限（M12.6-WP1 #1065；契约 §5.2）。
module Sebas
  module Orchestration
    module Notices
      DEFAULT_MAX_TARGETS    =  100
      DEFAULT_MAX_BODY_BYTES = 4096
      TITLE_MAX_BYTES        =  256
      KIND_MAX_BYTES         =   64
      BROADCAST_ID_MAX_BYTES =  128
      SOURCE_MAX_BYTES       =   64
      AGENT_ID_MAX_BYTES     =  128
      CREATED_AT_MAX_BYTES   =   64

      SEVERITIES                = ["info", "warning", "critical"]
      DELIVERY_STATUSES         = ["accepted", "rejected", "skipped"]
      SKIPPED_REASONS           = ["unknown_agent", "session_archived"]
      ADMISSION_REJECTED_REASON = "admission_rejected"

      # 词法（契约 §5.2：短标识；broadcast_id 可由调用方提供或生成，允许
      # 确定性生成常见的 `.`/`:`/`-` 分量，但禁止空白/控制/路径分隔符）。
      KIND_PATTERN         = /\A[a-z][a-z0-9._-]{0,63}\z/
      SOURCE_PATTERN       = /\A[a-z][a-z0-9._-]{0,63}\z/
      BROADCAST_ID_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/
      AGENT_ID_PATTERN     = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/

      class Error < ::Exception
        getter code : String
        getter broadcast_id : String?

        def initialize(message : String, @code : String = "notices_error",
                       @broadcast_id : String? = nil)
          super(message)
        end
      end

      # 参数/上限校验失败（管理面映射 400；自动源记 WARN 并拒绝，不静默截断）。
      class ValidationError < Error
        def initialize(message : String, code : String = "invalid_notice",
                       broadcast_id : String? = nil)
          super(message, code, broadcast_id)
        end
      end

      # 同 broadcast_id 不同内容（管理面映射 409 `broadcast_id_conflict`）。
      class BroadcastConflictError < Error
        def initialize(@broadcast_id : String, message : String? = nil)
          super(message || "broadcast_id_conflict: #{@broadcast_id}", "broadcast_id_conflict",
            @broadcast_id)
        end
      end

      alias ConflictError = BroadcastConflictError
      alias BroadcastIdConflictError = BroadcastConflictError

      # 广播上限（WP1 由调用方注入/使用默认；WP3 配置加载后从 notices.* 传入）。
      record Limits, max_targets : Int32 = DEFAULT_MAX_TARGETS,
        max_body_bytes : Int32 = DEFAULT_MAX_BODY_BYTES do
        def self.default : Limits
          new
        end

        def validate! : Nil
          unless max_targets.positive?
            raise ValidationError.new("notices.max_targets must be positive", "invalid_limits")
          end
          unless max_body_bytes.positive?
            raise ValidationError.new("notices.max_body_bytes must be positive", "invalid_limits")
          end
        end
      end

      # 管理命令/自动源的缺省广播标识。调用方可显式提供 broadcast_id 保证幂等。
      def self.generate_broadcast_id(prefix : String = "bcast") : String
        "#{prefix}:#{Random::Secure.hex(12)}"
      end
    end
  end
end
