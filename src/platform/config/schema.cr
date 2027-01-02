require "yaml"
require "./avatar"
require "./calendar_connectors"
require "./inbound_raw_config"
require "./notices_config"
require "./update_config"
require "../../sessions/scheduling/policy"
require "../../tools/web/config"

# 配置 schema（design.md §3.4 配置树；M0-WP2 承载，M1-WP1 数组化语义已在 day one 就位：
# channels.<type>.accounts[] 为数组结构，M0 仅运行单账号，M1 起多账号并存）
#
# YAML::Serializable 约定：缺省键回退到「字段声明处的内联默认值」；
# 节点类默认值引用其他节点类（如 Config.channels = Channels.new）时，被引用类
# 必须自带显式 initialize（serializable 宏会替换掉默认无参构造）。
module Sebas
  module Platform
    module Config
      alias SessionPolicyConfig = ::Sebas::Sessions::Scheduling::SessionPolicyConfig

      # 渠道类型总表（宏样板的展开源；新增渠道在此登记）
      # telegram 为 M3-WP7 扩展点定稿先行登记（m8 提案 §4.1）：schema/绑定校验已生效，
      # 适配器接线属 M8.1-WP3（接入实现前配置可校验但无收发）。
      # tui（M6.5-WP4 #267）为本地渠道：account 固定 local，绑定写
      # `{ channel: tui, account: local, peer: <peer>, agent: <agent> }`；
      # 无网络凭据，收发经管理面 IPC（tui.input / tui.output）。
      # slack 为 M8.1-WP1 扩展点定稿先行登记（#235）：双 token 命名凭据集
      # （app_token + bot_token）走 credentials/credential_refs 字典校验，
      # 适配器接线属 M8.1-WP5（接入前配置可校验、发送时 Registry 查无适配器 fail-loud）。
      # weixin 为 M10.2-WP3 扩展（#877，weixin-qqbot-telegram-channel-onboarding.md
      # §3）：iLink 扫码绑定——配置可校验、onboarding 可绑定；收发接线属
      # M10.2-WP4（接入前 Registry 查无适配器 fail-loud）。
      # qqbot 为 M10.2-WP5 扩展（#879，同提案 §3/§6.3）：手工 AppID/AppSecret
      # WebSocket Gateway——配置可校验、onboarding 可绑定；收发接线属
      # M10.2-WP6+（接入前 Registry 查无适配器 fail-loud）。真实 C2C 与群聊 @
      # 往返留 M10.2-WP9。
      CHANNEL_TYPES = %w[email wecom lark telegram slack tui weixin qqbot dingtalk]
      # 身份块时间粒度闭集（M11.8-WP1 #1215，契约 agent-identity-prompt.md §5.1/§5.2）：
      # date（默认，保前缀缓存稳定）| timestamp（分钟粒度带偏移）| off（不输出时间行）。
      IDENTITY_TIME_MODES = %w[date timestamp off]
      # 运行模式：multi = 多 Agent 编排（缺省）；solo = 严格单 Agent、渠道/workflow 默认全归唯一 agent。
      MODE_MULTI       = "multi"
      MODE_SOLO        = "solo"
      MODES            = [MODE_MULTI, MODE_SOLO]
      DEFAULT_AGENT_ID = "main"

      # 微信 iLink API 白名单（M10.2-WP3 #877，契约 §3「只接受固定 HTTPS 主机」）：
      # api_base_url 显式配置时主机必须在内；缺省官方主机。
      WEIXIN_ALLOWED_API_HOSTS = %w[ilinkai.weixin.qq.com]
      WEIXIN_DEFAULT_API_BASE  = "https://ilinkai.weixin.qq.com"

      # QQ Bot API 主机白名单（M10.2-WP5 #879，契约 §6.3）：官方文档列
      # api.bot.qq.com、SDK 默认 bots.qq.com——两者都入白名单，实现期用测试
      # Bot 确认后收敛；api_base_url 显式配置时主机必须在内。
      QQBOT_ALLOWED_API_HOSTS = %w[api.bot.qq.com bots.qq.com]
      QQBOT_DEFAULT_API_BASE  = "https://api.bot.qq.com"
      # WSS 官方主机（GET /gateway 返回的 wss URL 只接受这些主机）。
      QQBOT_ALLOWED_WSS_HOSTS = %w[api.sgroup.qq.com]

      class Config
        include YAML::Serializable
        # 运行模式：multi（缺省，多 Agent 编排）| solo（严格单 Agent、渠道/workflow 默认全归唯一 agent）
        getter mode : String = MODE_MULTI
        getter channels : Channels = Channels.new
        # provider 层（#214）：厂商级配置（密钥/base_url/protocol），agent 按名引用、
        # 多 agent 共享一份密钥；热更新整根替换，密钥轮换下个 turn 生效
        getter providers : Hash(String, ProviderConfig) = {} of String => ProviderConfig
        getter agents : Hash(String, AgentConfig) = {} of String => AgentConfig
        # 身份块配置（M11.8-WP1 #1215，契约 agent-identity-prompt.md §5.1）：
        # 顶层 identity.inject 为全局默认，agents.<id>.identity.inject 定向覆盖。
        getter identity : IdentityConfig?
        # 上下文管理扩展点配置（M12.7-WP1 #1154，契约 pluggable-context-management.md §5.1）：
        # 顶层 context 为全局默认，agents.<id>.context 逐字段覆盖；默认 builtin/builtin/
        # fail_closed/0。字段可空以区分未写与显式值，继承由 Agents::Context::Settings 单点解析。
        getter context : ContextConfig?
        getter bindings : Array(BindingConfig) = [] of BindingConfig
        getter gateway : GatewayConfig = GatewayConfig.new
        getter plugins : PluginsConfig = PluginsConfig.new
        # web 面（M7.6-WP1 #481）：值对象定义在 src/tools/web/config.cr，
        # 本处只挂引用——工具面不得反向依赖平台配置层。
        getter web : ::Sebas::Tools::Web::Config = ::Sebas::Tools::Web::Config.new
        # 命令执行配置面（M8.4-WP1 #496）：默认关闭，先于任何进程启动代码生效。
        getter command : CommandConfig = CommandConfig.new
        # 审批配置（M8.4-WP1 #496）：mode 仅 manual | smart | off；"deny" 不再合法。
        getter approval : ApprovalConfig = ApprovalConfig.new
        # 日历写目标（M7 #645）：只声明「往哪写」，读适配器口径仍走各自渠道配置。
        getter calendar : CalendarConfig = CalendarConfig.new
        # MCP 服务端挂载（M8.3-WP5）：缺省关闭，不改变现有装配。
        getter mcp : McpConfig = McpConfig.new
        # email 原件留存（M12.3-WP2 #1039）：默认关闭；配置快照在启动、
        # 热更新与账号新建/轮换三条适配器装配路径上同源传递。
        getter inbound_raw : InboundRawConfig = InboundRawConfig.new
        # 广播/系统通知（M12.6-WP3 #1067）：默认开启；仅控自动源与命令上限。
        getter notices : NoticesConfig = NoticesConfig.new
        # 自更新策略（M13-WP1 #1141，self-update.md §5.6）：nil = 未写 `update`
        # 块，保持既有行为（不创建默认实例、不触发任何更新语义）。
        getter update : UpdateConfig?
        # agents.d 运行时来源（M11.2-WP2 #937）：agent id → "config" / "agents.d"，
        # 供 agents.list.origin 展示；不写进 YAML。
        @[YAML::Field(ignore: true)]
        getter agent_origins : Hash(String, String) = {} of String => String
        # agents.d 条目的来源文件（"agents.d/<file>"），只用于装载校验错误定位
        # agents.d/<file>#<id>.<field>；主配置条目不登记。
        @[YAML::Field(ignore: true)]
        getter agent_sources : Hash(String, String) = {} of String => String

        def solo? : Bool
          mode == MODE_SOLO
        end

        # solo 且满足单 Agent 约束时返回唯一 agent id；非 solo 或数量非法时为 nil（fail-closed）。
        def solo_agent_id : String?
          return unless solo?
          return unless agents.size == 1
          agents.keys.first
        end

        # 未显式声明身份的默认执行归属：非 solo 恒为 main（存量行为），solo 为唯一 agent。
        def default_agent_id : String
          solo_agent_id || DEFAULT_AGENT_ID
        end

        # 热更新整根替换需要可空构造（CURRENT 初始占位）
        def initialize
        end
      end

      # 命令执行配置面（M8.4-WP1 #496，契约 command-execution.md §5）。
      class CommandConfig
        include YAML::Serializable
        getter? enabled : Bool = false
        getter workspace_root : String?
        getter allowed_commands : Array(String) = [] of String
        getter allowed_roots : Array(String) = [] of String
        getter env_allowlist : Array(String) = [] of String
        getter timeout_ms : Int32 = 30_000
        getter max_timeout_ms : Int32 = 600_000
        getter max_output_bytes : Int32 = 65_536
        getter max_concurrent : Int32 = 2
        getter shell : ShellConfig = ShellConfig.new

        def initialize
        end
      end

      class ShellConfig
        include YAML::Serializable
        getter? enabled : Bool = false
        getter kind : String = "auto"

        def initialize
        end
      end

      # 审批配置（M8.4-WP1 #496）：manual | smart | off，默认 manual。
      class ApprovalConfig
        include YAML::Serializable
        getter mode : String = "manual"
        getter timeout_seconds : Int32 = 300

        def initialize
        end
      end

      # 日历配置面：写目标（M7 #645）+ 只读镜像连接器与同步节奏（§9.13）。
      #
      # 契约：docs/design/proposals/calendar-adapter-contract.md §9.8（写端口以批次身份为前提）
      # 与 §9.1（目标三元组 provider/account/collection）。凭据**不进配置文件**：这里只登记
      # vault 键名，由 gateway 装配时用 Keys::Vault#get 解析，缺失即 fail-closed 不装配。
      class CalendarConfig
        include YAML::Serializable
        getter projection : ProjectionConfig = ProjectionConfig.new
        getter connectors : Array(ConnectorConfig) = [] of ConnectorConfig
        getter sync : CalendarSyncConfig = CalendarSyncConfig.new

        def initialize
        end

        def validate_projection! : Nil
          projection.validate!
        end

        # 读侧连接器：声明完整、账号唯一（同账号两条会让镜像库的集合归属二义）
        def validate_connectors! : Nil
          errors = sync.errors
          seen = Set(String).new
          connectors.each do |connector|
            errors.concat(connector.errors)
            next if connector.account.strip.empty?
            unless seen.add?(connector.account)
              errors << "calendar.connectors 账号重复：#{connector.account}"
            end
          end
          raise ValidationError.new(errors) unless errors.empty?
        end

        # 装配变化检测（热更新比较用；连接器与轮询间隔任一变化即重建同步驱动）
        def connectors_signature : String
          "#{sync.poll_interval_seconds}|#{connectors.map(&.signature).join("\n")}"
        end
      end

      class ProjectionConfig
        include YAML::Serializable
        getter? enabled : Bool = false
        getter targets : Array(ProjectionTargetConfig) = [] of ProjectionTargetConfig

        def initialize
        end

        # 启用即要求至少一个目标；未启用时允许留空（默认配置不启用写端口）
        def validate! : Nil
          return unless enabled?
          raise ValidationError.new(["calendar.projection.enabled 为 true 但没有声明 targets"]) if targets.empty?

          seen = Set(String).new
          targets.each do |target|
            target.validate!
            key = "#{target.account}/#{target.collection}"
            raise ValidationError.new(["calendar.projection.targets 重复：#{key}"]) if seen.includes?(key)

            seen << key
          end
        end
      end

      class ProjectionTargetConfig
        include YAML::Serializable
        getter account : String
        getter provider : String = "caldav"
        getter base_url : String
        getter collection : String
        getter username : String?
        # 凭据指针（vault 内的 name，如 password / app_password）；缺省 password
        getter credential : String?

        # 空构造供 YAML::Serializable 使用；必填项由 validate! 在加载期拒绝空值
        def initialize
          @account = ""
          @base_url = ""
          @collection = "/"
        end

        def credential_name : String
          credential || "password"
        end

        # 投影三元组的 collection_id（§9.1 不按名称匹配，集合路径即身份）
        def collection_id : String
          collection
        end

        def validate! : Nil
          raise ValidationError.new(["calendar.projection.targets[].account 不能为空"]) if account.strip.empty?
          unless provider == "caldav"
            raise ValidationError.new(["calendar.projection.targets[].provider 目前只支持 caldav：#{provider}"])
          end
          unless base_url.starts_with?("https://")
            raise ValidationError.new(["calendar.projection.targets[].base_url 必须是 https://：#{base_url}"])
          end
          return if collection.starts_with?("/")

          raise ValidationError.new(["calendar.projection.targets[].collection 必须以 / 开头：#{collection}"])
        end
      end

      class Channels
        include YAML::Serializable
        getter email : EmailChannel?
        getter wecom : WecomChannel?
        getter lark : LarkChannel?
        getter telegram : TelegramChannel?
        getter slack : SlackChannel?
        getter tui : TuiChannel?
        getter weixin : WeixinChannel?
        getter qqbot : QqbotChannel?
        getter dingtalk : DingtalkChannel?

        def initialize
        end

        def account_ids(channel_type : String) : Array(String)
          case channel_type
          when "email"    then email_account_ids
          when "wecom"    then wecom_account_ids
          when "lark"     then lark_account_ids
          when "telegram" then telegram_account_ids
          when "slack"    then slack_account_ids
          when "tui"      then tui_account_ids
          when "weixin"   then weixin_account_ids
          when "qqbot"    then qqbot_account_ids
          when "dingtalk" then dingtalk_account_ids
          else                 [] of String
          end
        end

        private def email_account_ids : Array(String)
          email.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def wecom_account_ids : Array(String)
          wecom.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def lark_account_ids : Array(String)
          lark.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def telegram_account_ids : Array(String)
          telegram.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def slack_account_ids : Array(String)
          slack.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def tui_account_ids : Array(String)
          tui.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def weixin_account_ids : Array(String)
          weixin.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def qqbot_account_ids : Array(String)
          qqbot.try { |channel| channel.accounts.map(&.id) } || [] of String
        end

        private def dingtalk_account_ids : Array(String)
          dingtalk.try { |channel| channel.accounts.map(&.id) } || [] of String
        end
      end

      # 各渠道账号壳层：accounts[] 数组（§3.4），由宏按 CHANNEL_TYPES 批量生成
      {% for ct in CHANNEL_TYPES %}
        class {{ ct.camelcase.id }}Channel
          include YAML::Serializable
          getter accounts : Array({{ ct.camelcase.id }}Account) = [] of {{ ct.camelcase.id }}Account
        end
      {% end %}

      # Telegram 渠道壳的 manager 扩展（M10.2-WP6 #880）：宏生成的通用壳只有
      # accounts，manager_bot 按契约 §3 嵌在 telegram: 下，单独补挂（Crystal
      # 部分类可重开；不影响其它渠道壳）。
      class TelegramChannel
        getter manager_bot : TelegramManagerBot?
      end

      abstract class AccountBase
        include YAML::Serializable
        getter id : String
        # 账号展示别名（M11-WP4 #930，契约 §4.6）：可选、纯展示元数据，
        # 不参与路由与会话键；accounts.list 回执返回、accounts.update 可改。
        getter display_name : String?

        # 渠道凭据引用（M4x-Setup-WP4 #560）：`<name> => keyring:<channel>/<account>/<name>`。
        # 与 `credentials` 同名键冲突时引用优先（引用是显式指针，明文是兼容路径）；
        # 缺失条目 fail-closed，由 gateway 在装配前解析。
        getter credential_refs : Hash(String, String) = {} of String => String

        # 账号启停开关（M8.8-WP1 #846，accounts-admin-write.md §4.2）：缺省 true
        # 保持既有配置全启用。enable/disable 写此字段并经热更新管线生效，
        # 替代旧 AccountsAdmin 的进程内 @disabled 集合。
        getter? enabled : Bool = true

        # 显式缺凭据许可（Q4，§4.2）：accounts.create 落账号时置 true 且不写凭据，
        # Loader 只对此显式账号跳过缺必填凭据的拒绝（结构校验不豁免）；
        # gateway 对必需凭据不齐的账号不装配 adapter。凭据补齐（如 rotate）且
        # enabled=true 即随重建启动；该字段是显式许可，rotate 不在配置里清它，
        # 也不得因它放宽普通账号的校验。
        getter? allow_missing_credentials : Bool = false

        # 必需凭据组（每组内的名字任选其一即视为该组齐备；空数组 = 无凭据要求）。
        # 凭据型子类各自覆写；loader 校验、gateway 装配 skip 与 enable 校验共用
        # 同一份判定，不在三处各写一套。
        def required_credential_groups : Array(Array(String))
          [] of Array(String)
        end

        # 凭据是否齐备：所有组各至少命中一个名字（明文 credentials 或
        # credential_refs 皆可，与 loader 的 credential? 同口径）。
        def credentials_complete? : Bool
          required_credential_groups.all? do |group|
            group.any? { |name| credential_present?(name) }
          end
        end

        # 子类凭据名字面呈现（带 credentials 字典的子类覆写；基类无字典恒缺）。
        protected def credential_present?(name : String) : Bool
          false
        end

        # 明文/引用二选一的公共判定（与 loader credential? 同口径）。
        private def plain_or_ref_present?(credentials : Hash(String, String), name : String) : Bool
          if plain = credentials[name]?
            return true unless plain.strip.empty?
          end
          raw = @credential_refs[name]?
          !raw.nil? && !raw.strip.empty?
        end
      end

      class EmailAccount < AccountBase
        getter platform : String?
        getter receive : String = "imap-idle" # 仅 imap-idle；gmail-api 未实现，loader 直接拒绝（§5.4）
        getter smtp : SmtpConfig?
        getter credentials : Hash(String, String) = {} of String => String

        # 日志展示用掩码地址（非秘密也不完整暴露）：本地部分首尾字符保留、中间 ***，
        # 域名全显。例：pingfan.ray@gmail.com → p***y@gmail.com；缺 user 或格式
        # 异常返回 "-"（日志可恒定插值，不产生 nil 分支）。
        def masked_user : String
          user = credentials["user"]?
          return "-" if user.nil? || user.empty?
          local, sep, domain = user.partition("@")
          return "-" if sep.empty? || local.empty? || domain.empty?
          masked = local.size >= 4 ? "#{local[0]}***#{local[-1]}" : "#{local[0]}***"
          "#{masked}@#{domain}"
        end

        def required_credential_groups : Array(Array(String))
          [["user"], ["password"]]
        end

        protected def credential_present?(name : String) : Bool
          plain_or_ref_present?(@credentials, name)
        end
      end

      class SmtpConfig
        include YAML::Serializable
        # 规范 SMTP 主机（Gmail 为 smtp.gmail.com）。缺省回退 `AccountBase#platform`，
        # 既有「只给 platform」的配置零改动可加载；TLS 证书仍按实际连接主机名校验。
        getter host : String?
        getter port : Int32 = 465
        getter tls : String = "implicit" # implicit | starttls | none
      end

      class WecomAccount < AccountBase
        getter mode : String = "aibot-longconn" # aibot-longconn | app-callback（§5.5）
        getter callback_path : String?
        # 出站 API base（M8.1-WP2 #232，与 Telegram 的 api_base_url 同范式）：
        # 缺省官方 qyapi.weixin.qq.com；自建反代/测试 mock 时显式配置。
        getter api_base_url : String?
        # aibot-longconn 凭据：`bot_id` + `aibot_secret`（扫码新写路径，M8.7-WP3 #822）；
        # 只写 `corpid` 的旧配置由 loader 接受并零改动可用。
        getter credentials : Hash(String, String) = {} of String => String

        def required_credential_groups : Array(Array(String))
          if mode == "aibot-longconn"
            [["bot_id", "corpid"], ["aibot_secret"]]
          else
            [["corpid"], ["agentid"], ["token"], ["aes_key"], ["secret"]]
          end
        end

        protected def credential_present?(name : String) : Bool
          plain_or_ref_present?(@credentials, name)
        end
      end

      class LarkAccount < AccountBase
        getter platform : String                # feishu.cn | larksuite.com（base_url 必须入账号配置 §5.6）
        getter receive : String = "ws-longconn" # ws-longconn | webhook
        getter credentials : Hash(String, String) = {} of String => String

        def required_credential_groups : Array(Array(String))
          [["app_id"], ["app_secret"]]
        end

        protected def credential_present?(name : String) : Bool
          plain_or_ref_present?(@credentials, name)
        end
      end

      # Telegram（M3-WP7 扩展点定稿，m8 提案 §4.1/§4.3）：bot_token 必填（缺键 YAML
      # 解析即报）、api_base_url 可选（自建 Bot API server，缺省官方 api.telegram.org）、
      # token_ref 为 keyring 指针（按 (channel_type, account_id) 命名空间存取）。
      # 适配器接线属 M8.1-WP3；接入前配置可校验、发送时 Registry 查无适配器 fail-loud。
      # Telegram（M10.2-WP6 #880，weixin-qqbot-telegram-channel-onboarding.md §3）：
      # 凭据三形态——credential_refs（新写唯一口径）> credentials（明文兼容）>
      # 旧 bot_token 直接字段（deprecated，只读不写）；token_ref 仅 deprecated
      # 兼容，不猜映射。bot_username 是可选非秘密身份字段。
      class TelegramAccount < AccountBase
        getter bot_token : String = ""
        getter credentials : Hash(String, String) = {} of String => String
        getter api_base_url : String?

        getter token_ref : String?

        getter bot_username : String = ""

        # bot_token 三形态任一即齐备（Loader 校验、gateway 装配 skip 与 enable
        # 校验共用 required_credential_groups 单源）。
        def required_credential_groups : Array(Array(String))
          [["bot_token"]]
        end

        protected def credential_present?(name : String) : Bool
          return true if plain_or_ref_present?(credentials, name)
          name == "bot_token" && !bot_token.strip.empty?
        end

        # dual-read 真值（装配期）：resolve_channel_credentials 已把
        # credential_refs.bot_token 解析进 credentials；优先明文字典，回退旧
        # 直接字段。token_ref 不参与（deprecated，不猜映射）。
        def effective_bot_token : String?
          credentials["bot_token"]?.try(&.strip.presence) || bot_token.strip.presence
        end
      end

      # Telegram manager bot（M10.2-WP6 #880，契约 §3/§6.5）：自托管 manager 的
      # 配置对象——token_ref 指针与 owner_user_id（/start 配对得到）。只进配置
      # 与校验，不进 Registry/Binding（WP7 才有独立 listener）。
      class TelegramManagerBot
        include YAML::Serializable
        getter token_ref : String = ""
        getter owner_user_id : Int64?
      end

      # 微信（M10.2-WP3 #877，weixin-qqbot-telegram-channel-onboarding.md §3）：
      # iLink 扫码绑定——`bot_type` 固定 3（平台枚举）；`bot_id` 是非秘密身份
      # 字段（ilink_bot_id，形如 ...@im.bot，同渠道至多一账号）；`api_base_url`
      # 只接受 WEIXIN_ALLOWED_API_HOSTS 内的固定 HTTPS 主机（缺省官方）；
      # `bot_token` 是必需秘密，走 credential_refs（Loader 强制）。
      class WeixinAccount < AccountBase
        getter bot_type : Int32 = 3
        getter bot_id : String = ""
        getter api_base_url : String = WEIXIN_DEFAULT_API_BASE
      end

      # QQ 港道（M10.2-WP5 #879，weixin-qqbot-telegram-channel-onboarding.md §3/§6.3）：
      # 手工 AppID/AppSecret WebSocket Gateway——app_id/app_secret 为必需凭据走
      # credential_refs（Loader 强制）；同一 app_id 只允许一个账号（避免多连接互踢）；
      # api_base_url 仅供测试反代（白名单 QQBOT_ALLOWED_API_HOSTS，真机确认后收敛）。
      class QqbotAccount < AccountBase
        getter app_id : String = ""
        getter api_base_url : String = ::Sebas::Platform::Config::QQBOT_DEFAULT_API_BASE
      end

      # 钉钉（M10.3-WP1 #887，dingtalk-channel-onboarding.md §5）：凭据键集
      # {client_id, client_secret} 与 lark 同形，只经 credential_refs 指向 vault。
      # 仅 Stream（无 receive/mode 字段）；同 client_id 只允许一个账号，因此
      # client_id 另以非秘密身份字段落账号（真实值仍同时进 vault 供装配使用）。
      class DingtalkAccount < AccountBase
        getter client_id : String = ""

        def required_credential_groups : Array(Array(String))
          [["client_id"], ["client_secret"]]
        end

        # 凭据只接受 credential_refs（Loader 在 validate_dingtalk_account 强制
        # 两键齐全）；此处与 AccountBase#credentials_complete? 共用同一判定。
        protected def credential_present?(name : String) : Bool
          raw = @credential_refs[name]?
          !raw.nil? && !raw.strip.empty?
        end
      end

      # Slack（M8.1-WP1 扩展点定稿 #235，m8 提案 §4.1/§5.7）：双 token 命名凭据集——
      # `app_token`（Socket Mode）与 `bot_token`（Web API）都放 `credentials` /
      # `credential_refs` 字典，不设单 token 字段（单 token 假设会顶破双 token 形态）。
      # 两键都必填：缺 `bot_token` 或 `app_token` 由 loader 拒绝；命名凭据集使
      # keyring 按 (channel_type, account_id, name) 存取（Vault#get 三参）。
      # 适配器接线属 M8.1-WP5；接入前配置可校验、发送时 Registry 查无适配器 fail-loud。
      class SlackAccount < AccountBase
        getter credentials : Hash(String, String) = {} of String => String
        # 出站/建连 API base（M8.1-WP5 #141，与 Telegram/企微同范式）：
        # 缺省官方 slack.com/api；自建反代或测试 mock 时显式配置。
        getter api_base_url : String?

        def required_credential_groups : Array(Array(String))
          [["app_token"], ["bot_token"]]
        end

        protected def credential_present?(name : String) : Bool
          plain_or_ref_present?(@credentials, name)
        end
      end

      # TUI 本地渠道（M6.5-WP4 #267）：无凭据、无网络连接；account id 惯例为
      # `local`（提案 §2「account_id 固定 local」）。在配置里声明账号的唯一
      # 作用是让 binding 的 account 段通过校验——收发都在管理面 IPC 上。
      class TuiAccount < AccountBase
      end

      # provider 层配置（#214）：密钥/base_url/protocol 归厂商命名空间；
      # api_key 明文仅过渡，Gateway#migrate_secrets 迁 vault 后经 setter 抹除
      # （同 AgentConfig 纪律，配置树不留明文凭据）
      class ProviderConfig
        include YAML::Serializable
        getter api_key : String?
        setter api_key : String?
        getter base_url : String?                      # 缺省回退规格表（Providers::SPEC_TABLE）
        getter protocol : String = "openai-compatible" # openai-compatible | anthropic
        # 显式放行远程明文 HTTP（CWE-319 例外）：默认 false；环回 http 无需此开关。
        # 仅用于局域网/自建 relay 等无法提供 TLS 的端点，装配时 WARN 提示密钥明文风险。
        # 方法名 allow_insecure_http?（Boolean getter 命名约定）。
        getter? allow_insecure_http : Bool = false
        # 手动模型条目（models.add / models.remove 写入面，M9.5 扩展）：extra 与
        # 远端拉取清单合并展示（去重），hidden 把远端/extra 条目从清单隐藏。
        # 随 config 文件落盘，热更新经 reload_from_content 生效。
        getter extra_models : Array(String) = [] of String
        getter hidden_models : Array(String) = [] of String
      end

      class AgentConfig
        include YAML::Serializable
        getter model : String
        # 引用 providers.<name>（#214）：显式厂商层，设值后 model 即裸模型名
        # 直传（不再从 `<provider>/` 前缀推断厂商；openrouter 等自带斜杠的
        # 模型 ID 因此不受影响）
        getter provider : String?
        getter provider_ref : String? # 兼容字段（#214 前旧写法），provider 缺省时才生效
        # 有序备用模型；省略 provider 的条目继承主 provider，也可写跨 provider 引用。
        getter fallbacks : Array(ModelRefConfig) = [] of ModelRefConfig
        getter retry : RetryConfig = RetryConfig.new
        getter persona_file : String?
        # 管理面展示名（M7.3-WP1 #429，提案 tui-agent-view.md §4.3）：纯展示元数据，
        # 不参与路由/会话键；agents.create / agents.update 可写，缺省为空（TUI
        # 回退显示 agent id）。
        getter display_name : String?
        # 展示元数据 avatar（M9.1-WP3 #679，提案 web-agent-console.md §6）：
        # 单值、可省；形态判定与校验在 Config::Avatar 单点，此处只存原文。
        getter avatar : String?
        getter api_key : String? # 遗留过渡（#214：新配置用 providers.<p>.api_key）；运行期即时抹除（迁 vault），见 Gateway#migrate_secrets
        # 迁移抹除入口（M4.2-WP4）：Gateway#migrate_secrets 把明文写入 vault
        # 后经此置 nil——配置树不留明文凭据（Q6 裁断：不留 M4.4）。
        setter api_key : String?
        getter memory : MemoryConfig?
        # 身份块定向覆盖（M11.8-WP1 #1215）：nil = 全继承顶层 identity.inject。
        getter identity : IdentityConfig?
        # 上下文管理扩展点定向覆盖（M12.7-WP1 #1154）：nil/未写字段沿继承链回退。
        getter context : ContextConfig?
        getter tools : ToolsConfig?
        # skills 引用（M4.4-WP1 双轨统一前置）：SKILL.md 名称列表（skills/
        # 目录发现机制消费；nil = 不限定，继承全局 skills 目录全量注入）
        getter skills : Array(String)?
        # 会话输入调度定向覆盖（session-input-scheduling.md §3.1；nil = 全继承 gateway.session）
        getter session : SessionPolicyConfig?
        # 管理面筛选/聚合元数据（M4x-WP1，#147）：category 单值可空、tags 多值
        # 缺省空数组；格式校验见 Loader#validate_agents（热更新先验后换复用同一校验）
        getter category : String?
        getter tags : Array(String) = [] of String
        # 话题段压缩定向覆盖（M4x-TopicSeg-WP2 #540，契约 §7.1/§7.2）：nil = 全继承
        # gateway.compaction
        getter compaction : CompactionConfig?
      end

      class ModelRefConfig
        include YAML::Serializable
        getter model : String
        getter provider : String?
      end

      class RetryConfig
        include YAML::Serializable
        getter max_attempts : Int32 = 3
        getter initial_delay_ms : Int32 = 1000
        getter max_delay_ms : Int32 = 8000

        def initialize(@max_attempts = 3, @initial_delay_ms = 1000, @max_delay_ms = 8000)
        end
      end

      # 记忆相关配置（M11.3-WP1 #956，契约 agent-memory-layers.md §4.7）：
      # agents.<id>.memory 与 gateway.memory 同构；字段可空，逐字段继承由
      # Agents::Memory::Settings.resolve 单点解析。window 为既有字段
      # （turn 历史尾部条数，默认 50），语义不变。
      class MemoryConfig
        include YAML::Serializable
        getter window : Int32 = 50
        getter inject : MemoryInjectConfig?
        getter consolidate : MemoryConsolidateConfig?
        getter history : MemoryHistoryConfig?

        def initialize(@window = 50, @inject = nil, @consolidate = nil, @history = nil)
        end
      end

      class MemoryInjectConfig
        include YAML::Serializable
        getter enabled : Bool?
        getter soul : Int32?
        getter memory : Int32?
        getter user : Int32?

        def initialize(@enabled = nil, @soul = nil, @memory = nil, @user = nil)
        end
      end

      class MemoryConsolidateConfig
        include YAML::Serializable
        getter enabled : Bool?
        getter window : Int32?
        getter idle_after : String?

        def initialize(@enabled = nil, @window = nil, @idle_after = nil)
        end
      end

      class MemoryHistoryConfig
        include YAML::Serializable
        getter max_lines : Int32?
        getter entry_chars : Int32?

        def initialize(@max_lines = nil, @entry_chars = nil)
        end
      end

      # 身份块配置（M11.8-WP1 #1215，契约 agent-identity-prompt.md §5.1）：
      # 顶层 identity 与 agents.<id>.identity 同构；字段可空，逐字段继承由
      # Agents::Identity::Settings.resolve 单点解析。未知键与非法类型由
      # Loader 原始 YAML 校验 / AMF mapper 在装载期拒绝。
      class IdentityConfig
        include YAML::Serializable
        getter inject : IdentityInjectConfig?

        def initialize(@inject = nil)
        end
      end

      class IdentityInjectConfig
        include YAML::Serializable
        getter enabled : Bool?
        # YAML 1.1 把未加引号的 off 解析为 Bool false；原始值保留，由 time
        # 统一归一成闭集字符串（false → "off"，true 在 Loader/AMF 拒绝）。
        @[YAML::Field(key: "time")]
        getter raw_time : (String | Bool)?

        def initialize(@enabled = nil, @raw_time = nil)
        end

        def time : String?
          raw = @raw_time
          return "off" if raw == false
          raw if raw.is_a?(String)
        end
      end

      # 上下文管理扩展点配置（M12.7-WP1 #1154，契约 §5.1）：
      # builder/compactor = builtin | plugin:<id>；on_error = fail_closed | builtin；
      # budget_tokens = 0（沿用现有窗口，不设显式上限）或正数宿主 token 上限。
      # 逐字段继承：内置默认 → 顶层 context → agents.<id>.context；非法值、未知/
      # 未启用/未声明 provides/能力未批准/冲突选择由 Loader 装载期拒绝并保留旧配置。
      class ContextConfig
        include YAML::Serializable
        getter builder : String?
        getter compactor : String?
        getter on_error : String?
        getter budget_tokens : Int32?

        def initialize(@builder : String? = nil, @compactor : String? = nil,
                       @on_error : String? = nil, @budget_tokens : Int32? = nil)
        end
      end

      # 闲置封口与话题段配置（M4x-TopicSeg-WP2 #540，契约 §7.1/§7.2）：
      # 继承链 = 内置默认 → gateway.compaction.*（全局）→ agents.<id>.compaction.*（定向覆盖）。
      # idle_after 为时长串（30m/2h/90s，解析见 Config::Duration.parse）；min_tokens 按
      # 段原文 token 启发式标定（首版起点，实测后校准）；prefix_segments 供 turn 前缀
      # 取最近 N 段摘要（WP3 #541 的接线点）。
      class CompactionIdleConfig
        include YAML::Serializable
        # 字段可空：未写的字段沿继承链回退（内置默认 → gateway → agent），
        # 语义见 Compaction::Settings.resolve
        getter enabled : Bool?
        getter idle_after : String?
        getter min_tokens : Int32?

        def initialize(@enabled = nil, @idle_after = nil, @min_tokens = nil)
        end
      end

      class CompactionConfig
        include YAML::Serializable
        getter idle : CompactionIdleConfig?
        getter prefix_segments : Int32?
        # 动态封口阈值（M11.6-WP1 #980，契约 compaction-token-trigger.md §4.6）。
        # 字段可空，逐字段继承由 Compaction::Settings.resolve 处理。
        getter token : CompactionTokenConfig?

        def initialize(@idle = nil, @prefix_segments = nil, @token = nil)
        end
      end

      # 动态封口 token 配置（M11.6-WP1 #980）：
      # gateway.compaction.token 与 agents.<id>.compaction.token 共用；
      # 内置默认 → gateway → models.<agent.model> → agent 逐字段解析。
      class CompactionTokenConfig
        include YAML::Serializable
        getter enabled : Bool?
        # 允许 YAML 整数写法（如 ratio: 1 / ratio: 0），由 loader 校验拒绝；
        # 若只声明 Float64，YAML 反序列化会先报 ConfigError 而非 ValidationError。
        getter ratio : (Float64 | Int64)?
        getter context_window : Int32?
        getter threshold_tokens : Int32?
        getter models : Hash(String, CompactionTokenModelConfig)?

        def initialize(@enabled = nil, @ratio : (Float64 | Int64)? = nil, @context_window = nil,
                       @threshold_tokens = nil, @models = nil)
        end
      end

      class CompactionTokenModelConfig
        include YAML::Serializable
        getter context_window : Int32?
        getter threshold_tokens : Int32?

        def initialize(@context_window = nil, @threshold_tokens = nil)
        end
      end

      class ToolsConfig
        include YAML::Serializable
        getter allow : Array(String) = ["*"]
      end

      class BindingConfig
        include YAML::Serializable
        getter channel : String
        getter account : String? # 省略仅匹配该渠道默认账号（§3.2）
        getter peer : String?
        getter agent : String
      end

      # MCP 服务端挂载（M8.3-WP5 收尾，Proposal mcp-protocol-support §6/§9.1）：
      # 只定义 gateway 侧 `/mcp` 的开关、路径、鉴权与暴露清单；缺省关闭。
      # 鉴权令牌只存 vault 引用（token_ref），明文永不进配置。
      class McpConfig
        include YAML::Serializable
        getter server : McpServerConfig = McpServerConfig.new
        # M12-WP1 #1016：Client 侧多 server 配置；缺省 {} = 没有 Client 接入。
        getter servers : Hash(String, McpClientServerConfig) = {} of String => McpClientServerConfig

        def initialize
        end
      end

      # M12-WP1 #1016（契约 mcp-client-wiring.md §4）：mcp.servers.<server_id>。
      # 共同字段 + stdio / streamable-http 专属字段；字段闭集、类型与语义由
      # Loader.validate_mcp_client_raw / validate_mcp_client 校验（静态检查，
      # 不访问网络）。配置快照不可变，Manager 不回读 YAML。
      class McpClientServerConfig
        include YAML::Serializable
        getter? enabled : Bool = true
        getter transport : String = ""
        # stdio（argv 不经 shell）
        getter command : String?
        getter args : Array(String) = [] of String
        property cwd : String?
        getter env : Hash(String, String) = {} of String => String
        # streamable-http
        getter url : String?
        getter auth : McpClientAuthConfig?
        # 共同预算与策略
        getter timeout_ms : Int64 = 30_000_i64
        getter idle_timeout_ms : Int64 = 300_000_i64
        getter max_concurrent_calls : Int64 = 4_i64
        getter max_response_bytes : Int64 = 262_144_i64
        getter tool_policy : String = "default-deny"

        def initialize
        end
      end

      class McpClientAuthConfig
        include YAML::Serializable
        getter mode : String = "oauth"
        getter client_id : String?
        getter scopes : Array(String) = [] of String
        getter token_ref : String?

        def initialize
        end
      end

      class McpServerConfig
        include YAML::Serializable
        getter? enabled : Bool = false
        # 首版只支持 streamable-http（stdio 由 `sebas mcp serve` 独立进程承载）
        getter transport : String = "streamable-http"
        getter http_path : String = "/mcp"
        getter auth : McpServerAuthConfig = McpServerAuthConfig.new
        getter expose : McpServerExposeConfig = McpServerExposeConfig.new

        def initialize
        end
      end

      class McpServerAuthConfig
        include YAML::Serializable
        getter mode : String = "token"
        # vault 引用；enabled 时必须声明
        getter token_ref : String?

        def initialize
        end
      end

      class McpServerExposeConfig
        include YAML::Serializable
        # 工具/资源/提示词白名单；空 = 不暴露对应类别（fail-closed）
        getter tools : Array(String) = [] of String
        getter resources : Array(String) = [] of String
        getter prompts : Array(String) = [] of String

        def initialize
        end
      end

      # 聊天内命令面（M8.6-WP3 #655，Proposal chat-slash-commands §6）：
      # enabled = 总开关，false 时全部命令按普通聊天文本处理；elevated_allow_from
      # 是提升命令（/approve、/deny）白名单，空 = 全拒（fail-closed）。条目文法
      # `channel:account:peer`，三段各允许 `*`，匹配复用 routing 的 most-specific 口径。
      class CommandsConfig
        include YAML::Serializable
        getter? enabled : Bool = true
        getter elevated_allow_from : Array(String) = [] of String

        def initialize(@enabled = true, @elevated_allow_from = [] of String)
        end
      end

      class GatewayConfig
        include YAML::Serializable
        getter http : HttpConfig?
        getter ipc : IpcConfig = IpcConfig.new
        # 聊天内命令配置（#655）：缺省 enabled=true、白名单空（提升命令全拒）
        getter commands : CommandsConfig = CommandsConfig.new

        # data_dir 省略（nil）= 解析期取 <home>/data（M5.0-WP3 sebas-home.md §2.2）；
        # 显式值保持原样（相对值由消费方相对实际配置文件目录解析），不向配置树
        # 注入机器相关绝对路径——热更新仍比较配置本身的语义
        getter data_dir : String?
        # 会话输入调度系统级默认（session-input-scheduling.md §3.1；作用于所有支持对话调度的 agent）
        getter session : SessionPolicyConfig?
        # 话题段压缩系统级默认（M4x-TopicSeg-WP2 #540，契约 §7.1）：nil = 仅内置默认
        getter compaction : CompactionConfig?
        # 记忆配置系统级默认（M11.3-WP1 #956，契约 §4.7）：nil = 仅内置默认
        getter memory : MemoryConfig?
        # agent 间协作（design.md §8.1）：max_hops = 一轮交换内 agent-to-agent 传递上限
        getter collaboration : CollaborationConfig = CollaborationConfig.new

        def initialize(@http = nil, @ipc = IpcConfig.new, @data_dir = nil, @session = nil,
                       @collaboration = CollaborationConfig.new, @compaction = nil,
                       @commands = CommandsConfig.new, @memory = nil)
        end
      end

      # 插件面（M3-WP4，#16；design.md §12）：dir 缺省 = 插件面关闭（不扫描
      # 不注册）；interpreter 缺省取 PATH 上的 mruby。目录直扫为开发/源码
      # 布局，包格式与版本指针归 M3-WP6。
      class PluginsConfig
        include YAML::Serializable
        getter dir : String?
        getter interpreter : String?
        getter interpreter_args : Array(String)?
        # OS 资源约束（M3-WP5，#17 §12.4 ②）：可省（nil = 不设限，行为同
        # WP4）；配置即传给 Runner 生产装配（POSIX ulimit 包装 / Windows
        # Job 内存上限），非法值 fail-closed 拒绝启动
        getter memory_mb : Int64?
        getter cpu_seconds : Int32?

        def initialize(@dir = nil, @interpreter = nil, @interpreter_args = nil,
                       @memory_mb = nil, @cpu_seconds = nil)
        end
      end

      # agent 间协作参数（#185 WP1 接线）：默认 4 与 design.md §8.1 防环上限一致
      class CollaborationConfig
        include YAML::Serializable
        getter max_hops : Int64 = 4_i64

        def initialize(@max_hops = 4_i64)
        end
      end

      class HttpConfig
        include YAML::Serializable
        getter bind : String = "127.0.0.1"
        getter port : Int32 = 18790
        getter auth : String = "token" # token | password | tailscale（§9.1 子集）
        # HTTP 管理面 Bearer token：可写字面量或 `${SEBAS_HTTP_TOKEN}`；nil = 回退环境变量
        getter token : String?

        def initialize(@bind : String = "127.0.0.1", @port : Int32 = 18790,
                       @auth : String = "token", @token : String? = nil)
        end
      end

      class IpcConfig
        include YAML::Serializable
        getter mode : String = "auto" # auto | unix | tcp | off
        getter path : String?
        getter host : String = "127.0.0.1"
        getter port : Int32 = 18791

        def initialize(@mode = "auto", @path = nil, @host = "127.0.0.1", @port = 18791)
        end
      end
    end
  end
end
