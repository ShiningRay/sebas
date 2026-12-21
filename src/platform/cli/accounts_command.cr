require "json"
require "../config/loader"
require "../../admin/tui/client"
require "../onboarding/accounts_qr"

# `sebas accounts`（M8.2-WP1 #143）：账号管理面的 CLI 入口。
#
# 口径：
# - 有 gateway 时一律经 IPC（与 TUI/HTTP 同一份语义）；无 gateway 时 list 退化为
#   「按配置列出」，状态标 gateway-offline——宁可显示配置事实，也不假装有运行时状态；
# - 写命令（disable/enable/rotate-credential）必须有 gateway：没有运行时就没有
#   fiber 可停、没有适配器可重建，直接 typed error，不落任何半态；
# - 例外：`create --qr`（M8.8-WP4 #849）与 setup 共用本地落地服务（Landing），
#   不经 gateway——扫码凭据经 onboarding Flow 取得后由 Landing 落 vault/配置；
# - 输出是给人看的表格行，秘密永不回显。
module Sebas
  module Platform
    module CLI
      module AccountsCommand
        Log = Sebas::Log.for("cli.accounts")

        def self.run(args : Array(String), data_dir : Path, config_path : Path?,
                     config_dir : Path?) : Int32
          sub = args.first? || "list"
          case sub
          when "list"              then run_list(data_dir, config_path, config_dir)
          when "probe"             then run_request(data_dir, "channels.probe", {} of String => ::JSON::Any)
          when "status"            then run_status(data_dir, args[1]?)
          when "disable", "enable" then run_toggle(data_dir, sub, args[1]?)
          when "rotate-credential" then run_rotate(data_dir, args.skip(1))
          when "create"            then run_create(args, data_dir, config_path)
          when "update"            then run_fields(data_dir, "accounts.update", args[1]?, args.skip(2))
          when "delete"            then run_delete(data_dir, args[1]?)
          when "pairing"           then run_pairing(args, data_dir)
          else
            STDERR.puts "usage: sebas accounts <list|status|probe|create|update|delete|enable|disable|rotate-credential|pairing> ..."
            1
          end
        end

        # 钉钉 owner 配对码生成/重发（M10.3-WP4 #890）：CLI 与零构建面板后端
        # 同源同一管理命令 dingtalk.pairing.regenerate；明文码只打印到终端 stdout。
        # 目标形如 dingtalk/<account>；--agent 缺省 main（与 accounts create --qr 一致）。
        private def self.run_pairing(args : Array(String), data_dir : Path) : Int32
          usage = "sebas accounts pairing <dingtalk>/<account> [--agent <agent_id>]"
          target, agent = parse_pairing_args(args.skip(1))
          pair = split_target(target)
          return usage_error(usage) unless pair
          return usage_error("accounts pairing 目前只支持 dingtalk/<account>") unless pair[0] == "dingtalk"

          payload = {"account_id" => ::JSON::Any.new(pair[1])}
          payload["agent_id"] = ::JSON::Any.new(agent) if agent
          run_request(data_dir, "dingtalk.pairing.regenerate", payload)
        rescue ex : ArgumentError
          usage_error("#{usage} (#{ex.message})")
        end

        # 配对口令参数：忽略 --config/-c 及其值（顶层解析已使用同一路径上下文）。
        private def self.parse_pairing_args(rest : Array(String)) : {String?, String?}
          target : String? = nil
          agent : String? = nil
          i = 0
          while i < rest.size
            arg = rest[i]
            if arg == "--agent"
              value = rest[i + 1]?
              raise ArgumentError.new("--agent needs a value") if value.nil? || value.starts_with?("-")
              agent = value
              i += 2
            elsif arg.starts_with?("--agent=")
              agent = arg.lchop("--agent=")
              i += 1
            elsif arg == "--config" || arg == "-c"
              raise ArgumentError.new("#{arg} needs a value") if i + 1 >= rest.size
              i += 2
            elsif arg.starts_with?("-")
              raise ArgumentError.new("unknown flag #{arg}")
            elsif target.nil?
              target = arg
              i += 1
            else
              raise ArgumentError.new("unexpected argument #{arg}")
            end
          end
          {target, agent}
        end

        # 配对码终端呈现（stdout）：仅操作者可见一次；不进日志。
        def self.render_pairing(payload : ::JSON::Any) : String
          hash = payload.as_h
          channel = hash["channel"]?.try(&.as_s?) || "dingtalk"
          account = hash["account_id"]?.try(&.as_s?) || "?"
          agent = hash["agent_id"]?.try(&.as_s?) || "main"
          code = hash["code"]?.try(&.as_s?) || ""
          expires = hash["expires_at"]?.try(&.as_s?) || "-"
          lines = [
            "钉钉 owner 配对码（仅显示一次，勿写入日志/配置）：",
            "  account: #{channel}/#{account}",
            "  agent: #{agent}",
            "  code: #{code}",
            "  expires_at: #{expires}",
            "在钉钉单聊中向该机器人发送上面的配对码完成 owner 绑定；配对前不会放行任何消息。",
          ]
          lines.join('\n')
        end

        # status（M8.8-WP2 #847）：运行期快照，必须有 gateway（无运行时无真值，
        # 不伪造空状态——§4.1 口径）。
        private def self.run_status(data_dir : Path, target : String?) : Int32
          pair = split_target(target)
          return usage_error("accounts status <channel>/<account>") unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          }
          run_request(data_dir, "accounts.status", payload)
        end

        # status 渲染：单账号面板行（list 渲染器处理的是 accounts[] 数组，不共用）。
        def self.render_status(payload : ::JSON::Any) : String
          hash = payload.as_h
          lines = ["#{hash["channel"]?}/#{hash["account_id"]?}\t#{hash["health"]?}\tbound=#{hash["bound"]?}"]
          # null 段（未绑定无 token/限流、无失败无 last_error）跳过：as_h? 过滤 null。
          if token = hash["token"]?.try(&.as_h?)
            expires = token["expires_at"]?.try(&.as_s?) || "-"
            lines << "token: #{token["state"]?} (expires #{expires})"
          end
          if rate = hash["rate_limit"]?.try(&.as_h?)
            buckets = rate["buckets"]?.try(&.as_a?.try(&.size)) || 0
            lines << "rate_limit: rate=#{rate["rate"]?} burst=#{rate["burst"]?} buckets=#{buckets}"
          end
          if error = hash["last_error"]?.try(&.as_h?)
            lines << "last_error: #{error["at"]?} #{error["operation"]?} #{error["message"]?}"
          end
          lines << "last_success_at: #{hash["last_success_at"]? || "-"}"
          lines << "last_event_at: #{hash["last_event_at"]? || "-"}"
          lines.join('\n')
        end

        # "channel/account" → {channel, account}；格式不对返回 nil（typed error 在调用方）。
        def self.split_target(target : String?) : {String, String}?
          return if target.nil?
          parts = target.split('/', 2)
          return unless parts.size == 2
          return if parts[0].empty? || parts[1].empty?
          {parts[0], parts[1]}
        end

        # 列表渲染（list/probe 共用；spec 直接测这个纯函数）。
        def self.render_entries(entries : Array(::JSON::Any), probe : Bool) : String
          lines = entries.map do |entry|
            hash = entry.as_h
            channel = hash["channel"]?.try(&.as_s?) || "?"
            account = hash["account_id"]?.try(&.as_s?) || "?"
            health = hash["health"]?.try(&.as_s?) || "unknown"
            last = hash["last_event_at"]?.try(&.as_s?) || "-"
            error = hash["error"]?.try(&.as_s?)
            status = if error
                       "error: #{error}"
                     elsif probe
                       "ok"
                     else
                       hash["bound"]?.try(&.as_bool?) ? "bound" : "unbound"
                     end
            "#{channel}/#{account}\t#{status}\t#{health}\t#{last}"
          end
          lines.join('\n')
        end

        private def self.discovery_path(data_dir : Path) : Path
          data_dir / "ipc" / "discovery.json"
        end

        private def self.run_list(data_dir : Path, config_path : Path?, config_dir : Path?) : Int32
          path = discovery_path(data_dir)
          if File.exists?(path)
            return run_request(data_dir, "accounts.list", {} of String => ::JSON::Any)
          end
          fallback_list(config_path, config_dir)
        end

        # 无 gateway：按配置列出（四渠道），状态标 gateway-offline。
        private def self.fallback_list(config_path : Path?, config_dir : Path?) : Int32
          config = ::Sebas::Platform::Config::Loader.load(config_path || Path[""], config_dir: config_dir)
          entries = [] of ::JSON::Any
          {
            "email" => config.channels.email,
            "wecom" => config.channels.wecom,
            "lark"  => config.channels.lark,
            "slack" => config.channels.slack,
          }.each do |channel, section|
            section.try(&.accounts.each do |account|
              entries << ::JSON::Any.new({
                "channel"       => ::JSON::Any.new(channel),
                "account_id"    => ::JSON::Any.new(account.id),
                "bound"         => ::JSON::Any.new(false),
                "health"        => ::JSON::Any.new("gateway-offline"),
                "last_event_at" => ::JSON::Any.new(nil.as(String?)),
                "error"         => ::JSON::Any.new(nil.as(String?)),
              })
            end)
          end
          puts render_entries(entries, false)
          entries.empty? ? 1 : 0
        rescue ex : ::Sebas::Platform::Config::ConfigError
          STDERR.puts "config rejected: #{ex.message}"
          1
        end

        private def self.run_toggle(data_dir : Path, sub : String, target : String?) : Int32
          pair = split_target(target)
          return usage_error("accounts #{sub} <channel>/<account>") unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          }
          run_request(data_dir, "accounts.#{sub}", payload)
        end

        # create 分流（M8.8-WP4 #849）：`--qr` 走本地 onboarding 落地（Landing，
        # 不经 gateway），其余仍走 IPC accounts.create（Q4：不接凭据）。
        private def self.run_create(args : Array(String), data_dir : Path,
                                    config_path : Path?) : Int32
          if args.includes?("--qr")
            return ::Sebas::Platform::Onboarding::AccountsQr.run(args.skip(1), data_dir, config_path)
          end
          run_fields(data_dir, "accounts.create", args[1]?, args.skip(2))
        end

        # rotate-credential（M8.8-WP3 #848，契约 §4.3）：只收来源不收明文——
        # 位置参数 secret 已随 source-only 移除（v0.6.0 未发布，无兼容分支）。
        # `--source file:<path>|env:<NAME>` 原样声明给 gateway 就地读取；
        # `--source stdin` 由 CLI 在本机读 stdin，值经 IPC 可信通道
        # （stdin_value 字段）交给 gateway，不进参数列表与回执。
        private def self.run_rotate(data_dir : Path, args : Array(String)) : Int32
          usage = "accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin"
          pair = split_target(args[0]?)
          name = args[1]?
          return usage_error(usage) unless pair && name
          spec, parse_error = parse_rotate_source(args.skip(2))
          return usage_error("#{usage} (#{parse_error})") if parse_error
          return usage_error(usage) if spec.nil? || spec.empty?

          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
            "name"       => ::JSON::Any.new(name),
          } of String => ::JSON::Any
          failure = apply_rotate_source(payload, spec, usage)
          return failure if failure
          run_request(data_dir, "accounts.rotate-credential", payload)
        end

        # 把 --source 声明写进 payload（file/env 原样声明，stdin 本机读值走
        # stdin_value）；失败返回退出码，成功返回 nil。
        private def self.apply_rotate_source(payload : Hash(String, ::JSON::Any),
                                             spec : String, usage : String) : Int32?
          kind, _, detail = spec.partition(":")
          case kind
          when "file"
            return usage_error("#{usage} (file source needs a path)") if detail.empty?
            payload["source"] = ::JSON.parse(%({"kind":"file","path":#{detail.to_json}}))
          when "env"
            return usage_error("#{usage} (env source needs a name)") if detail.empty?
            payload["source"] = ::JSON.parse(%({"kind":"env","name":#{detail.to_json}}))
          when "stdin"
            value = STDIN.gets(chomp: true)
            if value.nil? || value.empty?
              STDERR.puts "error: no value on stdin"
              return 1
            end
            payload["source"] = ::JSON.parse(%({"kind":"stdin"}))
            payload["stdin_value"] = ::JSON::Any.new(value)
          else
            return usage_error("accounts rotate-credential unknown --source '#{spec}' (file:<path>|env:<NAME>|stdin)")
          end
          nil
        end

        # 解析 --source 声明；返回 {spec, error}，error 非空即用法错误文本。
        # 旧位置参数 secret 一律拒绝：值不进 CLI 参数列表（§4.3）。
        private def self.parse_rotate_source(rest : Array(String)) : {String?, String?}
          spec : String? = nil
          i = 0
          while i < rest.size
            arg = rest[i]
            if arg.starts_with?("--source=")
              return {nil, "duplicate --source"} unless spec.nil?
              spec = arg.sub("--source=", "")
            elsif arg == "--source"
              return {nil, "missing value after --source"} if i + 1 >= rest.size
              return {nil, "duplicate --source"} unless spec.nil?
              i += 1
              spec = rest[i]
            elsif arg.starts_with?("-")
              return {nil, "unknown flag '#{arg}'"}
            else
              return {nil, "secrets are not accepted as arguments; use --source"}
            end
            i += 1
          end
          {spec, nil}
        end

        # create / update：`<channel>/<account> key=value ...`；值一律按字符串
        # 传（端口等整数字段走 HTTP 或后续 JSON 支持），凭据字段服务层拒绝。
        private def self.run_fields(data_dir : Path, command : String, target : String?,
                                    pairs : Array(String)) : Int32
          pair = split_target(target)
          usage = "accounts #{command.sub("accounts.", "")} <channel>/<account> [key=value ...]"
          return usage_error(usage) unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          } of String => ::JSON::Any
          pairs.each do |pair_text|
            key, value = pair_text.split('=', 2)
            return usage_error("#{usage} (bad pair '#{pair_text}')") if key.nil? || key.empty? || value.nil?
            payload[key] = ::JSON::Any.new(value)
          end
          run_request(data_dir, command, payload)
        end

        private def self.run_delete(data_dir : Path, target : String?) : Int32
          pair = split_target(target)
          return usage_error("accounts delete <channel>/<account>") unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          }
          run_request(data_dir, "accounts.delete", payload)
        end

        private def self.run_request(data_dir : Path, command : String,
                                     payload : Hash(String, ::JSON::Any)) : Int32
          path = discovery_path(data_dir)
          unless File.exists?(path)
            STDERR.puts "gateway not running: #{path} missing; start `sebas gateway` first"
            return 1
          end
          client = ::Sebas::Admin::TUI::Client.new(path)
          begin
            ack = client.handshake
            unless ack
              STDERR.puts "gateway handshake failed (protocol mismatch?)"
              return 1
            end
            response = client.request(command, payload)
            return handshake_error(command) unless response
            unless response["ok"]?.try(&.as_bool?)
              STDERR.puts "error: #{response["error"]?.try(&.as_s?) || "unknown"}"
              return 1
            end
            body = response["payload"]?.try(&.as_h?) || {} of String => ::JSON::Any
            if accounts = body["accounts"]?
              puts render_entries(accounts.as_a, command == "channels.probe")
            elsif command == "accounts.status"
              # 单账号面板：payload 即 status 对象本身
              puts render_status(::JSON::Any.new(body))
            elsif command == "dingtalk.pairing.regenerate"
              puts render_pairing(::JSON::Any.new(body))
            else
              puts "ok"
            end
            0
          rescue ex : ::Exception
            STDERR.puts "gateway request failed: #{ex.message}"
            1
          ensure
            client.close
          end
        end

        private def self.handshake_error(command : String) : Int32
          STDERR.puts "no response for #{command} (gateway closed or timeout)"
          1
        end

        private def self.usage_error(text : String) : Int32
          STDERR.puts "usage: sebas #{text}"
          1
        end
      end
    end
  end
end
