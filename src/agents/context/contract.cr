require "set"

# 上下文管理扩展点契约（M12.7-WP1 #1154，契约 pluggable-context-management.md §4–§5）：
# 为 ContextBuilder / SessionCompactor 提供宿主权威输入输出类型、稳定错误码与
# 输出校验。本文件只定义契约，不实现内置 builder、token 估算、插件派发或压缩运行时
# （WP2–WP5）。
module Sebas
  module Context
    CONTRACT_VERSION = 1

    BUILTIN           = "builtin"
    PLUGIN_PREFIX     = "plugin:"
    BUILDER_PROVIDE   = "context.builder"
    COMPACTOR_PROVIDE = "session.compactor"

    ON_ERROR_FAIL_CLOSED = "fail_closed"
    ON_ERROR_BUILTIN     = "builtin"
    ON_ERROR_MODES       = [ON_ERROR_FAIL_CLOSED, ON_ERROR_BUILTIN]

    MESSAGE_ROLES           = %w[system user assistant tool]
    MANDATORY_SEGMENT_KINDS = %w[system identity soul memory user approval security]

    ERROR_INVALID_SCOPE             = "invalid_scope"
    ERROR_INVALID_INPUT             = "invalid_input"
    ERROR_INVALID_OUTPUT            = "invalid_output"
    ERROR_AUTHORITY_VIOLATION       = "authority_violation"
    ERROR_BUDGET_EXCEEDED           = "budget_exceeded"
    ERROR_SOURCE_MISMATCH           = "source_mismatch"
    ERROR_CONTRACT_UNAVAILABLE      = "contract_unavailable"
    ERROR_RETRIEVAL_TIMEOUT         = "retrieval_timeout"
    ERROR_RETRIEVAL_CALL_LIMIT      = "retrieval_calls_exhausted"
    ERROR_RETRIEVAL_FAILED          = "retrieval_failed"
    ERROR_RETRIEVAL_INVALID_QUERY   = "retrieval_invalid_query"
    ERROR_RETRIEVAL_UNAVAILABLE     = "retrieval_unavailable"
    ERROR_COMPACTION_FAILED         = "compaction_failed"
    ERROR_COMPACTION_TIMEOUT        = "compaction_timeout"
    ERROR_RETRIEVAL_FALLBACK_FAILED = "fallback_failed"
    ERROR_CODES                     = [
      ERROR_INVALID_SCOPE,
      ERROR_INVALID_INPUT,
      ERROR_INVALID_OUTPUT,
      ERROR_AUTHORITY_VIOLATION,
      ERROR_BUDGET_EXCEEDED,
      ERROR_SOURCE_MISMATCH,
      ERROR_CONTRACT_UNAVAILABLE,
      ERROR_RETRIEVAL_TIMEOUT,
      ERROR_RETRIEVAL_CALL_LIMIT,
      ERROR_RETRIEVAL_FAILED,
      ERROR_RETRIEVAL_INVALID_QUERY,
      ERROR_RETRIEVAL_UNAVAILABLE,
      ERROR_RETRIEVAL_FALLBACK_FAILED,
    ]

    class ContractError < Exception
      getter code : String

      def initialize(@code : String, message : String)
        super(message)
      end
    end

    # 宿主可信 identity scope。字段只读；插件输出类型不包含这些字段，宿主权威
    # 字段无法经插件结果改写。
    struct TrustedScope
      getter session_key : String
      getter agent_id : String
      getter account_id : String?
      getter run_id : String?
      getter fork_id : String?
      getter turn_id : String?

      def initialize(@session_key : String, @agent_id : String,
                     @account_id : String? = nil, @run_id : String? = nil,
                     @fork_id : String? = nil, @turn_id : String? = nil)
      end

      def validate! : Nil
        if @session_key.strip.empty?
          raise ContractError.new(ERROR_INVALID_SCOPE, "session_key must not be empty")
        end
        if @agent_id.strip.empty?
          raise ContractError.new(ERROR_INVALID_SCOPE, "agent_id must not be empty")
        end
      end
    end

    # 持久历史的受控只读条目。
    struct TranscriptMessage
      getter id : String
      getter role : String
      getter content : String
      getter seq : Int64?
      getter created_at : String?

      def initialize(@id : String, @role : String, @content : String,
                     @seq : Int64? = nil, @created_at : String? = nil)
      end

      def validate! : Nil
        if @id.strip.empty?
          raise ContractError.new(ERROR_INVALID_INPUT, "transcript message id must not be empty")
        end
        Context.validate_role!(@role)
      end
    end

    # 受控只读记忆视图条目；宿主校验输出引用只能来自此视图。
    struct MemoryEntryView
      getter id : String
      getter kind : String
      getter content : String
      getter source : String?

      def initialize(@id : String, @kind : String, @content : String,
                     @source : String? = nil, tags : Array(String) = [] of String)
        @tags = tags.dup
      end

      def tags : Array(String)
        @tags.dup
      end

      def validate! : Nil
        if @id.strip.empty?
          raise ContractError.new(ERROR_INVALID_INPUT, "memory entry id must not be empty")
        end
        if @kind.strip.empty?
          raise ContractError.new(ERROR_INVALID_INPUT, "memory entry kind must not be empty")
        end
      end
    end

    # 宿主持久历史只读视图（getter 返回副本，调用方或插件拿不到可变内部数组）。
    class TranscriptView
      include Enumerable(TranscriptMessage)

      def initialize(messages : Array(TranscriptMessage) = [] of TranscriptMessage)
        @messages = messages.dup
      end

      def messages : Array(TranscriptMessage)
        @messages.dup
      end

      def size : Int32
        @messages.size
      end

      def empty? : Bool
        @messages.empty?
      end

      def [](index : Int32) : TranscriptMessage
        @messages[index]
      end

      def each(& : TranscriptMessage ->) : Nil
        @messages.each { |message| yield message }
      end
    end

    # 受控只读记忆视图。
    class MemoryView
      include Enumerable(MemoryEntryView)

      def initialize(entries : Array(MemoryEntryView) = [] of MemoryEntryView)
        @entries = entries.dup
      end

      def entries : Array(MemoryEntryView)
        @entries.dup
      end

      def size : Int32
        @entries.size
      end

      def empty? : Bool
        @entries.empty?
      end

      def ids : Array(String)
        @entries.map(&.id)
      end

      def find(id : String) : MemoryEntryView?
        @entries.find { |entry| entry.id == id }
      end

      def each(& : MemoryEntryView ->) : Nil
        @entries.each { |entry| yield entry }
      end
    end

    # 宿主强制不可删段（system / 身份 / SOUL / MEMORY / USER / 审批 / 安全）。
    struct MandatorySegment
      getter kind : String
      getter content : String
      getter role : String
      getter message_id : String?

      def initialize(@kind : String, @content : String,
                     @role : String = "system", @message_id : String? = nil)
      end

      def validate! : Nil
        unless MANDATORY_SEGMENT_KINDS.includes?(@kind)
          raise ContractError.new(ERROR_INVALID_INPUT,
            "mandatory segment kind must be one of #{MANDATORY_SEGMENT_KINDS.join(", ")} (got '#{@kind}')")
        end
        Context.validate_role!(@role)
      end
    end

    # 结构化消息（ContextBuilder 输出与 ReAct 中间消息共用）。
    struct ContextMessage
      getter role : String
      getter content : String
      getter message_id : String?
      getter source_message_ids : Array(String)
      getter? mandatory : Bool
      getter segment : String?

      def initialize(@role : String, @content : String,
                     @message_id : String? = nil,
                     source_message_ids : Array(String) = [] of String,
                     @mandatory : Bool = false, @segment : String? = nil)
        @source_message_ids = source_message_ids.dup
      end

      def validate! : Nil
        Context.validate_role!(@role)
        if id = @message_id
          raise ContractError.new(ERROR_INVALID_INPUT, "message_id must not be empty") if id.strip.empty?
        end
        if segment = @segment
          unless MANDATORY_SEGMENT_KINDS.includes?(segment)
            raise ContractError.new(ERROR_INVALID_INPUT,
              "message segment must be a mandatory segment kind (got '#{segment}')")
          end
        end
      end
    end

    # 模型上下文元数据（不新增 provider tokenizer / context_window schema 字段，Q2=A）。
    struct ModelContext
      getter provider : String?
      getter model : String
      getter context_window : Int32?

      def initialize(@provider : String? = nil, @model : String = "unknown",
                     @context_window : Int32? = nil)
      end

      def validate! : Nil
        if window = @context_window
          raise ContractError.new(ERROR_INVALID_INPUT, "context_window must not be negative") if window < 0
        end
      end
    end

    # 宿主 token 预算：max_tokens=0 表示尚未设显式上限（沿用现有窗口）；
    # 正数为宿主最终预算，插件估算只能作为建议。
    struct TokenBudget
      getter max_tokens : Int32
      getter reserved_output_tokens : Int32

      def initialize(@max_tokens : Int32 = 0, @reserved_output_tokens : Int32 = 0)
      end

      def budget_tokens : Int32
        @max_tokens
      end

      def available_tokens : Int32
        return 0 if @max_tokens <= 0
        remaining = @max_tokens - @reserved_output_tokens
        remaining < 0 ? 0 : remaining
      end

      def validate! : Nil
        if @max_tokens < 0
          raise ContractError.new(ERROR_INVALID_INPUT, "max_tokens must not be negative")
        end
        if @reserved_output_tokens < 0
          raise ContractError.new(ERROR_INVALID_INPUT, "reserved_output_tokens must not be negative")
        end
        if @max_tokens > 0 && @reserved_output_tokens > @max_tokens
          raise ContractError.new(ERROR_INVALID_INPUT, "reserved_output_tokens must not exceed max_tokens")
        end
      end
    end

    # ContextBuilder 输入（WP2 内置 builder 与 WP3 每轮接线消费）。
    class ContextBuilderInput
      getter scope : TrustedScope
      getter current_input : String
      getter history : TranscriptView
      getter memory : MemoryView
      getter model : ModelContext
      getter budget : TokenBudget
      getter round : Int32
      getter history_window : Int32?

      def initialize(@scope : TrustedScope, @current_input : String,
                     history : TranscriptView | Array(TranscriptMessage) = [] of TranscriptMessage,
                     memory : MemoryView | Array(MemoryEntryView) = [] of MemoryEntryView,
                     @model : ModelContext = ModelContext.new,
                     @budget : TokenBudget = TokenBudget.new,
                     mandatory_segments : Array(MandatorySegment) = [] of MandatorySegment,
                     react_messages : Array(ContextMessage) = [] of ContextMessage,
                     @round : Int32 = 1,
                     @history_window : Int32? = nil)
        @history = history.is_a?(TranscriptView) ? TranscriptView.new(history.messages) : TranscriptView.new(history)
        @memory = memory.is_a?(MemoryView) ? MemoryView.new(memory.entries) : MemoryView.new(memory)
        @mandatory_segments = mandatory_segments.dup
        @react_messages = react_messages.dup
      end

      def mandatory_segments : Array(MandatorySegment)
        @mandatory_segments.dup
      end

      def react_messages : Array(ContextMessage)
        @react_messages.dup
      end

      # 语义别名，便于 WP2/WP3 阅读。
      def trusted_scope : TrustedScope
        @scope
      end

      def current_user_input : String
        @current_input
      end

      def model_context : ModelContext
        @model
      end

      def token_budget : TokenBudget
        @budget
      end

      def validate! : Nil
        @scope.validate!
        @round < 1 && raise ContractError.new(ERROR_INVALID_INPUT, "round must be >= 1")
        if history_window = @history_window
          raise ContractError.new(ERROR_INVALID_INPUT, "history_window must not be negative") if history_window < 0
        end
        @model.validate!
        @budget.validate!
        @mandatory_segments.each(&.validate!)
        @react_messages.each(&.validate!)
        @history.each(&.validate!)
        @memory.each(&.validate!)
      end
    end

    # 截断诊断范围。
    struct TruncationRange
      getter dropped_messages : Int32
      getter dropped_tokens : Int32?
      getter reason : String?
      getter window_limit : Int32?

      def initialize(@dropped_messages : Int32 = 0, @dropped_tokens : Int32? = nil,
                     @reason : String? = nil,
                     dropped_message_ids : Array(String) = [] of String,
                     @window_limit : Int32? = nil)
        @dropped_message_ids = dropped_message_ids.dup
      end

      def dropped_message_ids : Array(String)
        @dropped_message_ids.dup
      end

      def validate! : Nil
        if @dropped_messages < 0
          raise ContractError.new(ERROR_INVALID_OUTPUT, "truncation dropped_messages must not be negative")
        end
        if tokens = @dropped_tokens
          raise ContractError.new(ERROR_INVALID_OUTPUT, "truncation dropped_tokens must not be negative") if tokens < 0
        end
        if window = @window_limit
          raise ContractError.new(ERROR_INVALID_OUTPUT, "truncation window_limit must not be negative") if window < 0
        end
        @dropped_message_ids.each do |id|
          raise ContractError.new(ERROR_INVALID_OUTPUT, "truncation dropped_message_ids must not be empty") if id.strip.empty?
        end
      end
    end

    # ContextBuilder 输出诊断：预算、估算值、截断范围与可选 warning。
    struct ContextDiagnostics
      getter budget_tokens : Int32
      getter estimated_tokens : Int32?
      getter advisory_tokens : Int32?
      getter? truncated : Bool
      getter truncation : TruncationRange?
      getter? fallback_used : Bool

      def initialize(@budget_tokens : Int32 = 0, @estimated_tokens : Int32? = nil,
                     @truncated : Bool = false, @truncation : TruncationRange? = nil,
                     warnings : Array(String) = [] of String,
                     @fallback_used : Bool = false,
                     metadata : Hash(String, String) = {} of String => String,
                     @advisory_tokens : Int32? = nil)
        @warnings = warnings.dup
        @metadata = metadata.dup
      end

      def warnings : Array(String)
        @warnings.dup
      end

      def metadata : Hash(String, String)
        @metadata.dup
      end

      def validate! : Nil
        if @budget_tokens < 0
          raise ContractError.new(ERROR_INVALID_OUTPUT, "diagnostics budget_tokens must not be negative")
        end
        if estimated = @estimated_tokens
          raise ContractError.new(ERROR_INVALID_OUTPUT, "diagnostics estimated_tokens must not be negative") if estimated < 0
        end
        if advisory = @advisory_tokens
          raise ContractError.new(ERROR_INVALID_OUTPUT, "diagnostics advisory_tokens must not be negative") if advisory < 0
        end
        if range = @truncation
          range.validate!
        end
      end
    end

    class ContextBuilderOutput
      getter diagnostics : ContextDiagnostics

      def initialize(messages : Array(ContextMessage),
                     referenced_memory_ids : Array(String) = [] of String,
                     @diagnostics : ContextDiagnostics = ContextDiagnostics.new)
        @messages = messages.dup
        @referenced_memory_ids = referenced_memory_ids.dup
      end

      def messages : Array(ContextMessage)
        @messages.dup
      end

      def referenced_memory_ids : Array(String)
        @referenced_memory_ids.dup
      end

      def structured_messages : Array(ContextMessage)
        messages
      end

      def memory_ids : Array(String)
        referenced_memory_ids
      end
    end

    # ContextBuilder 扩展点：同步纯函数；有界 capability 检索由宿主在 WP2/WP5 限额。
    abstract class ContextBuilder
      abstract def build(input : ContextBuilderInput) : ContextBuilderOutput

      def validate_output!(input : ContextBuilderInput, output : ContextBuilderOutput) : Nil
        Context.validate_context_output!(input, output)
      end
    end

    # SessionCompactor 待压缩的不可变消息范围。
    class MessageRange
      def initialize(messages : Array(TranscriptMessage),
                     source_message_ids : Array(String)? = nil)
        @messages = messages.dup
        @source_message_ids = (source_message_ids || messages.map(&.id)).dup
      end

      def messages : Array(TranscriptMessage)
        @messages.dup
      end

      def source_message_ids : Array(String)
        @source_message_ids.dup
      end

      def size : Int32
        @messages.size
      end

      def empty? : Bool
        @messages.empty?
      end

      def validate! : Nil
        @messages.each(&.validate!)
        message_ids = @messages.map(&.id)
        ids = @source_message_ids
        if !@messages.empty? && ids.empty?
          raise ContractError.new(ERROR_INVALID_INPUT, "message range source ids must not be empty")
        end
        if ids.uniq.size != ids.size
          raise ContractError.new(ERROR_INVALID_INPUT, "message range source ids must be unique")
        end
        ids.each do |id|
          unless message_ids.includes?(id)
            raise ContractError.new(ERROR_INVALID_INPUT, "message range source id '#{id}' is not in the range")
          end
        end
      end
    end

    # SessionCompactor 输入：不可变消息范围 + 宿主预算（可选可信 scope）。
    class SessionCompactorInput
      getter range : MessageRange
      getter budget : TokenBudget
      getter scope : TrustedScope?

      def initialize(@range : MessageRange, @budget : TokenBudget = TokenBudget.new,
                     @scope : TrustedScope? = nil)
      end

      def messages : Array(TranscriptMessage)
        @range.messages
      end

      def source_message_ids : Array(String)
        @range.source_message_ids
      end

      def validate! : Nil
        @range.validate!
        @budget.validate!
        @scope.try(&.validate!)
      end
    end

    # 保留边界（宿主压缩提交与 checkpoint 仍归宿主）。
    struct RetentionBoundary
      getter first_retained_message_id : String?
      getter retained_messages : Int32
      getter dropped_messages : Int32

      def initialize(@first_retained_message_id : String? = nil,
                     @retained_messages : Int32 = 0, @dropped_messages : Int32 = 0)
      end

      def validate! : Nil
        if @retained_messages < 0 || @dropped_messages < 0
          raise ContractError.new(ERROR_INVALID_OUTPUT, "retention boundary counts must not be negative")
        end
        if id = @first_retained_message_id
          raise ContractError.new(ERROR_INVALID_OUTPUT, "first_retained_message_id must not be empty") if id.strip.empty?
        end
      end
    end

    # SessionCompactor 审计元数据（摘要版本/插件版本/估算等；宿主落库在 WP4）。
    struct CompactionAudit
      getter summary_version : String
      getter plugin_id : String?
      getter plugin_version : String?
      getter estimated_tokens : Int32?
      getter source_hash : String?

      def initialize(@summary_version : String, @plugin_id : String? = nil,
                     @plugin_version : String? = nil, @estimated_tokens : Int32? = nil,
                     @source_hash : String? = nil)
      end

      def validate! : Nil
        if @summary_version.strip.empty?
          raise ContractError.new(ERROR_INVALID_OUTPUT, "audit summary_version must not be empty")
        end
        if tokens = @estimated_tokens
          raise ContractError.new(ERROR_INVALID_OUTPUT, "audit estimated_tokens must not be negative") if tokens < 0
        end
      end
    end

    class SessionCompactorOutput
      getter summary : String
      getter retention_boundary : RetentionBoundary
      getter audit : CompactionAudit

      def initialize(@summary : String,
                     @retention_boundary : RetentionBoundary,
                     source_message_ids : Array(String),
                     @audit : CompactionAudit)
        @source_message_ids = source_message_ids.dup
      end

      def source_message_ids : Array(String)
        @source_message_ids.dup
      end

      def retained_boundary : RetentionBoundary
        @retention_boundary
      end

      def audit_metadata : CompactionAudit
        @audit
      end

      def summary_version : String
        @audit.summary_version
      end
    end

    # SessionCompactor 扩展点：可替换压缩策略；只输出摘要/保留边界/来源/审计，
    # 不直接提交存储、不改 checkpoint 或历史（均归宿主）。
    abstract class SessionCompactor
      abstract def compact(input : SessionCompactorInput) : SessionCompactorOutput

      def validate_output!(input : SessionCompactorInput, output : SessionCompactorOutput) : Nil
        Context.validate_compaction_output!(input, output)
      end
    end

    # 私有帮助：角色闭集校验。
    def self.validate_role!(role : String) : Nil
      unless MESSAGE_ROLES.includes?(role)
        raise ContractError.new(ERROR_INVALID_INPUT,
          "message role must be one of #{MESSAGE_ROLES.join(", ")} (got '#{role}')")
      end
    end

    # 宿主校验 ContextBuilder 输出：不可删段/ReAct 中间消息顺序与原文保留、
    # 记忆引用不越出只读视图、预算/估算/截断诊断合法。
    def self.validate_context_output!(input : ContextBuilderInput, output : ContextBuilderOutput) : Nil
      input.validate!
      output.diagnostics.validate!
      validate_host_preservation!(input, output.messages)
      validate_memory_references!(input, output.referenced_memory_ids)
      validate_builder_diagnostics!(input, output.diagnostics)
    end

    # 宿主段不可删：mandatory segments + ReAct messages 按输入顺序、原文保留。
    def self.validate_host_preservation!(input : ContextBuilderInput,
                                         messages : Array(ContextMessage)) : Nil
      expected = [] of Tuple(String, String, String)
      input.mandatory_segments.each { |segment| expected << {"mandatory", segment.role, segment.content} }
      input.react_messages.each { |message| expected << {"react", message.role, message.content} }
      cursor = 0
      messages.each do |message|
        message.validate!
        next if cursor >= expected.size
        role = expected[cursor][1]
        content = expected[cursor][2]
        if message.role == role && message.content == content
          cursor += 1
        end
      end
      if cursor < expected.size
        label, _role, _content = expected[cursor]
        raise ContractError.new(ERROR_AUTHORITY_VIOLATION,
          "host #{label} segment removed or modified at position #{cursor}")
      end
    end

    # 记忆引用必须命中宿主只读记忆视图，禁止插件伪造/越界引用。
    def self.validate_memory_references!(input : ContextBuilderInput,
                                         referenced_memory_ids : Array(String)) : Nil
      known_ids = input.memory.ids.to_set
      referenced_memory_ids.each do |id|
        unless known_ids.includes?(id)
          raise ContractError.new(ERROR_AUTHORITY_VIOLATION,
            "referenced memory '#{id}' is not in the host read-only memory view")
        end
      end
    end

    # 诊断元数据：预算不可被插件改写，估算不得超可用预算，截断须带范围。
    def self.validate_builder_diagnostics!(input : ContextBuilderInput,
                                           diagnostics : ContextDiagnostics) : Nil
      if input.budget.max_tokens > 0 && diagnostics.budget_tokens != input.budget.max_tokens
        raise ContractError.new(ERROR_AUTHORITY_VIOLATION,
          "diagnostics budget_tokens #{diagnostics.budget_tokens} does not match host budget #{input.budget.max_tokens}")
      end
      if estimated = diagnostics.estimated_tokens
        if input.budget.max_tokens > 0 && estimated > input.budget.available_tokens
          raise ContractError.new(ERROR_BUDGET_EXCEEDED,
            "estimated tokens #{estimated} exceed available budget #{input.budget.available_tokens}")
        end
      end
      if diagnostics.truncated? && diagnostics.truncation.nil?
        raise ContractError.new(ERROR_INVALID_OUTPUT,
          "truncated diagnostics must carry a truncation range")
      end
    end

    # 宿主校验 SessionCompactor 输出：摘要非空、保留边界与审计合法、来源消息
    # 标识均是输入范围子集（禁止无来源/伪造标识）、估算不越过预算。
    def self.validate_compaction_output!(input : SessionCompactorInput, output : SessionCompactorOutput) : Nil
      input.validate!
      if output.summary.strip.empty?
        raise ContractError.new(ERROR_INVALID_OUTPUT, "compaction summary must not be empty")
      end
      output.retention_boundary.validate!
      output.audit.validate!
      range_ids = input.source_message_ids
      range_id_set = range_ids.to_set
      output_ids = output.source_message_ids
      if !input.range.empty? && output_ids.empty?
        raise ContractError.new(ERROR_INVALID_OUTPUT, "compaction source_message_ids must not be empty")
      end
      if output_ids.uniq.size != output_ids.size
        raise ContractError.new(ERROR_INVALID_OUTPUT, "compaction source_message_ids must be unique")
      end
      output_ids.each do |id|
        unless range_id_set.includes?(id)
          raise ContractError.new(ERROR_SOURCE_MISMATCH,
            "compaction source_message_id '#{id}' is not in the input range")
        end
      end
      if output.retention_boundary.retained_messages + output.retention_boundary.dropped_messages > input.range.size &&
         input.range.size > 0
        raise ContractError.new(ERROR_INVALID_OUTPUT,
          "retention boundary counts exceed input message range size")
      end
      if estimated = output.audit.estimated_tokens
        if input.budget.max_tokens > 0 && estimated > input.budget.available_tokens
          raise ContractError.new(ERROR_BUDGET_EXCEEDED,
            "compaction estimated tokens #{estimated} exceed available budget #{input.budget.available_tokens}")
        end
      end
    end
  end

  # 兼容常见命名空间：Agents::Context / Agents::ContextBuilder / Plugins::ContextBuilder。
  module Agents
    alias Context = ::Sebas::Context
    alias ContextBuilder = ::Sebas::Context::ContextBuilder
    alias SessionCompactor = ::Sebas::Context::SessionCompactor
  end

  alias ContextBuilder = Context::ContextBuilder
  alias SessionCompactor = Context::SessionCompactor
end

alias ContextBuilder = Sebas::Context::ContextBuilder
alias SessionCompactor = Sebas::Context::SessionCompactor
