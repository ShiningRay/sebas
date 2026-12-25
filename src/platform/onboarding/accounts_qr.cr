# `sebas accounts create --qr`（M8.8-WP4 #849；accounts-admin-write.md §7、
# channel-qr-onboarding.md §3.5/§8）。
#
# 入口只做编排，不写任何配置/凭据：扫码状态机复用 #817 的 `Flow`（设备码、
# 轮询、刷新全在内存），落地复用 #823 的 `Landing`（凭据形状校验 → 生成
# `credential_refs` → 先写 vault → 原子写配置 → 失败按引用回滚 → 探测 →
# 五态回执）——与 `sebas setup` 扫码分支共用同一套写入原语与校验，不存在
# 第二条配置写路径。setup 与本入口互斥：经 `Setup::Session` 的 data_dir 级
# 排他锁；gateway 侧改动由配置热更新自行接管。
#
# 钉钉 managed 与 Telegram Managed Bots 的扫码会话/监听器只存在于 gateway
# 进程（`OnboardingService`），`--qr dingtalk/<id>` / `--qr telegram/<id>`
# 分流到 `GatewayQr` 经 onboarding IPC 完成同一套状态机与 Landing；其余渠道
# 仍在本地进程内跑 `Flow`（见 `GatewayQr::GATEWAY_CHANNELS`）。
#
# 安全口径：回执、日志与终端输出不含 secret 与设备码；非 TTY / `--non-interactive`
# 不渲染二维码，只给 URL 并说明需人工完成扫码；授权未完成时不落任何盘。
require "path"
require "../config/loader"
require "../keys/keys"
require "../setup/session"
require "./feishu"
require "./flow"
require "./gateway_qr"
require "./landing"
require "./qqbot"
require "./wecom"
require "./weixin"

module Sebas
  module Platform
    module Onboarding
      module AccountsQr
        Log = ::Sebas::Log.for("cli.accounts.qr")

        USAGE = "accounts create --qr <channel>/<account_id> [--agent <agent_id>] [--non-interactive] [--yes]"

        SUPPORTED_CHANNELS = %w[lark wecom weixin qqbot telegram dingtalk]

        # --agent 缺省与 setup 的 Answers 一致（同为 "main"）；绑定仍是落地事务
        # 的一部分（Landing 契约不变），只是不再强制显式给出。配置缺该 agent 时
        # 由 Loader 校验拒绝（bindings[].agent references an undefined agent）。
        DEFAULT_AGENT_ID = "main"

        record Options, channel : String, account_id : String, agent_id : String,
          non_interactive : Bool, auto_confirm : Bool = false

        # 返回退出码：0 = 回执成功态（Accepted/Unverified/Duplicate），1 = 失败。
        # provider_factory / prober / clock / sleeper / gateway_client_factory 供
        # spec 注入替身，缺省走真实平台适配器、IPC 与网络探测。stdin 用于本地
        # Flow 的二次验证码读取（非交互不读）。
        def self.run(args : Array(String), data_dir : Path, config_path : Path?,
                     stdout : IO = STDOUT,
                     provider_factory : Proc(String, Provider?)? = nil,
                     prober : Prober? = nil,
                     keyring = ::Sebas::Platform::Keys.platform_keyring,
                     clock : Proc(Int64)? = nil,
                     sleeper : Proc(Time::Span, Nil)? = nil,
                     stdin : IO = STDIN,
                     gateway_client_factory : Proc(Path, GatewayQr::Client)? = nil) : Int32
          options = parse_options(args, stdout, default_agent_for(config_path))
          return 1 unless options

          if GatewayQr.handles?(options.channel)
            return GatewayQr.run(options.channel, options.account_id, options.agent_id,
              options.non_interactive, data_dir, stdout: stdout, stdin: stdin,
              client_factory: gateway_client_factory, sleeper: sleeper,
              auto_confirm: options.auto_confirm)
          end

          provider = resolve_provider(options.channel, provider_factory, stdout)
          return 1 unless provider

          # Flow 驱动扫码：非授权终态直接退出，未写任何盘（Flow 只持内存态）。
          reader = options.non_interactive ? nil : -> { stdin.gets || "" }
          flow = Flow.new(provider, ->(line : String) { stdout.puts(line) },
            interactive: !options.non_interactive,
            clock: clock || -> { Time.utc.to_unix },
            sleeper: sleeper || ->(span : Time::Span) { sleep span },
            verify_reader: reader)
          result = begin
            flow.run
          rescue ex
            stdout.puts "扫码创建失败：#{ex.message || ex.class.name}"
            return 1
          end
          unless result.status == FlowStatus::Authorized
            stdout.puts "扫码未完成（#{result.status.to_s.downcase}），未写任何配置。"
            return 1
          end

          land(options, result, data_dir, config_path, stdout, prober, keyring, stdin)
        end

        private def self.parse_options(args : Array(String), stdout : IO,
                                       default_agent : String = DEFAULT_AGENT_ID) : Options?
          target, agent, non_interactive, auto_confirm = parse_flags(args, stdout)
          return unless target
          parts = target.split('/', 2)
          if parts.size != 2 || parts[0].empty? || parts[1].empty?
            stdout.puts "usage: sebas #{USAGE}（目标形如 <channel>/<account_id>）"
            return
          end
          channel = parts[0]
          unless SUPPORTED_CHANNELS.includes?(channel)
            stdout.puts "渠道 #{channel} 不支持扫码创建（支持：#{SUPPORTED_CHANNELS.join(" / ")}）。"
            return
          end
          Options.new(channel, parts[1], agent || default_agent, non_interactive, auto_confirm)
        end

        # 省略 --agent 时：非 solo 保持 main；solo 取配置（含 agents.d 合并与默认补全后）的唯一 agent。
        private def self.default_agent_for(config_path : Path?) : String
          return DEFAULT_AGENT_ID unless config_path && File.exists?(config_path)
          config = ::Sebas::Platform::Config::Loader.load(config_path, config_dir: config_path.parent)
          config.solo_agent_id || DEFAULT_AGENT_ID
        rescue ::Sebas::Platform::Config::ConfigError | ::File::Error
          DEFAULT_AGENT_ID
        end

        # flag 扫描：返回 {target, agent, non_interactive, auto_confirm}；agent
        # 可缺省（落缺省 main），用法错误时 target 为 nil。--yes/-y 用于非交互
        # 或跳过覆盖确认。
        private def self.parse_flags(args : Array(String), stdout : IO) : {String?, String?, Bool, Bool}
          target : String? = nil
          agent : String? = nil
          non_interactive = false
          auto_confirm = false
          index = 0
          while index < args.size
            arg = args[index]
            if arg == "--qr"
              index += 1
            elsif arg == "--non-interactive"
              non_interactive = true
              index += 1
            elsif arg == "--yes" || arg == "-y"
              auto_confirm = true
              index += 1
            elsif arg == "--agent"
              value = args[index + 1]?
              if value.nil? || value.starts_with?("-")
                stdout.puts "usage: sebas #{USAGE}（--agent 需要一个值）"
                return {nil, nil, non_interactive, auto_confirm}
              end
              agent = value
              index += 2
            elsif arg.starts_with?("--agent=")
              agent = arg.lchop("--agent=")
              index += 1
            elsif arg.starts_with?("-")
              stdout.puts "usage: sebas #{USAGE}（未知参数 #{arg}）"
              return {nil, nil, non_interactive, auto_confirm}
            else
              target = arg
              index += 1
            end
          end
          unless target
            stdout.puts "usage: sebas #{USAGE}"
            return {nil, nil, non_interactive, auto_confirm}
          end
          {target, agent, non_interactive, auto_confirm}
        end

        private def self.resolve_provider(channel : String,
                                          factory : Proc(String, Provider?)?,
                                          stdout : IO) : Provider?
          if factory
            provider = factory.call(channel)
            stdout.puts "当前平台不支持扫码创建，请改用手工配置。" unless provider
            return provider
          end
          case channel
          when "lark"   then Feishu::Provider.new
          when "wecom"  then Wecom::Provider.new
          when "weixin" then Weixin::Provider.new
          when "qqbot"
            # #1124（2026-12-23 Maintainer 指令）：QQ 扫码绑定已有机器人，本地
            # Flow 驱动，与 setup / Web 共用同一 Provider 与 Landing 写路径。
            Qqbot::Provider.new
          else
            # dingtalk / telegram 在 run 开头已分流到 GatewayQr；其余渠道无扫码。
            stdout.puts "当前平台不支持扫码创建，请改用手工配置。"
            nil
          end
        end

        # 落地：Session 锁与 vault（与 setup 同源 keyring）→ Landing 五态回执。
        # Landing 内部校验凭据形状、重复/冲突与写入回滚；这里只编排与呈现。
        private def self.land(options : Options, result : FlowResult, data_dir : Path,
                              config_path : Path?, stdout : IO, prober : Prober?,
                              keyring, stdin : IO) : Int32
          unless config_path
            stdout.puts "缺少配置文件路径：请先运行 `sebas setup` 或用 --config 指定。"
            return 1
          end
          session = begin
            ::Sebas::Platform::Setup::Session.open_with_default_vault(config_path, data_dir,
              keyring: keyring)
          rescue ex : ::Sebas::Platform::Setup::LockHeld
            stdout.puts "已有 setup 正在运行或残留锁：#{ex.message}；确认没有其它 setup 进程后再试。"
            return 1
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stdout.puts "无法打开 vault：#{ex.message}"
            return 1
          end

          begin
            if session.pending_recovery?
              stdout.puts "检测到未完成的 setup 事务；为避免把两份改动混在一起，本次不写入。"
              session.abort
              return 1
            end
            request = LandingRequest.new(channel: options.channel, account_id: options.account_id,
              platform: result.platform, credentials: result.credentials,
              creator: result.creator, agent_id: options.agent_id,
              account_fields: result.account_fields)
            landing = Landing.new(session.config_path, session.vault,
              prober: prober || NetworkProber.new)
            receipt = landing.land(request)
            overwritten = false
            if receipt.overwrite_conflict?
              unless confirm_overwrite(options, receipt, stdout, stdin)
                return 1
              end
              receipt = landing.land(request, overwrite: true)
              overwritten = true
            end
            stdout.puts receipt.summary_line
            receipt.notes.each { |note| stdout.puts "    · #{note}" }
            return 1 unless receipt.ok?
            if overwritten
              return 1 unless reload_gateway_after_overwrite(data_dir, stdout)
            end
            0
          ensure
            session.close
          end
        end

        # 同账号 id 凭据不同：默认询问是否覆盖；--yes 直接覆盖；--non-interactive
        # 无法询问时明确要求 --yes，不能静默覆盖或静默失败。
        private def self.confirm_overwrite(options : Options, receipt : Receipt,
                                           stdout : IO, stdin : IO) : Bool
          return true if options.auto_confirm
          stdout.puts receipt.summary_line
          if options.non_interactive
            stdout.puts "    当前为 --non-interactive；如需覆盖原有配置请加 --yes，原账号保持不变。"
            return false
          end
          stdout.print "是否覆盖原有配置？[y/N] "
          stdout.flush
          answer = stdin.gets
          confirmed = answer.nil? ? false : {"y", "yes", "是", "确认", "覆盖"}.includes?(answer.strip.downcase)
          stdout.puts "已取消覆盖，原账号保持不变。" unless confirmed
          confirmed
        end

        # 覆盖已成功写盘后主动让 gateway 重载（不能只等文件 watcher）；handler 内
        # 的 reload 会经 apply_config 同步重建 QQ 适配器。gateway 未运行则配置
        # 下次启动生效。
        private def self.reload_gateway_after_overwrite(data_dir : Path, stdout : IO) : Bool
          result = GatewayQr.reload_gateway(data_dir)
          if result.nil?
            stdout.puts "    · gateway 未运行；新配置将在下次启动时生效。"
            return true
          end
          unless result.accepted
            stdout.puts "    · 配置已覆盖，但 gateway 重载失败："
            result.errors.each { |error| stdout.puts "        - #{error}" }
            return false
          end
          stdout.puts "    · gateway 已重载并应用新配置。"
          result.restart_required.each { |item| stdout.puts "    · 需重启项：#{item}" }
          result.degraded.each { |item| stdout.puts "    · 降级项：#{item}" }
          true
        end
      end
    end
  end
end
