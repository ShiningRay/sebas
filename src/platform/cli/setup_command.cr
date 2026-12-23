require "path"
require "json"
require "../../log"
require "../config/loader"
require "../config/paths"
require "../setup/answers"
require "../setup/next_steps"
require "../setup/session"
require "../setup/ui"
require "../setup/wizard"
require "../onboarding/landing"

# `sebas setup`（M4x-Setup-WP2，#558）。
#
# 只做编排三件事：解析入口参数 → 取得答案（交互向导或 answers.json）→
# 用 WP1 的会话事务提交。所有写入语义都在 `Setup::Session` / `Transaction`
# 里，这里不复制一遍。
#
# 退出码契约（proposal §6）：0 = 完整提交且校验通过；非 0 = 未确认的取消、
# EOF、无 TTY、参数或校验失败——**没有「看起来成功」的中间态**。
module Sebas
  module Platform
    module CLI
      module SetupCommand
        extend self

        Log = ::Sebas::Log.for("cli.setup")

        USAGE = "usage: sebas setup [--config config.yaml] [--env-file PATH | --no-env-file] " \
                "[--data-dir DIR] [--non-interactive --input answers.json] [--yes]"

        record Existing, config : ::Sebas::Platform::Config::Config?, error : String?

        record Options, config : String?, data_dir : String?, non_interactive : Bool, input : String?,
          env_file : String?, no_env_file : Bool

        def run_setup(args : Array(String), stdin : IO = STDIN, stdout : IO = STDOUT,
                      keyring : ::Sebas::Platform::Keys::WinCredentialStore? = ::Sebas::Platform::Keys.platform_keyring,
                      gateway_continues : Bool = false) : Int32
          options = parse_options(args, stdout)
          return 1 if options.nil?

          context = ::Sebas::Platform::Config::PathContext.resolve(options.config, Path[Dir.current],
            env_file: options.env_file)
          config_path = context.config_path
          data_dir = ::Sebas::Platform::Config::PathContext.resolve_data_dir(
            options.data_dir, context.home, context.config_dir)

          # 与 gateway / tui 同口径加载 `.env`（#223）：setup 加载现有配置前先注入
          # 进程 ENV，否则 `${LLM_API_KEY}` 会在入口被误判为 unresolved 而无法进入向导。
          unless options.no_env_file
            begin
              env_warnings = ::Sebas::Platform::Config::Env.load_path(context.env_file)[1]
              env_warnings.each { |warning| Log.warn { warning } }
            rescue ex : ::Sebas::Platform::Config::ConfigError
              Log.error { ex.message.to_s }
              return 1
            end
          end

          existing = load_existing(config_path)

          if options.non_interactive
            run_non_interactive(config_path, data_dir, options.input, stdout, keyring, gateway_continues)
          else
            run_interactive(config_path, data_dir, existing, stdin, stdout, keyring, gateway_continues)
          end
        end

        private def run_interactive(config_path : Path, data_dir : Path, existing : Existing,
                                    stdin : IO, stdout : IO,
                                    keyring : ::Sebas::Platform::Keys::WinCredentialStore?,
                                    gateway_continues : Bool) : Int32
          ui = ::Sebas::Platform::Setup::Ui.new(stdin, stdout)
          unless ui.tty?
            stdout.puts "sebas setup 需要交互终端（stdin 不是 TTY）；不改用任何默认值，也不会伪装成功。"
            stdout.puts "非交互用法：sebas setup --non-interactive --input answers.json"
            return 1
          end

          session = open_session(config_path, data_dir, stdout, keyring)
          return 1 if session.nil?

          wizard = ::Sebas::Platform::Setup::Wizard.new(
            ui, config_path, data_dir,
            existing: existing.config,
            existing_error: existing.error,
            vault: session.vault,
          )
          answers = begin
            wizard.run
          rescue ex
            stdout.puts "问答中断：#{ex.class}"
            session.abort
            return 1
          end

          if answers.nil?
            session.abort
            return 1
          end
          commit(session, answers, config_path, stdout, wizard.qr_landings, gateway_continues)
        end

        private def run_non_interactive(config_path : Path, data_dir : Path,
                                        input : String?, stdout : IO,
                                        keyring : ::Sebas::Platform::Keys::WinCredentialStore?,
                                        gateway_continues : Bool) : Int32
          if input.nil?
            stdout.puts "缺少 --input answers.json（非交互模式不接受任何交互默认值）。"
            return 1
          end
          answers = begin
            ::Sebas::Platform::Setup::Answers.parse(File.read(input))
          rescue ex : ::Sebas::Platform::Setup::AnswerError
            stdout.puts "answers.json 不合法："
            ex.problems.each { |problem| stdout.puts "  #{problem}" }
            return 1
          rescue ex : IO::Error
            stdout.puts "读取失败：#{input}（#{ex.message}）"
            return 1
          end

          session = open_session(config_path, data_dir, stdout, keyring)
          return 1 if session.nil?

          # answers.json 禁止秘密（§2）；秘密只能来自已保存的 vault 条目。
          if (credential = session.vault.get("provider", answers.provider_id, "api_key")) &&
             answers.credential.nil?
            answers = answers.with_credential(credential)
            # 只说明「沿用了既有条目」，不打印条目路径与值（避免把凭据坐标写进日志/终端）。
            stdout.puts "已沿用既有 vault 条目：provider #{answers.provider_id}（值不可查看）"
          end
          commit(session, answers, config_path, stdout,
            [] of ::Sebas::Platform::Onboarding::LandingRequest, gateway_continues)
        end

        private def open_session(config_path : Path, data_dir : Path, stdout : IO,
                                 keyring : ::Sebas::Platform::Keys::WinCredentialStore?) : ::Sebas::Platform::Setup::Session?
          ::Sebas::Platform::Setup::Session.open_with_default_vault(config_path, data_dir, keyring: keyring)
        rescue ex : ::Sebas::Platform::Setup::LockHeld
          stdout.puts "已有 setup 正在运行或残留锁：#{ex.message}"
          stdout.puts "确认没有其它 setup 进程后再试。"
          nil
        rescue ex : ::Sebas::Platform::Keys::VaultError
          stdout.puts "无法打开 vault：#{ex.message}"
          nil
        end

        private def commit(session : ::Sebas::Platform::Setup::Session, answers : ::Sebas::Platform::Setup::Answers,
                           config_path : Path, stdout : IO,
                           landings : Array(::Sebas::Platform::Onboarding::LandingRequest),
                           gateway_continues : Bool) : Int32
          if session.pending_recovery?
            stdout.puts "检测到未完成的 setup 事务；为避免把两份改动混在一起，本次不写入。"
            session.abort
            return 1
          end

          outcome = session.commit(answers)
          stdout.puts
          stdout.puts "提交结果："
          outcome.summary_lines.each { |line| stdout.puts "  #{line}" }
          unless outcome.ready
            session.close
            return 1
          end

          landed = land_qr_accounts(session, landings, stdout)
          session.close
          unless landed
            stdout.puts
            stdout.puts "配置已写入，但部分扫码账号未落地；请按上面的提示处理后重试。"
            return 1
          end

          stdout.puts
          stdout.puts "完成：#{config_path}"
          # 下一步顺序与"先 gateway 再 TUI"的约束一致（interactive-setup.md §10）；
          # setup 本身不启动任何常驻进程。
          ::Sebas::Platform::Setup::NextSteps.lines(answers, config_path, ready: true,
            gateway_continues: gateway_continues).each do |line|
            stdout.puts "下一步：#{line}"
          end
          0
        rescue ex
          session.close
          stdout.puts "提交失败：#{ex.class}"
          1
        end

        # 扫码账号逐条落地（#823）：失败只影响该条回执，不改外层已提交的基础配置。
        private def land_qr_accounts(session : ::Sebas::Platform::Setup::Session,
                                     requests : Array(::Sebas::Platform::Onboarding::LandingRequest),
                                     stdout : IO) : Bool
          return true if requests.empty?

          landing = ::Sebas::Platform::Onboarding::Landing.new(
            session.config_path, session.vault)
          stdout.puts
          stdout.puts "扫码账号落地："
          all_ok = true
          requests.each do |request|
            receipt = landing.land(request)
            stdout.puts "  #{receipt.summary_line}"
            receipt.notes.each { |note| stdout.puts "    · #{note}" }
            all_ok = false unless receipt.ok?
          end
          all_ok
        end

        private def load_existing(config_path : Path) : Existing
          return Existing.new(nil, nil) unless File.exists?(config_path)

          config = ::Sebas::Platform::Config::Loader.load(config_path, config_path.parent)
          Existing.new(config, nil)
        rescue ex : ::Sebas::Platform::Config::ConfigError
          Existing.new(nil, ex.message || "配置校验失败")
        end

        # 每项都要求显式取值：`--config --non-interactive` 这类误写不能悄悄吃掉下一个 flag。
        # ameba:disable Metrics/CyclomaticComplexity — CLI 选项闭集，每个 flag 一个分支
        private def parse_options(args : Array(String), stdout : IO) : Options?
          config : String? = nil
          data_dir : String? = nil
          non_interactive = false
          input : String? = nil
          env_file : String? = nil
          no_env_file = false

          index = 0
          while index < args.size
            arg = args[index]
            case arg
            when "--config", "-c"
              index += 1
              config = args[index]? || return reject(stdout, "#{arg} 需要一个路径")
            when "--data-dir"
              index += 1
              data_dir = args[index]? || return reject(stdout, "--data-dir 需要一个路径")
            when "--env-file"
              index += 1
              env_file = args[index]? || return reject(stdout, "--env-file 需要一个路径")
            when "--no-env-file"
              no_env_file = true
            when "--non-interactive"
              non_interactive = true
            when "--input"
              index += 1
              input = args[index]? || return reject(stdout, "--input 需要一个路径")
            when "--yes", "-y"
              # 非交互模式的确认位；交互模式没有副作用（给脚本化调用保留）。
            when "--help", "-h"
              stdout.puts USAGE
              return reject(stdout, nil)
            else
              return reject(stdout, "未知参数：#{arg}")
            end
            index += 1
          end
          if no_env_file && env_file
            reject(stdout, "--env-file and --no-env-file are mutually exclusive")
            return
          end
          Options.new(config, data_dir, non_interactive, input, env_file, no_env_file)
        end

        private def reject(stdout : IO, message : String?) : Nil
          stdout.puts message if message
          stdout.puts USAGE if message
          nil
        end
      end
    end
  end
end
