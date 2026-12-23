# `sebas accounts create --qr` 的 gateway 委托路径（M10.2-WP7/WP8、M10.3-WP5）。
#
# 钉钉 managed 与 Telegram Managed Bots 的扫码会话/监听器只存在于 gateway
# 进程（`OnboardingService`），CLI 不能进程内起 provider。这里经营 gateway
# 的 onboarding IPC 走完 begin → 展示 URL/二维码 → poll →（如需）verify →
# 回执，语义与本地 `Flow` 对齐：所有状态与凭据驻 gateway，CLI 只做编排与
# 呈现，输出不回显秘密与设备码。
require "json"
require "path"
require "socket"
require "../../log"
require "../../admin/tui/client"
require "../config/reload"
require "./qr"
require "./state"

module Sebas
  module Platform
    module Onboarding
      module GatewayQr
        Log = ::Sebas::Log.for("cli.accounts.qr.gateway")

        # 需要 gateway 运行才能扫码创建的渠道（listener/attempt 在 gateway 进程）。
        GATEWAY_CHANNELS   = %w[dingtalk telegram]
        DEFAULT_INTERVAL_S = 5
        READ_TIMEOUT       = 60.seconds

        class Error < Exception
        end

        abstract class Client
          abstract def begin_session(channel : String, account_id : String,
                                     agent_id : String) : Hash(String, ::JSON::Any)
          abstract def poll(attempt_id : String, overwrite : Bool = false) : Hash(String, ::JSON::Any)
          abstract def verify(attempt_id : String, code : String) : Hash(String, ::JSON::Any)
          abstract def cancel(attempt_id : String) : Hash(String, ::JSON::Any)
        end

        # 真实 IPC 客户端：每次命令一个短连接，与 `accounts list/status` 同一
        # 握手与 token 口径（discovery.json 里的 token 随 hello 上行）。
        class IpcClient < Client
          def initialize(@discovery_path : Path, @read_timeout : Time::Span = READ_TIMEOUT)
          end

          def begin_session(channel : String, account_id : String,
                            agent_id : String) : Hash(String, ::JSON::Any)
            call("onboarding.begin", {
              "channel"    => ::JSON::Any.new(channel),
              "account_id" => ::JSON::Any.new(account_id),
              "agent_id"   => ::JSON::Any.new(agent_id),
            })
          end

          def poll(attempt_id : String, overwrite : Bool = false) : Hash(String, ::JSON::Any)
            payload = {"attempt_id" => ::JSON::Any.new(attempt_id)}
            payload["overwrite"] = ::JSON::Any.new(true) if overwrite
            call("onboarding.poll", payload)
          end

          def verify(attempt_id : String, code : String) : Hash(String, ::JSON::Any)
            call("onboarding.verify", {
              "attempt_id" => ::JSON::Any.new(attempt_id),
              "code"       => ::JSON::Any.new(code),
            })
          end

          def cancel(attempt_id : String) : Hash(String, ::JSON::Any)
            call("onboarding.cancel", {"attempt_id" => ::JSON::Any.new(attempt_id)})
          end

          private def call(command : String,
                           payload : Hash(String, ::JSON::Any)) : Hash(String, ::JSON::Any)
            client = ::Sebas::Admin::TUI::Client.new(@discovery_path, @read_timeout)
            begin
              ack = client.handshake
              raise Error.new("gateway handshake failed (protocol mismatch?)") unless ack
              response = client.request(command, payload)
              raise Error.new("no response for #{command} (gateway closed or timeout)") unless response
              unless response["ok"]?.try(&.as_bool?)
                raise Error.new(response["error"]?.try(&.as_s?) || "unknown gateway error")
              end
              response["payload"]?.try(&.as_h?) || {} of String => ::JSON::Any
            ensure
              client.close
            end
          end
        end

        def self.handles?(channel : String) : Bool
          GATEWAY_CHANNELS.includes?(channel)
        end

        # 本地二维码落地（qqbot/lark/wecom/weixin）覆盖已有账号后，主动让正在
        # 运行的 gateway 同步重载配置并重建 QQ 连接；无 discovery = gateway
        # 未运行（nil），配置已写盘，下次启动生效。返回 ReloadResult 表示
        # 已请求 gateway 且得到结果（accepted=false 时调用方须如实报未生效）。
        def self.reload_gateway(data_dir : Path) : ::Sebas::Platform::Config::ReloadResult?
          discovery_path = data_dir / "ipc" / "discovery.json"
          return unless File.exists?(discovery_path)
          client : ::Sebas::Admin::TUI::Client? = nil
          begin
            client = ::Sebas::Admin::TUI::Client.new(discovery_path, READ_TIMEOUT)
            unless client.handshake
              return ::Sebas::Platform::Config::ReloadResult.new(false,
                ["gateway handshake failed"], [] of String, [] of String)
            end
            response = client.request("config.reload", {} of String => ::JSON::Any)
            return ::Sebas::Platform::Config::ReloadResult.new(false,
              ["gateway reload 无响应"], [] of String, [] of String) unless response
            unless response["ok"]?.try(&.as_bool?)
              message = response["error"]?.try(&.as_s?) || "unknown error"
              return ::Sebas::Platform::Config::ReloadResult.new(false,
                ["gateway reload 失败：#{message}"], [] of String, [] of String)
            end
            payload = response["payload"]?.try(&.as_h?) || {} of String => ::JSON::Any
            ::Sebas::Platform::Config::ReloadResult.new(
              payload["accepted"]?.try(&.as_bool?) || false,
              reload_strings(payload["errors"]?),
              reload_strings(payload["restart_required"]?),
              reload_strings(payload["degraded"]?),
            )
          rescue ex
            ::Sebas::Platform::Config::ReloadResult.new(false,
              ["gateway reload 失败：#{ex.message || ex.class.name}"], [] of String, [] of String)
          ensure
            client.try(&.close)
          end
        end

        private def self.reload_strings(node : ::JSON::Any?) : Array(String)
          arr = node.try(&.as_a?) || [] of ::JSON::Any
          arr.compact_map(&.as_s?)
        end

        # 返回退出码：0 = 回执成功态（accepted/unverified/duplicate 且运行态
        # 生效），1 = 拒绝/失败/过期/连接错误。与 AccountsQr.run 同口径。
        def self.run(channel : String, account_id : String, agent_id : String,
                     non_interactive : Bool, data_dir : Path,
                     stdout : IO = STDOUT, stdin : IO = STDIN,
                     client_factory : Proc(Path, Client)? = nil,
                     sleeper : Proc(Time::Span, Nil)? = nil,
                     auto_confirm : Bool = false) : Int32
          discovery_path = data_dir / "ipc" / "discovery.json"
          unless File.exists?(discovery_path)
            stdout.puts missing_gateway_message(channel, discovery_path)
            return 1
          end
          client = client_factory ? client_factory.call(discovery_path) : IpcClient.new(discovery_path)
          wait = sleeper || ->(span : Time::Span) { sleep span }
          run_session(client, channel, account_id, agent_id, non_interactive, stdout, stdin, wait, auto_confirm)
        end

        private def self.run_session(client : Client, channel : String, account_id : String,
                                     agent_id : String, non_interactive : Bool,
                                     stdout : IO, stdin : IO,
                                     wait : Proc(Time::Span, Nil),
                                     auto_confirm : Bool) : Int32
          started = begin
            client.begin_session(channel, account_id, agent_id)
          rescue ex
            stdout.puts "扫码创建失败：#{failure_text(ex)}"
            return 1
          end
          attempt_id = started["attempt_id"]?.try(&.as_s?).to_s
          url = started["verification_url"]?.try(&.as_s?).to_s
          if attempt_id.empty? || url.empty?
            stdout.puts "扫码创建失败：gateway 未返回 attempt_id/verification_url"
            return 1
          end
          interval = interval_seconds(started, DEFAULT_INTERVAL_S)
          present(channel, url, non_interactive, stdout)
          poll_loop(client, attempt_id, channel, account_id, non_interactive, interval, stdout, stdin, wait, auto_confirm)
        end

        private def self.poll_loop(client : Client, attempt_id : String, channel : String,
                                   account_id : String, non_interactive : Bool, interval : Int32,
                                   stdout : IO, stdin : IO,
                                   wait : Proc(Time::Span, Nil),
                                   auto_confirm : Bool) : Int32
          loop do
            code, next_interval = poll_loop_step(client, attempt_id, channel, account_id,
              non_interactive, interval, stdout, stdin, wait, auto_confirm)
            return code if code
            interval = next_interval
          end
        end

        private def self.poll_loop_step(client : Client, attempt_id : String, channel : String,
                                        account_id : String, non_interactive : Bool, interval : Int32,
                                        stdout : IO, stdin : IO,
                                        wait : Proc(Time::Span, Nil),
                                        auto_confirm : Bool) : {Int32?, Int32}
          wait.call(interval.seconds) if interval.positive?
          payload = poll_payload(client, attempt_id, stdout)
          return {1, interval} unless payload
          status = payload["status"]?.try(&.as_s?).to_s
          case status
          when "waiting", "polling"
            {nil, interval_seconds(payload, interval)}
          when "slow_down"
            next_interval = interval_seconds(payload, interval)
            stdout.puts "  平台要求放慢轮询，下一次间隔 #{next_interval}s。"
            {nil, next_interval}
          when "verification_required"
            verify_loop(client, attempt_id, non_interactive, interval, stdout, stdin, wait)
          when "accepted", "unverified", "duplicate"
            {render_receipt(payload, channel, account_id, stdout), interval}
          when "overwrite_required"
            handle_overwrite_required(client, attempt_id, channel, account_id, non_interactive,
              auto_confirm, interval, stdout, stdin)
          when "rejected", "failed"
            {terminal_failure(payload, status, channel, account_id, stdout), interval}
          when "denied", "expired", "cancelled"
            stdout.puts "扫码未完成（#{status}），未写任何配置。"
            {1, interval}
          else
            stdout.puts "扫码创建失败：gateway 返回未知状态 #{status.inspect}"
            {1, interval}
          end
        end

        # 同账号异凭据：gateway 保留已授权 attempt 等用户确认；确认后带
        # overwrite=true 再 poll，由同一个 Landing 覆盖并 reload。
        private def self.handle_overwrite_required(client : Client, attempt_id : String,
                                                   channel : String, account_id : String,
                                                   non_interactive : Bool, auto_confirm : Bool,
                                                   interval : Int32, stdout : IO,
                                                   stdin : IO) : {Int32?, Int32}
          unless auto_confirm
            if non_interactive
              stdout.puts "账号 #{channel}/#{account_id} 已存在且凭据不同；当前为 --non-interactive。"
              stdout.puts "    如需覆盖原有配置请加 --yes；原账号保持不变。"
              cancel_quietly(client, attempt_id)
              return {1, interval}
            end
            stdout.print "账号 #{channel}/#{account_id} 已存在且凭据不同；是否覆盖原有配置？[y/N] "
            stdout.flush
            answer = stdin.gets
            confirmed = answer.nil? ? false : {"y", "yes", "是", "确认", "覆盖"}.includes?(answer.strip.downcase)
            unless confirmed
              stdout.puts "已取消覆盖，原账号保持不变。"
              cancel_quietly(client, attempt_id)
              return {1, interval}
            end
          end
          payload = begin
            client.poll(attempt_id, overwrite: true)
          rescue ex
            stdout.puts "扫码创建失败：#{failure_text(ex)}"
            return {1, interval}
          end
          status = payload["status"]?.try(&.as_s?).to_s
          case status
          when "accepted", "unverified", "duplicate"
            {render_receipt(payload, channel, account_id, stdout), interval}
          when "rejected", "failed"
            {terminal_failure(payload, status, channel, account_id, stdout), interval}
          else
            stdout.puts "扫码创建失败：gateway 返回未知状态 #{status.inspect}"
            {1, interval}
          end
        end

        private def self.poll_payload(client : Client, attempt_id : String,
                                      stdout : IO) : Hash(String, ::JSON::Any)?
          client.poll(attempt_id)
        rescue ex
          stdout.puts "扫码创建失败：#{failure_text(ex)}"
          nil
        end

        private def self.verified_payload(client : Client, attempt_id : String, code : String,
                                          stdout : IO) : Hash(String, ::JSON::Any)?
          client.verify(attempt_id, code)
        rescue ex
          stdout.puts "扫码创建失败：#{failure_text(ex)}"
          nil
        end

        private def self.verify_loop(client : Client, attempt_id : String, non_interactive : Bool,
                                     interval : Int32, stdout : IO, stdin : IO,
                                     wait : Proc(Time::Span, Nil)) : {Int32?, Int32}
          code = prompt_code(stdout, stdin, non_interactive)
          unless code
            cancel_quietly(client, attempt_id)
            if non_interactive
              stdout.puts "扫码未完成（verification_required）：平台要求二次验证码，但当前为 --non-interactive 无法输入；已取消本次扫码，未写任何配置。"
            else
              stdout.puts "扫码未完成（cancelled）：验证码输入中断（EOF），未提交平台，未写任何配置。"
            end
            return {1, interval}
          end
          verified = verified_payload(client, attempt_id, code, stdout)
          return {1, interval} unless verified
          verify_status = verified["status"]?.try(&.as_s?).to_s
          case verify_status
          when "polling"
            stdout.puts "  验证码已受理，继续轮询。"
            {nil, interval_seconds(verified, interval)}
          when "verification_required"
            failures = verified["verify_failure"]?.try(&.as_i?) || 1
            max = verified["verify_max"]?.try(&.as_i?) || 0
            stdout.puts "  验证码被平台拒绝（第 #{failures}/#{max} 次），请查收新验证码后重试。"
            window = verified["verify_window"]?.try(&.as_i?) || 0
            wait.call(window.seconds) if window.positive?
            {nil, interval}
          when "failed", "cancelled", "denied", "expired"
            message = verified["message"]?.try(&.as_s?).presence
            stdout.puts "扫码未完成（#{verify_status}）：#{message || "验证码验证未通过"}，未写任何配置。"
            {1, interval}
          else
            stdout.puts "扫码创建失败：gateway 返回未知验证状态 #{verify_status.inspect}"
            {1, interval}
          end
        end

        private def self.terminal_failure(payload : Hash(String, ::JSON::Any), status : String,
                                          channel : String, account_id : String, stdout : IO) : Int32
          return render_receipt(payload, channel, account_id, stdout) if payload.has_key?("channel")
          message = payload["message"]?.try(&.as_s?).presence
          stdout.puts "扫码未完成（#{status}）：#{message || "平台返回失败"}，未写任何配置。"
          1
        end

        # 读二次验证码：与 Flow#read_code 同口径（4–8 位数字；格式不合法就地
        # 重读；EOF/空行返回 nil）。提示语不含码、不回显记录。
        private def self.prompt_code(stdout : IO, stdin : IO, non_interactive : Bool) : String?
          return if non_interactive
          stdout.puts "  平台要求二次验证码（4-8 位数字），请输入："
          loop do
            line = stdin.gets
            return if line.nil?
            code = line.strip
            return if code.empty?
            return code if code.matches?(/\A\d{4,8}\z/)
            stdout.puts "  验证码格式不合法（须为 4-8 位数字），请重新输入："
          end
        end

        private def self.present(channel : String, url : String, non_interactive : Bool,
                                 stdout : IO) : Nil
          if non_interactive
            stdout.puts Onboarding.non_interactive_notice(url, channel)
            return
          end
          stdout.puts "#{channel} 扫码创建（经 gateway）：请扫描二维码，或在浏览器打开："
          stdout.puts url
          begin
            stdout.puts QR.render(QR.encode(url)).chomp
          rescue ex
            stdout.puts "二维码渲染失败（#{ex.message}）；请直接复制上面的地址打开。"
          end
        end

        # 回执渲染与本地 `AccountsQr.land` 对齐：摘要行 + 缩进 notes；gateway
        # 额外回传的 reload 结果单独呈现（failed 时明确「已写盘但运行态未生效」）。
        private def self.render_receipt(payload : Hash(String, ::JSON::Any), channel : String,
                                        account_id : String, stdout : IO) : Int32
          chan = payload["channel"]?.try(&.as_s?).presence || channel
          acct = payload["account_id"]?.try(&.as_s?).presence || account_id
          message = payload["message"]?.try(&.as_s?) || ""
          stdout.puts "扫码落地 #{chan}/#{acct}：#{message}"
          if notes = payload["notes"]?.try(&.as_a?)
            notes.each { |note| stdout.puts "    · #{note.as_s?}" if note.as_s? }
          end
          if payload["reload"]?.try(&.as_s?) == "failed"
            stdout.puts "    · gateway 运行态未生效（配置已写入）："
            if errors = payload["reload_errors"]?.try(&.as_a?)
              errors.each { |error| stdout.puts "        - #{error.as_s?}" if error.as_s? }
            end
            return 1
          end
          payload["ok"]?.try(&.as_bool?) ? 0 : 1
        end

        # 终态/中断时尽力收掉 gateway 内存会话；取消失败不覆盖原始错误。
        private def self.cancel_quietly(client : Client, attempt_id : String) : Nil
          client.cancel(attempt_id)
        rescue
          nil
        end

        private def self.interval_seconds(payload : Hash(String, ::JSON::Any), fallback : Int32) : Int32
          value = payload["interval"]?.try(&.as_i?) || fallback.to_i64
          value < 1 ? 1 : value.to_i32
        end

        private def self.failure_text(ex : ::Exception) : String
          if ex.is_a?(::Socket::ConnectError) || ex.is_a?(::IO::TimeoutError)
            "无法连接 gateway（#{ex.message || ex.class.name}）；请确认 gateway 正在运行（`sebas gateway start`）"
          else
            ex.message || ex.class.name
          end
        end

        private def self.missing_gateway_message(channel : String, discovery_path : Path) : String
          label = case channel
                  when "dingtalk" then "钉钉"
                  when "telegram" then "Telegram"
                  else                 channel
                  end
          manual = case channel
                   when "dingtalk" then "channels.dingtalk.accounts[].credential_refs.client_id/client_secret"
                   when "telegram" then "channels.telegram.accounts[].credential_refs.bot_token"
                   else                 "手工凭据"
                   end
          "#{label} 扫码创建需要 gateway 运行（onboarding IPC），但未找到 #{discovery_path}。\n" \
          "请先启动 `sebas gateway start` 后重试，或改用手工凭据配置（#{manual}）。"
        end
      end
    end
  end
end
