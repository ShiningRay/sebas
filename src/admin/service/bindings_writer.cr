require "json"
require "yaml"
require "./result"
require "../../platform/config/schema"
require "../../platform/config/reload"
require "../../log"

# 绑定管理写管线（M9.5 扩展：概览画布连线 → bindings.create / remove 落盘）。
#
# 与 providers 写命令同一份「reload 先验后换 + 原子落盘」通道：改写 config
# `bindings` 段后 `reload_from_content` 热换 Routing::BindingRule
# （gateway_reload build_rules），落盘即生效、无需重启。
#
# 口径：
# - 节点连线语义为「渠道账号 → Agent」的入站绑定；peer 省略 = 匹配任意对端；
# - create 校验：channel/account 必须在配置中存在、agent 必须已定义、三元组
#   （channel, account, agent）重复即 409；校验失败不落盘、不动进程内配置；
# - remove 按 (channel, account, agent) 删第一条匹配；未命中 404。
module Sebas
  module Admin
    module Service
      class BindingsWriter
        class Rejected < ::Exception
          getter errors : Array(String)

          def initialize(@errors : Array(String))
            super(@errors.join("; "))
          end
        end

        class WriteFailure < ::Exception; end

        alias Reload = ::Sebas::Platform::Config::ReloadResult

        def initialize(@config_path : Path,
                       @reload : Proc(String, Reload),
                       @bindings : Proc(Array(::Sebas::Platform::Config::BindingConfig)),
                       @channels : Proc(::Sebas::Platform::Config::Channels),
                       @agents : Proc(Hash(String, ::Sebas::Platform::Config::AgentConfig)))
        end

        # bindings.list：读 CURRENT bindings 段（只读，不触盘）。
        def list : Result
          rows = @bindings.call.map_with_index do |binding, index|
            JSON::Any.new({
              "index"   => JSON::Any.new(index.to_i64),
              "channel" => JSON::Any.new(binding.channel),
              "account" => JSON::Any.new(binding.account || "*"),
              "peer"    => JSON::Any.new(binding.peer || "*"),
              "agent"   => JSON::Any.new(binding.agent),
            } of String => JSON::Any)
          end
          Result.ok({"bindings" => JSON::Any.new(rows)})
        end

        # bindings.create {channel, account?, agent, peer?}：画布连线创建入口。
        def create(params : JSON::Any) : Result
          channel = required(params, "channel")
          agent = required(params, "agent")
          account = optional(params, "account") # 空缺 = 该渠道默认账号
          peer = optional(params, "peer")

          validate_channel_account(channel, account)
          validate_agent(agent)
          existing = @bindings.call
          if existing.any? { |b| b.channel == channel && b.account == account && b.agent == agent }
            return Result.failure("binding already exists: #{channel}/#{account || "*"} → #{agent}", 409)
          end

          raw = read_config
          doc = parse_document(raw)
          bindings_node = ensure_bindings_array(doc)
          entry = {} of String => YAML::Any
          entry["channel"] = YAML::Any.new(channel)
          entry["account"] = YAML::Any.new(account) if account
          entry["peer"] = YAML::Any.new(peer) if peer
          entry["agent"] = YAML::Any.new(agent)
          bindings_node << mapping_to_any(entry)

          commit(raw, doc.to_yaml)
          Result.ok({
            "channel" => JSON::Any.new(channel),
            "account" => JSON::Any.new(account || "*"),
            "peer"    => JSON::Any.new(peer || "*"),
            "agent"   => JSON::Any.new(agent),
            "applied" => JSON::Any.new(true),
            "total"   => JSON::Any.new((existing.size + 1).to_i64),
          })
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # bindings.remove {channel, account?, agent}：删第一条三元组匹配。
        def remove(params : JSON::Any) : Result
          channel = required(params, "channel")
          agent = required(params, "agent")
          account = optional(params, "account")
          peer = optional(params, "peer")

          existing = @bindings.call
          target_index = find_binding_index(existing, channel, account, peer, agent)
          return Result.failure("binding not found: #{channel}/#{account || "*"} → #{agent}", 404) if target_index.nil?

          raw = read_config
          doc = parse_document(raw)
          bindings_node = ensure_bindings_array(doc)
          raise WriteFailure.new("bindings[#{target_index}] out of range") if target_index >= bindings_node.size
          bindings_node.delete_at(target_index)

          commit(raw, doc.to_yaml)
          Result.ok({
            "channel" => JSON::Any.new(channel),
            "account" => JSON::Any.new(account || "*"),
            "agent"   => JSON::Any.new(agent),
            "applied" => JSON::Any.new(true),
            "total"   => JSON::Any.new((existing.size - 1).to_i64),
          })
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # 配对等系统路径的 exact-peer 绑定写入（M10.3-WP4 #890）：与 create 同一
        # 校验与 reload 先验后换/原子落盘通道；已存在完全相同的四元组时幂等
        # 返回 applied=false，不重复追加，也不受同账号其它 peer 的三元组去重误伤。
        def ensure_exact(channel : String, account : String, peer : String, agent : String) : Result
          validate_channel_account(channel, account)
          validate_agent(agent)
          existing = @bindings.call
          if existing.any? { |b| b.channel == channel && b.account == account && b.peer == peer && b.agent == agent }
            return Result.ok({
              "channel"  => JSON::Any.new(channel),
              "account"  => JSON::Any.new(account),
              "peer"     => JSON::Any.new(peer),
              "agent"    => JSON::Any.new(agent),
              "applied"  => JSON::Any.new(false),
              "existing" => JSON::Any.new(true),
              "total"    => JSON::Any.new(existing.size.to_i64),
            } of String => JSON::Any)
          end

          raw = read_config
          doc = parse_document(raw)
          bindings_node = ensure_bindings_array(doc)
          entry = {} of String => YAML::Any
          entry["channel"] = YAML::Any.new(channel)
          entry["account"] = YAML::Any.new(account)
          entry["peer"] = YAML::Any.new(peer)
          entry["agent"] = YAML::Any.new(agent)
          bindings_node << mapping_to_any(entry)

          commit(raw, doc.to_yaml)
          Result.ok({
            "channel"  => JSON::Any.new(channel),
            "account"  => JSON::Any.new(account),
            "peer"     => JSON::Any.new(peer),
            "agent"    => JSON::Any.new(agent),
            "applied"  => JSON::Any.new(true),
            "existing" => JSON::Any.new(false),
            "total"    => JSON::Any.new((existing.size + 1).to_i64),
          } of String => JSON::Any)
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # 三元组（account/peer 省略 = 万能匹配）定位第一条匹配绑定。
        private def find_binding_index(existing : Array(::Sebas::Platform::Config::BindingConfig),
                                       channel : String, account : String?, peer : String?, agent : String) : Int32?
          existing.index do |b|
            b.channel == channel && b.agent == agent && (account.nil? || b.account == account) && (peer.nil? || b.peer == peer)
          end
        end

        # ---- 校验 ----

        # ---- 校验 ----

        private def required(params : JSON::Any, key : String) : String
          value = string_param(params, key)
          raise ArgumentError.new("#{key} is required") unless value
          value = value.strip
          raise ArgumentError.new("#{key} is required") if value.empty?
          value
        end

        private def optional(params : JSON::Any, key : String) : String?
          value = string_param(params, key)
          value.nil? || value.strip.empty? ? nil : value.strip
        end

        private def string_param(params : JSON::Any, key : String) : String?
          value = params[key]?
          value.try(&.as_s?)
        end

        # channel 必须在配置中且 account（显式给出时）存在于该渠道账号表。
        # 渠道容器查表：返回该渠道账号表（AccountBase 视角）或 nil（未知渠道）。
        private def channel_accounts_of(channel : String) : Array(::Sebas::Platform::Config::AccountBase)?
          channels = @channels.call
          containers = {
            "email"    => channels.email,
            "wecom"    => channels.wecom,
            "lark"     => channels.lark,
            "slack"    => channels.slack,
            "telegram" => channels.telegram,
            "tui"      => channels.tui,
            "dingtalk" => channels.dingtalk,
          }
          container = containers[channel]?
          container.nil? ? nil : container.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))
        end

        private def validate_channel_account(channel : String, account : String?) : Nil
          accounts = channel_accounts_of(channel)
          raise ArgumentError.new("unknown channel: #{channel}") if accounts.nil?
          return if account.nil? || account.empty?
          raise ArgumentError.new("account not found: #{channel}/#{account}") unless accounts.any?(&.id.==(account))
        end

        private def validate_agent(agent : String) : Nil
          raise ArgumentError.new("agent not found: #{agent}") unless @agents.call.has_key?(agent)
        end

        # ---- YAML 与落盘 ----

        private def read_config : String
          File.read(@config_path)
        rescue ex : ::File::Error
          raise WriteFailure.new("cannot read #{@config_path}: #{ex.message}")
        end

        private def parse_document(raw : String) : YAML::Any
          doc = YAML.parse(raw)
          raise WriteFailure.new("#{@config_path} root is not a YAML mapping") unless doc.as_h?
          doc
        rescue ex : YAML::ParseException
          raise WriteFailure.new("#{@config_path} is not valid YAML: #{ex.message}")
        end

        # bindings 段缺失 = 绑定列表为空（合法，见 TUI 零配置默认化）；此时补一个
        # 空列表节点。非列表的坏配置报 internal，不猜。
        private def ensure_bindings_array(doc : YAML::Any) : Array(YAML::Any)
          root = doc.as_h
          node = root[YAML::Any.new("bindings")]?
          if node.nil?
            created = YAML.parse("[]")
            root[YAML::Any.new("bindings")] = created
            return created.as_a
          end
          array = node.as_a?
          raise WriteFailure.new("bindings is not a YAML list") unless array
          array
        end

        private def mapping_to_any(pairs : Hash(String, YAML::Any)) : YAML::Any
          YAML::Any.new(pairs.to_h { |k, v| {YAML::Any.new(k), v} })
        end

        # 先验后换 + 原子落盘；写失败把配置引用拉回旧文本并报 internal。
        private def commit(old : String, candidate : String) : Nil
          reloaded = @reload.call(candidate)
          unless reloaded.accepted
            raise Rejected.new(reloaded.errors.empty? ? ["config reload rejected"] : reloaded.errors)
          end

          dir = @config_path.parent
          Dir.mkdir_p(dir)
          tmp = dir / ".#{@config_path.basename}.tmp"
          begin
            File.open(tmp, "w") do |file|
              file.print(candidate)
              file.flush
              file.fsync
            end
            File.rename(tmp, @config_path)
          rescue ex
            begin
              @reload.call(old)
            rescue ex
              Log.error { "bindings writer rollback failed: #{ex.message}" }
            end
            raise WriteFailure.new("failed to write #{@config_path}: #{ex.message}")
          end
        end
      end
    end
  end
end
