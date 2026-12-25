# 对话层命令注册表（M8.6-WP1 #653，Proposal chat-slash-commands A1/A2/A3/A6）。
#
# 职责：注册命令的元数据（canonical 名 / 参数文法 / 一句说明 / 是否提升 /
# 渠道可用性），并提供 A2 的判定文法与 A6 的 canonical 归一化位。注册表只做
# 「是不是命令、是哪个命令、参数是什么」，不执行命令——执行仍由 Gateway 的
# handler 承担（注册表不持有 store/gateway 状态，便于 IPC 侧匿名读元数据）。
#
# 判定口径（A2，保守优先）：
# - 整条消息 `strip` 后以 `/` 起首；含换行的一律不视为命令（多行正文，
#   避免邮件引用/粘贴多行被当成命令）。
# - 名字文法 `^/([a-z][a-z0-9-]*)(?:[ \t]+(.*))?$`；`/etc/hosts` 这类路径因
#   名字后紧跟 `/` 不匹配，照常作为聊天文本。
# - 无参命令必须整条精确匹配（`/stop now` 是参数错误）；带参命令参数同首行。
# - 未注册的名字 = 未知命令（A3 回执）；已注册但参数非法 = Invalid（显式错误），
#   两者都不进批次、不送 LLM。
require "../../log"
require "../../routing/binding"
require "../bus/inbound_sanitize"

module Sebas
  module Platform
    module CLI
      # 对话层命令注册表：唯一命令清单与判定入口。
      class CommandRegistry
        Log = Sebas::Log.for("gateway.commands")

        # 参数形态：无参（整条精确匹配）或单行带参（首行即命令，参数同行）。
        enum Arity
          None
          SingleLine
        end

        # 判定结果类别。
        enum Kind
          NotACommand
          Matched
          Unknown
          Invalid
        end

        # 一条命令的元数据（A6：注册表即文档，/help 与 commands.list 同源）。
        class Spec
          getter name : String
          getter usage : String
          getter summary : String
          getter? elevated : Bool
          getter arity : Arity
          # 只读命令（A4）：归档会话上放行（归档可查不可写）；只读命令不得
          # 写 transcript 之外的会话状态。
          getter? read_only : Bool
          # 渠道可用性：空数组 = 全部渠道可用（首版 P0 命令全渠道同语义）。
          getter channels : Array(String)

          def initialize(@name : String, @usage : String, @summary : String,
                         @elevated : Bool = false, @arity : Arity = Arity::None,
                         @read_only : Bool = false, @channels : Array(String) = [] of String)
          end

          def available_on?(channel : String) : Bool
            @channels.empty? || @channels.includes?(channel)
          end

          def to_json(json : JSON::Builder) : Nil
            json.object do
              json.field "name", @name
              json.field "usage", @usage
              json.field "summary", @summary
              json.field "elevated", @elevated
              json.field "read_only", @read_only
              json.field "channels", @channels
            end
          end
        end

        # 判定结果：kind 决定分支；命中时 spec/args 有效，未知时 name 有效。
        struct Lookup
          getter kind : Kind
          getter spec : Spec?
          getter args : String
          getter name : String
          getter error : String?

          def initialize(@kind : Kind, @spec : Spec? = nil, @args : String = "",
                         @name : String = "", @error : String? = nil)
          end
        end

        # P0 命令面（§5）。顺序即 /help 展示顺序；提升命令首版无（WP3 再加
        # /approve /deny，届时 elevated: true 与白名单同包落地）。
        SPECS = [
          Spec.new(name: "help", usage: "/help", summary: "列出当前渠道可用命令", read_only: true),
          Spec.new(name: "status", usage: "/status", summary: "当前会话状态摘要（只读）", read_only: true),
          Spec.new(name: "new", usage: "/new", summary: "封存当前话题段，开启新话题"),
          Spec.new(name: "stop", usage: "/stop", summary: "协作式中止当前 turn（轮边界生效）"),
          Spec.new(name: "flush", usage: "/flush", summary: "立即封存当前收集中的批次"),
          Spec.new(name: "steer", usage: "/steer <text>", summary: "向在途 turn 注入纠偏，或转入队列",
            arity: Arity::SingleLine),
          Spec.new(name: "approve", usage: "/approve <id>", summary: "批准一条 pending 审批",
            elevated: true, arity: Arity::SingleLine),
          Spec.new(name: "deny", usage: "/deny <id>", summary: "拒绝一条 pending 审批",
            elevated: true, arity: Arity::SingleLine),
          # /fork（M10.6-WP1 #987，契约 console-fork-command.md §2.1）：elevated
          # 与 /approve 同白名单闸；参数闭集见 §2.2，不提供 --parent。
          Spec.new(name: "fork", usage: "/fork <task> [--count N] [--mode all|any|allSettled] [--deadline 秒] [--role R]",
            summary: "在当前会话发起一次 fork 编排，join 结论回写本会话",
            elevated: true, arity: Arity::SingleLine),
        ]

        # 名字文法：整条消息以命令名起首，名字后可跟空白与参数（单行）。
        NAME_PATTERN = /\A\/([a-z][a-z0-9-]*)(?:[ \t]+(.*))?\z/

        # 全部注册项（canonical 顺序）。
        def self.all : Array(Spec)
          SPECS
        end

        # 指定渠道可见的命令（/help 与 commands.list 共用过滤口径）。
        def self.available(channel : String = "*") : Array(Spec)
          SPECS.select(&.available_on?(channel))
        end

        # 按 canonical 名查找。
        def self.find(name : String) : Spec?
          SPECS.find { |spec| spec.name == name }
        end

        # email 引用剥离（M8.6-WP4 #656）：命令判定前移除引用块——`>` 起首行、
        # `On ... wrote:` 之后的部分、`-- ` 签名分隔之后的部分。剥离只用于判定，
        # 入会话正文保持原样。
        def self.strip_email_quote_junk(content : String) : String
          content = ::Sebas::Platform::Bus::InboundSanitize.text(content)
          kept = [] of String
          content.split('\n').each do |raw|
            line = raw.chomp('\r')
            break if line.matches?(/\AOn .+wrote:\s*\z/i)
            break if line == "-- "
            break if line == "--"
            next if line.lstrip.starts_with?('>')
            kept << line
          end
          kept.join('\n').strip
        end

        # A2 判定：返回 NotACommand / Matched(spec, args) / Unknown(name) /
        # Invalid(error)。路径、URL 与多行正文保持普通文本；其余以 `/` 起首的
        # 单行消息都是命令尝试，出错时立即回执，不落入 LLM。
        def self.parse(content : String) : Lookup
          text = ::Sebas::Platform::Bus::InboundSanitize.text(content).strip
          return Lookup.new(Kind::NotACommand) if text.empty? || !text.starts_with?('/')
          # 多行正文一律不视为命令（带参命令首版只支持单行）。
          return Lookup.new(Kind::NotACommand) if text.includes?('\n')

          match = text.match(NAME_PATTERN)
          # `/etc/hosts`、相对路径、URL 路径等名字后跟 `/` 的文本不匹配文法，
          # 走单独的路径判定；其余是畸形或未知命令尝试。
          return malformed_lookup(text) unless match

          name = match[1]
          args = match[2]?.to_s.strip
          spec = find(name)
          return Lookup.new(Kind::Unknown, name: name) unless spec
          # 无参命令带参数是用法错误：立即回执 usage，不当作聊天送 LLM。
          if spec.arity.none? && !args.empty?
            return Lookup.new(Kind::Invalid, name: name,
              error: "error: /#{name} does not accept arguments（usage: #{spec.usage}）")
          end

          Lookup.new(Kind::Matched, spec: spec, args: args)
        end

        # 不匹配名字文法的单行 `/` 文本：名字段内含 `/`（`/etc/hosts`、`//host`）
        # 仍按路径/URL 聊天；其余视为畸形或未知命令，返回显式错误。
        private def self.malformed_lookup(text : String) : Lookup
          token = text.split(/[ \t]/, 2).first
          return Lookup.new(Kind::Invalid, error: "error: missing command name（可用 /help 查看）") if token == "/"
          # 首段内再出现 `/` 的是路径/URL（不是命令），保持聊天行为。
          return Lookup.new(Kind::NotACommand) if token[1..].includes?('/')

          Lookup.new(Kind::Unknown, name: token[1..])
        end

        # A6 canonical 归一化位：首版无别名，返回原名；后续加别名时在此归一化，
        # 判定顺序固定 normalize → 权限 → 分发（§9 裁决 3）。
        def self.canonical(name : String) : String
          name
        end

        # /help 渲染（纯文本单条多行，email 可直接读）。提升命令附授权提示（A6）。
        def self.help_text(channel : String = "*") : String
          lines = available(channel).map do |spec|
            line = "#{spec.usage} — #{spec.summary}"
            spec.elevated? ? "#{line}（提升命令，需 elevated_allow_from 授权）" : line
          end
          lines.join("\n")
        end

        # 提升命令白名单（M8.6-WP3 #655，A4）：条目文法 channel:account:peer，各段
        # 允许 `*`；匹配复用 routing 的 most-specific 口径（
        # BindingRule + Table.resolve），不再造第二套模式语言。空 = 全拒（fail-closed）。
        def self.elevated_allowed?(entries : Array(String), channel : String,
                                   account : String, peer : String) : Bool
          rules = entries.compact_map do |entry|
            parts = entry.split(':', 3)
            next unless parts.size == 3
            Routing::BindingRule.new(parts[0], parts[1], parts[2], "allowed")
          end
          !rules.empty? && Routing::Table.resolve(rules, channel, account, peer) == "allowed"
        end

        # commands.list 载荷（只读元数据，供 TUI 补全与渠道注册消费）。
        def self.metadata : Array(Spec)
          SPECS
        end
      end
    end
  end
end
