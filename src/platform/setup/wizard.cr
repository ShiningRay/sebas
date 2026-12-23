require "path"
require "../config/schema"
require "../keys/vault"
require "../../routing/binding"
require "../onboarding/flow"
require "../onboarding/landing"
require "../onboarding/qqbot"
require "../onboarding/feishu"
require "../onboarding/wecom"
require "../onboarding/weixin"
require "./answers"
require "./ui"

# Detect → Provider → Model → Agent → Channel → Binding → Review 的行式向导
# （M4x-Setup-WP2，#558；proposal §3）。
#
# 三条硬约束：
# - 秘密只经 `Ui#ask_secret` 读到内存里的 `Secret`，不进草稿、不进摘要；
# - 取消与 EOF 一律返回 nil，调用方据此不写任何正式文件（proposal §2/§6）；
# - 问答只依赖 `Ui`，平台差异不在这里出现。
class Sebas::Platform::Setup::Wizard
  record ProviderChoice, id : String, base_url : String?, protocol : String, model : String

  # 内置厂商的默认端点与建议模型：模型一律可改，不硬编码成不可更换项（§3.3）。
  PROVIDERS = [
    ProviderChoice.new("deepseek", "https://api.deepseek.com", "openai-compatible", "deepseek-chat"),
    ProviderChoice.new("openai", "https://api.openai.com/v1", "openai-compatible", "gpt-4o-mini"),
    ProviderChoice.new("openrouter", "https://openrouter.ai/api/v1", "openai-compatible", "openrouter/auto"),
    ProviderChoice.new("anthropic", "https://api.anthropic.com", "anthropic", "claude-3-5-sonnet-20241022"),
    ProviderChoice.new("custom", nil, "openai-compatible", ""),
  ]

  PROVIDER_LABELS = PROVIDERS.map do |choice|
    endpoint = choice.base_url || "自定义端点（需填 ID 与 base_url）"
    "#{choice.id.ljust(12)}#{endpoint}"
  end

  ID_PATTERN = /\A[a-z0-9][a-z0-9_-]{0,63}\z/

  getter config_path : Path
  getter data_dir : Path
  # 扫码创建且已授权的账号：配置提交成功后由 CLI 逐条落地（#823）。
  getter qr_landings : Array(::Sebas::Platform::Onboarding::LandingRequest)

  QR_CHANNELS = {"wecom", "lark", "qqbot"}

  @provider_id = "deepseek"
  @protocol = "openai-compatible"
  @base_url : String? = "https://api.deepseek.com"
  @model = "deepseek-chat"
  @agent_id = "main"
  @display_name : String? = nil
  @channel = "tui"
  @peer = "*"
  @credential : Secret? = nil
  # manager bot 一次性配置（M10.2-WP8 #882）：秘密只进 vault。
  @telegram_manager : ::Sebas::Platform::Setup::TelegramManagerAnswers? = nil
  @vault : ::Sebas::Platform::Keys::EncryptedFileVault?
  # 渠道账号（#560）：秘密留在内存，只随答案进事务写 vault。
  @channel_accounts = [] of ChannelAccount
  @qr_landings = [] of ::Sebas::Platform::Onboarding::LandingRequest

  def initialize(@ui : Ui, @config_path : Path, @data_dir : Path,
                 @existing : ::Sebas::Platform::Config::Config? = nil,
                 @existing_error : String? = nil,
                 @vault : ::Sebas::Platform::Keys::EncryptedFileVault? = nil,
                 @qr_provider_factory : Proc(String, ::Sebas::Platform::Onboarding::Provider)? = nil)
  end

  # 返回完整答案；取消或 EOF 返回 nil。
  def run : Answers?
    return unless detect

    step = 0
    loop do
      case ask_step(step)
      when :cancel
        @ui.puts "已取消：未写入任何正式文件。"
        return
      when :back
        step = Math.max(step - 1, 0)
      when :edit
        step = 0
      when :commit
        return answers
      else
        step += 1
      end
    end
  end

  # 状态机的一步：把六个提问方法的分派与循环控制分开，
  # 让 `run` 只承担「退/取消/前进」三种转移。
  private def ask_step(step : Int32) : Symbol
    case step
    when 0 then ask_provider
    when 1 then ask_model
    when 2 then ask_agent
    when 3 then ask_channel
    when 4 then ask_channel_accounts
    when 5 then ask_binding
    else        ask_review
    end
  end

  # 现有配置的脱敏摘要与三条出路（§3.1）。无效配置不自动修复。
  private def detect : Bool
    if message = @existing_error
      @ui.puts "现有配置无法加载（不会自动修复，也不会覆盖）："
      message.each_line { |line| @ui.puts "  #{line}" }
      @ui.puts
      @ui.puts "只能另选路径（sebas setup --config <其它路径>）或退出。"
      return false
    end

    config = @existing
    if config.nil?
      @ui.puts "未发现现有配置，将在 #{@config_path} 新建。"
      return true
    end

    prefill(config)
    @ui.puts "发现现有配置：#{@config_path}"
    @ui.puts "  Providers  #{config.providers.keys.join(", ")}"
    agents = config.agents.map { |id, agent| "#{id}(#{agent.model})" }
    @ui.puts "  Agents     #{agents.join(", ")}"
    @ui.puts "  Bindings   #{config.bindings.size}"
    @ui.puts "以上仅为脱敏摘要；秘密不出现在摘要、日志或草稿中。"
    choice = ask_index("如何处理现有配置？", ["复用并补充（默认）", "覆盖重建", "退出"], 0)
    case choice
    when :cancel then false
    when 1
      reset_defaults
      true
    when 2
      false
    else
      true
    end
  end

  private def prefill(config : ::Sebas::Platform::Config::Config) : Nil
    if pair = config.providers.first?
      @provider_id = pair[0]
      @protocol = pair[1].protocol
      @base_url = pair[1].base_url
    end
    if pair = config.agents.first?
      @agent_id = pair[0]
      @model = pair[1].model
      @display_name = pair[1].display_name
    end
    if binding = config.bindings.find { |item| item.channel == "tui" }
      @channel = "tui"
      @peer = binding.peer || "*"
      @agent_id = binding.agent
    end
  end

  private def reset_defaults : Nil
    choice = PROVIDERS.first
    @provider_id = choice.id
    @protocol = choice.protocol
    @base_url = choice.base_url
    @model = choice.model
    @agent_id = "main"
    @display_name = nil
    @channel = "tui"
    @peer = "*"
    @credential = nil
    @channel_accounts = [] of ChannelAccount
    @qr_landings = [] of ::Sebas::Platform::Onboarding::LandingRequest
  end

  private def ask_provider : Symbol
    @ui.section("Provider")
    index = ask_index("选择厂商（自定义用最后一项）", PROVIDER_LABELS, provider_index)
    return index if index.is_a?(Symbol)

    choice = PROVIDERS[index]
    @provider_id = choice.id
    @protocol = choice.protocol
    @base_url = choice.base_url
    @model = choice.model if @model.empty?

    if choice.id == "custom"
      result = ask_custom_endpoint
      return result unless result == :ok
    end

    ask_credential
  end

  private def provider_index : Int32
    PROVIDERS.index { |choice| choice.id == @provider_id } || 0
  end

  private def ask_custom_endpoint : Symbol
    id = ask_identifier("provider ID（小写字母/数字/连字符）", @provider_id)
    return id if id.is_a?(Symbol)

    @provider_id = id
    raw = @ui.ask("base_url", default: @base_url)
    return :cancel if raw.nil?
    if raw.empty?
      @ui.puts "  自定义端点必须提供 base_url。"
      return ask_custom_endpoint
    end
    @base_url = raw

    choice = ask_index("protocol", ::Sebas::Platform::Setup::Answers::PROTOCOLS, 0)
    return choice if choice.is_a?(Symbol)

    @protocol = ::Sebas::Platform::Setup::Answers::PROTOCOLS[choice]
    :ok
  end

  # 凭据：既有 vault 条目可复用；新输入走不回显；也可显式跳过（标未实测）。
  private def ask_credential : Symbol
    existing = @vault.try(&.get("provider", @provider_id, "api_key"))
    options = ["输入新的 API key（不回显）"]
    options << "使用已保存的凭据（provider/#{@provider_id}/api_key，不可查看）" if existing
    options << "跳过（保存配置但不含凭据，本次标记未实测）"

    index = ask_index("API key 来源", options, 0)
    return index if index.is_a?(Symbol)

    if index.zero?
      key = @ui.ask_secret("API key")
      return :cancel if key.nil?
      if key.empty?
        @ui.puts "  未输入内容，凭据跳过。"
        @credential = nil
      else
        @credential = Secret.new(key)
      end
    elsif index == 1 && existing
      @credential = Secret.new(existing)
      @ui.puts "  将复用已保存的凭据（不读取、不打印）。"
    else
      @credential = nil
      @ui.puts "  已跳过凭据：配置可加载，但调用模型会失败，摘要标记为未实测。"
    end
    :ok
  end

  private def ask_model : Symbol
    @ui.section("Model")
    raw = @ui.ask("model ID", default: @model.empty? ? nil : @model)
    return :cancel if raw.nil?
    if symbol = token(raw)
      return symbol
    end

    if raw.empty?
      @ui.puts "  model 不能为空。"
      return ask_model
    end
    if raw.each_char.any? { |char| char.ord < 0x20 }
      @ui.puts "  model 不能包含控制字符。"
      return ask_model
    end
    @model = raw
    :ok
  end

  private def ask_agent : Symbol
    @ui.section("Agent")
    id = ask_identifier("agent ID", @agent_id)
    return id if id.is_a?(Symbol)
    @agent_id = id

    name = @ui.ask("显示名（可留空）", default: @display_name)
    return :cancel if name.nil?
    @display_name = name.empty? ? nil : name
    :ok
  end

  private def ask_channel : Symbol
    @ui.section("Channel")
    options = [
      "本地终端 TUI（无需外部账号，默认）",
      "跳过渠道（只生成 provider + agent，不宣称可以对话）",
    ]
    index = ask_index("首个对话渠道", options, @channel == "tui" ? 0 : 1)
    return index if index.is_a?(Symbol)

    @channel = index.zero? ? "tui" : "skip"
    :ok
  end

  # 外部渠道账号（#560 §5.8）：可加多个，每个账号只问非秘密字段 + 一个秘密；
  # 秘密不回显、不落 YAML，提交时写进 vault 并只留 `keyring:` 引用。
  private def ask_channel_accounts : Symbol
    @ui.section("外部渠道账号")
    @ui.puts "可为企业微信 / 飞书 / 邮箱各建账号；秘密写入 vault，配置里只留引用。"
    loop do
      choice = ask_index("添加账号？", ["不再添加"] + CHANNEL_KINDS.map { |kind| CHANNEL_LABELS[kind] }, 0)
      return choice if choice.is_a?(Symbol)
      return :ok if choice.zero?

      outcome = add_channel_account(CHANNEL_KINDS[choice - 1])
      return outcome if outcome.is_a?(Symbol)
    end
  end

  private def add_channel_account(channel : String) : Symbol?
    if channel == "dingtalk"
      @ui.puts "  钉钉渠道接入手册："
      @ui.puts "    - 手工路径：在钉钉开放平台创建应用，获取应用凭据"
      @ui.puts "      以 credential_refs 指针绑定到 vault（下一步）。"
      @ui.puts "    - Stream 长连接路径（可选）：gateway 启动后自动 connections/open 建连；"
      @ui.puts "      落地后经 onboarding 命令生成配对码绑定单聊 allowlist 本人。"
    end
    if channel == "qqbot"
      # #1124：QQ 扫码是绑定已有机器人（回传 AppID/AppSecret），不是在平台侧新建。
      @ui.puts "  QQ 渠道接入手册："
      @ui.puts "    1. 扫码绑定：下方选「扫码绑定已有机器人」，用手机 QQ 扫码确认即可取回 AppID/AppSecret；"
      @ui.puts "    2. 手工路径：先在 QQ 开放平台（https://q.qq.com）网页创建机器人拿到 AppID 与 AppSecret；"
      @ui.puts "       再回来选「手工填写凭据」（手工 YAML 需同时在账号顶层写 app_id 字段）。"
    end
    if channel == "telegram"
      # M10.2-WP8 #882（Q12=A）：Managed Bots 扫码要求 gateway 运行（listener
      # 在 gateway 进程 claim）。setup 进程内起不了 listener——这里只做
      # manager bot 的一次性配置引导，扫码本体走 gateway onboarding IPC。
      @ui.puts "  Telegram 渠道接入手册："
      @ui.puts "    - 手工路径：用 @BotFather 创建 Bot，把 Bot 凭据以 credential_refs 指针绑定到 vault（下一步）。"
      @ui.puts "    - 托管创建路径（可选）：先配置 manager bot（@BotFather 开启 Bot Management Mode），"
      @ui.puts "      gateway 启动后经 `sebas accounts create --qr telegram/<account>`（onboarding IPC）扫 t.me/newbot 深链自动创建子 Bot。"
      method = ask_index("是否现在配置 manager bot（托管创建的一次性配置）？",
        ["跳过（可稍后手工补 channels.telegram.manager_bot）", "现在配置"], 0)
      return method if method.is_a?(Symbol)
      return configure_telegram_manager if method == 1
    end
    if QR_CHANNELS.includes?(channel)
      qr_label = channel == "qqbot" ? "扫码绑定已有机器人（推荐）" : "扫码创建（推荐）"
      method = ask_index("创建 #{CHANNEL_LABELS[channel]} 账号的方式",
        ["手工填写凭据", qr_label], 0)
      return method if method.is_a?(Symbol)
      return register_qr_account(channel) if method == 1
    end
    add_manual_account(channel)
  end

  private def register_qr_account(channel : String) : Symbol?
    landing = ask_qr_account(channel)
    return :cancel if landing == :cancel
    return :back if landing == :back
    return unless landing.is_a?(::Sebas::Platform::Onboarding::LandingRequest)

    @qr_landings.reject! do |item|
      item.channel == landing.channel && item.account_id == landing.account_id
    end
    @qr_landings << landing
    @ui.puts "  已登记扫码账号 #{landing.channel}/#{landing.account_id}（配置提交后写入凭据与配置）"
    nil
  end

  # manager bot 一次性配置（M10.2-WP8 #882）：token 经 vault 写入
  # telegram/__manager__/bot_token；owner_user_id 为 manager 的 Telegram
  # 数字 user id。配置进 setup 事务，与渠道账号同一落盘路径。
  private def configure_telegram_manager : Symbol?
    secret = @ui.ask_secret("manager bot token（输入不回显；写入 vault 的 telegram/__manager__/bot_token）")
    return :cancel if secret.nil?
    if secret.empty?
      @ui.puts "  已跳过 manager bot 配置（可稍后手工补 channels.telegram.manager_bot）。"
      return
    end
    owner_raw = @ui.ask("manager 归属的 Telegram user id（数字，配对 /start 的账号）", "")
    return :cancel if owner_raw.nil?
    owner = owner_raw.strip.to_i64?
    if owner.nil? || owner <= 0
      @ui.puts "  owner_user_id 必须是正整数，已跳过 manager bot 配置。"
      return
    end
    @telegram_manager = ::Sebas::Platform::Setup::TelegramManagerAnswers.new(
      owner, ::Sebas::Platform::Setup::Secret.new(secret))
    @ui.puts "  已登记 manager bot 配置（配置提交后写入 vault 与 channels.telegram.manager_bot）。"
    nil
  end

  private def add_manual_account(channel : String) : Symbol?
    account = ask_account(channel)
    return :cancel if account.nil?
    return :back if account == :back
    return unless account.is_a?(ChannelAccount)

    @channel_accounts.reject! { |item| item.channel == account.channel && item.id == account.id }
    @channel_accounts << account
    @ui.puts "  已添加 #{account.channel}/#{account.id}"
    nil
  end

  private def ask_account(channel : String) : ChannelAccount | Symbol?
    id = ask_identifier("账号 id（小写字母/数字/-/_)", "")
    return id if id.is_a?(Symbol)

    fields = {} of String => String
    CHANNEL_FIELDS[channel].each do |field|
      # 形态决定字段集（#818）：`mode` 排在最前，选定之后 aibot 形态就不再问
      # `callback_path`——那是 app-callback 独有的。
      next unless Sebas::Platform::Setup.required_fields(channel, fields).includes?(field)

      default = channel_field_default(channel, field)
      value = @ui.ask("#{field}#{default ? "（回车用 #{default}）" : ""}", default: default)
      return :cancel if value.nil?
      fields[field] = value unless value.empty?
    end
    account = ChannelAccount.new(channel, id, fields)
    # 凭据按形态取（#818）：wecom 的 app-callback 与 aibot-longconn 必填项不同，
    # 用渠道凭据全集问会把无关项也问一遍，还会漏掉 aibot_secret。
    account.required_credentials.each do |name|
      secret = @ui.ask_secret("#{name}（输入不回显；留空表示已在 vault 里）")
      return :cancel if secret.nil?
      next if secret.empty?

      account = account.with_credential(name, secret)
    end
    account
  rescue ex : AnswerError
    ex.problems.each { |problem| @ui.puts "  #{problem}" }
    nil
  end

  # 扫码创建分支：账号 id → 状态机驱动 Flow（渲染二维码/URL → 轮询到授权）
  # → 产出待落地草稿。扫码不直接写配置（外层 Setup 事务仍持有基线）。
  private def ask_qr_account(channel : String) : ::Sebas::Platform::Onboarding::LandingRequest | Symbol?
    id = ask_identifier("账号 id（小写字母/数字/-/_)", channel)
    return id if id.is_a?(Symbol)

    provider = qr_provider(channel)
    unless provider
      @ui.puts "  当前平台不支持扫码创建，请改用手工填写。"
      return
    end

    flow = ::Sebas::Platform::Onboarding::Flow.new(
      provider,
      ->(line : String) { @ui.puts(line) },
      interactive: true,
      session: ::Sebas::Platform::Onboarding::Session.new,
      # 二次验证码（M10.2-WP1 #875）：stdin 读取，EOF 交 Flow 按 failed 收会话。
      verify_reader: -> { @ui.ask("请输入平台下发的验证码") || "" },
    )
    result = begin
      flow.run
    rescue ex
      @ui.puts "  扫码创建失败：#{ex.message || ex.class.name}"
      return
    end
    unless result.status == ::Sebas::Platform::Onboarding::FlowStatus::Authorized
      @ui.puts "  扫码未完成（#{result.status.to_s.downcase}），未登记账号。"
      return
    end

    @ui.puts "  账号 #{channel}/#{id} 已授权；配置提交后写入凭据与配置。"
    ::Sebas::Platform::Onboarding::LandingRequest.new(
      channel: channel,
      account_id: id,
      platform: result.platform,
      credentials: result.credentials,
      creator: result.creator,
      agent_id: @agent_id,
      account_fields: result.account_fields,
    )
  end

  private def qr_provider(channel : String) : ::Sebas::Platform::Onboarding::Provider?
    if factory = @qr_provider_factory
      return factory.call(channel)
    end
    case channel
    when "lark"   then ::Sebas::Platform::Onboarding::Feishu::Provider.new
    when "wecom"  then ::Sebas::Platform::Onboarding::Wecom::Provider.new
    when "weixin" then ::Sebas::Platform::Onboarding::Weixin::Provider.new
    when "qqbot"  then ::Sebas::Platform::Onboarding::Qqbot::Provider.new
    end
  end

  # 字段默认值只有一处来源：`CHANNEL_DEFAULTS`（`channel_accounts.cr`）。
  # 这里不再自造同名默认值——#818 的 `lark.platform` = "feishu" vs "feishu.cn"
  # 就是这么漂出来的。
  private def channel_field_default(channel : String, field : String) : String?
    CHANNEL_DEFAULTS[{channel, field}]?
  end

  private def ask_binding : Symbol
    return :ok unless @channel == "tui"

    @ui.section("Binding")
    @ui.puts "本机所有 TUI peer 默认都路由到 #{@agent_id}；高级用户可改成只匹配某个 peer。"
    peer = @ui.ask("peer（* 表示本机全部 peer）", default: @peer)
    return :cancel if peer.nil?
    @peer = peer.empty? ? "*" : peer

    rule = ::Sebas::Routing::BindingRule.new("tui", "local", @peer, @agent_id)
    resolved = ::Sebas::Routing::Table.resolve([rule], "tui", "local", "operator", "local")
    if resolved
      @ui.puts "  预览：tui/local/operator -> #{resolved}"
    else
      @ui.puts "  警告：预览未命中，配置可能因绑定不合法被拒；请检查 peer 与 agent ID。"
    end
    :ok
  end

  private def ask_review : Symbol
    @ui.section("Review")
    built = answers
    return :back if built.nil?

    built.review_lines.each { |line| @ui.puts "  #{line}" }
    @qr_landings.each do |landing|
      @ui.puts "  扫码账号待落地：#{landing.channel}/#{landing.account_id} -> agent #{landing.agent_id}"
    end
    @ui.puts "  Checks     schema passed; provider request not run"
    @ui.puts
    index = ask_index("确认保存？", ["保存并写入", "重新填写", "取消"], 0)
    return index if index.is_a?(Symbol)

    case index
    when 0 then :commit
    when 1 then :edit
    else        :cancel
    end
  end

  # 构造并校验答案；校验失败把逐条问题打出来并返回 nil（让用户回上一步改）。
  private def answers : Answers?
    built = Answers.new(
      provider_id: @provider_id,
      model: @model,
      protocol: @protocol,
      base_url: @base_url,
      agent_id: @agent_id,
      agent_display_name: @display_name,
      data_dir: @data_dir.to_s,
      channel: @channel,
      peer: @peer,
      channels: @channel_accounts,
      telegram_manager: @telegram_manager,
    )
    if secret = @credential
      built = built.with_credential(secret.reveal)
    end
    built
  rescue ex : AnswerError
    ex.problems.each { |problem| @ui.puts "  #{problem}" }
    nil
  end

  # 编号选择：返回 0 基下标，或 `:back` / `:cancel` 控制词。
  private def ask_index(question : String, options : Array(String), default : Int32) : Int32 | Symbol
    options.each_with_index do |option, index|
      @ui.puts "  #{index == default ? ">" : " "} #{index + 1}. #{option}"
    end
    raw = @ui.ask(question, default: (default + 1).to_s)
    return :cancel if raw.nil?
    if symbol = token(raw)
      return symbol
    end

    if index = raw.to_i?
      return index - 1 if index >= 1 && index <= options.size
    end
    @ui.puts "  请输入 1–#{options.size}（:back 返回上一步，:cancel 取消）。"
    ask_index(question, options, default)
  end

  private def ask_identifier(question : String, default : String) : String | Symbol
    loop do
      raw = @ui.ask(question, default: default)
      return :cancel if raw.nil?
      if symbol = token(raw)
        return symbol
      end
      return raw if raw.matches?(ID_PATTERN)

      @ui.puts "  必须是小写字母/数字开头，只含小写字母、数字、连字符与下划线。"
    end
  end

  private def token(raw : String) : Symbol?
    case raw
    when Ui::BACK   then :back
    when Ui::CANCEL then :cancel
    when Ui::EDIT   then :edit
    end
  end
end
