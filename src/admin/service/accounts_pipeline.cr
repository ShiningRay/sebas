require "json"
require "yaml"
require "./result"
require "../../platform/config/reload"
require "../../log"

# 账号命令服务的配置写管线与小工具（M8.8-WP1 #846；accounts-admin-write.md §6）。
#
# 只含纯机制：候选 YAML 编辑 → Loader 先验后换 → 原子写回 → 失败逆序回滚；
# 与 providers_writer 同一套顺序语义，不承载 accounts 命令语义（见 accounts.cr）。
# include 进 AccountsService，方法可见性按模块内 private。
module Sebas
  module Admin
    module Service
      module ConfigWritePipeline
        # 账号面五渠道（M8.8 契约 §4 + Telegram 管理面并入，2026-12-23）；
        # pipeline 的 unknown_channel 与服务类共用。tui 是本地渠道不在此列。
        CHANNELS = %w[email wecom lark slack telegram]

        alias Reload = ::Sebas::Platform::Config::ReloadResult

        # 管线机制异常：候选被 Loader 拒（Rejected，400）与写/应用失败（WriteFailure，internal）。
        class Rejected < ::Exception
          getter errors : Array(String)

          def initialize(@errors : Array(String))
            super(@errors.join("; "))
          end
        end

        class WriteFailure < ::Exception; end

        # ---- 写管线：候选 YAML → 先验后换 → 原子写回（失败逆序回滚）----

        # 先验后换 → 原子写回；候选被拒（Loader 校验失败）时进程内配置与文件都不动。
        private def commit(old : String, candidate : String) : Reload
          reloaded = @reload.call(candidate)
          raise Rejected.new(reloaded.errors) unless reloaded.accepted
          begin
            write_atomic(candidate)
          rescue ex
            reload_ignoring_errors(old)
            raise WriteFailure.new("failed to write #{@config_path}: #{ex.message}")
          end
          reloaded
        end

        # 运行态应用失败：逆序恢复旧配置（写回 + 重载）；旧运行态恢复也失败时
        # 只记日志，回执按失败报（§6，不谎报成功）。
        private def rollback_to(old_text : String) : Nil
          begin
            write_atomic(old_text)
          rescue ex
            Log.error { "accounts rollback write failed: #{ex.message}" }
          end
          reload_ignoring_errors(old_text)
        end

        private def reload_ignoring_errors(text : String) : Nil
          @reload.call(text)
        rescue ex
          Log.error { "accounts rollback reload failed: #{ex.message}" }
        end

        private def write_atomic(text : String) : Nil
          dir = @config_path.parent
          Dir.mkdir_p(dir)
          tmp = dir / ".#{@config_path.basename}.tmp"
          File.open(tmp, "w") do |file|
            file.print(text)
            file.flush
            file.fsync
          end
          File.rename(tmp, @config_path)
        end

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

        # channels.<channel>.accounts 列表：逐层补建缺失层（与 setup 同口径）。
        private def ensure_accounts_list(doc : YAML::Any, channel : String) : Array(YAML::Any)
          root = doc.as_h
          channels = ensure_mapping(root, "channels")
          section = ensure_mapping(channels, channel)
          node = section[YAML::Any.new("accounts")]?
          if node.nil?
            created = [] of YAML::Any
            section[YAML::Any.new("accounts")] = YAML::Any.new(created)
            return created
          end
          list = node.as_a?
          raise WriteFailure.new("channels.#{channel}.accounts is not a YAML list") unless list
          list
        end

        private def find_accounts_node(doc : YAML::Any, channel : String) : Array(YAML::Any)?
          root = doc.as_h?
          return unless root
          channels = root[YAML::Any.new("channels")]?.try(&.as_h?)
          return unless channels
          section = channels[YAML::Any.new(channel)]?.try(&.as_h?)
          return unless section
          section[YAML::Any.new("accounts")]?.try(&.as_a?)
        end

        private def find_account_node(doc : YAML::Any, channel : String, account_id : String) : Hash(YAML::Any, YAML::Any)?
          find_accounts_node(doc, channel).try do |nodes|
            nodes.find do |entry_node|
              entry_node.as_h?.try { |mapping| mapping[YAML::Any.new("id")]?.try(&.as_s?) } == account_id
            end
          end.try(&.as_h?)
        end

        private def ensure_mapping(parent : Hash(YAML::Any, YAML::Any), key : String) : Hash(YAML::Any, YAML::Any)
          node = parent[YAML::Any.new(key)]?
          if node.nil?
            created = YAML.parse("{}")
            parent[YAML::Any.new(key)] = created
            return created.as_h
          end
          mapping = node.as_h?
          raise WriteFailure.new("#{key} is not a YAML mapping") unless mapping
          mapping
        end

        # create 的初始账号节点：id + allow_missing_credentials（Q4）+ 白名单字段。
        private def account_node(channel : String, account_id : String, params : JSON::Any) : YAML::Any
          node = {} of YAML::Any => YAML::Any
          node[YAML::Any.new("id")] = YAML::Any.new(account_id)
          node[YAML::Any.new("allow_missing_credentials")] = YAML::Any.new(true)
          channel_fields(channel).each do |name|
            value = params.as_h[name]?
            next if value.nil?
            # create 传空串 / null 的 display_name 视同未配置（与 update 清除同口径）。
            if name == "display_name" && (value.raw.nil? || value.as_s?.try(&.strip.empty?))
              next
            end
            node[YAML::Any.new(name)] = json_to_yaml(value)
          end
          YAML.parse(node.to_yaml)
        end

        private def apply_patch(mapping : Hash(YAML::Any, YAML::Any), channel : String, params : JSON::Any) : Nil
          channel_fields(channel).each do |name|
            value = params.as_h[name]?
            next if value.nil?
            # display_name 是可选纯展示字段：update 传空串 / null 表示清除（落盘删键）。
            if name == "display_name" && (value.raw.nil? || value.as_s?.try(&.strip.empty?))
              mapping.delete(YAML::Any.new("display_name"))
              next
            end
            mapping[YAML::Any.new(name)] = json_to_yaml(value)
          end
        end

        private def json_to_yaml(value : JSON::Any) : YAML::Any
          case
          when text = value.as_s?     then YAML::Any.new(text)
          when number = value.as_i64? then YAML::Any.new(number)
          when flag = value.as_bool?  then YAML::Any.new(flag)
          when float = value.as_f?    then YAML::Any.new(float)
          when array = value.as_a?    then YAML::Any.new(array.map { |item| json_to_yaml(item) })
          when hash = value.as_h?
            mapped = {} of YAML::Any => YAML::Any
            hash.each { |key, item| mapped[YAML::Any.new(key)] = json_to_yaml(item) }
            YAML::Any.new(mapped)
          else
            raise WriteFailure.new("unsupported config value type")
          end
        end

        private def set_enabled_flag(doc : YAML::Any, channel : String, account_id : String, enabled : Bool) : Nil
          mapping = find_account_node(doc, channel, account_id)
          raise WriteFailure.new("channels.#{channel}.accounts entry '#{account_id}' is not a YAML mapping") unless mapping
          if enabled
            # enabled 缺省即 true：写回显式值，语义与缺省一致但落盘可见。
            mapping[YAML::Any.new("enabled")] = YAML::Any.new(true)
          else
            mapping[YAML::Any.new("enabled")] = YAML::Any.new(false)
          end
        end

        # ---- 定位与小工具 ----

        private def find_account(channel : String, account_id : String) : ::Sebas::Platform::Config::AccountBase?
          channel_accounts(channel).find(&.id.==(account_id))
        end

        private def target(params : JSON::Any) : {String, String}
          hash = params.as_h?
          raise ArgumentError.new("channel and account_id are required") unless hash
          channel = string_param(params, "channel")
          account_id = string_param(params, "account_id")
          raise ArgumentError.new("channel and account_id are required") if channel.nil? || channel.empty? || account_id.nil? || account_id.empty?
          {channel, account_id}
        end

        # IPC 帧信封键（#896）：`type` 是纯控制键；`id` 是请求关联键，且
        # approvals.approve|deny 的审批 id 与帧 id 同字段（09-admin-protocol.md
        # §9.2 既有约定；processes.terminate 用 process_id 规避复用是同款教训）。
        # 信封键不属于业务参数——IPC 路径 `service_response` 把整帧 data 当
        # params，闭集校验若把它们计入 unknown，create/rotate/update 经 IPC/CLI
        # 全部误拒（HTTP 直连不带信封键，行为不变）。键也无消费者：account_node /
        # apply_patch 只读白名单键，放行不产生落盘副作用。
        ENVELOPE_KEYS = %w[type id]

        private def unknown_fields(params : JSON::Any, allowed : Array(String)) : Array(String)
          hash = params.as_h?
          return [] of String unless hash
          hash.keys.reject { |key| allowed.includes?(key) || ENVELOPE_KEYS.includes?(key) }
        end

        # 各渠道可写的非标识字段（凭据与启停开关不在内，见 FORBIDDEN_UPDATE_KEYS）。
        private def channel_fields(channel : String) : Array(String)
          fields = case channel
                   when "email" then ["platform", "receive", "smtp"]
                   when "wecom" then ["mode", "callback_path", "api_base_url"]
                   when "lark"  then ["platform", "receive"]
                   when "slack" then ["api_base_url"]
                     # Telegram（M10.2-WP6 #880 凭据三形态）：非秘密身份字段可写；
                     # 凭据仍只走 rotate-credential（source-only）。
                   when "telegram" then ["bot_username", "api_base_url"]
                   else                 [] of String
                   end
          # 账号展示别名（M11-WP4 #930）：所有渠道通用的可选纯展示字段。
          fields + ["display_name"]
        end

        private def receipt(channel : String, account_id : String, reloaded : Reload,
                            health : String? = nil, warnings : Array(String) = [] of String) : Result
          payload = {
            "channel"          => JSON::Any.new(channel),
            "account_id"       => JSON::Any.new(account_id),
            "applied"          => JSON::Any.new(true),
            "restart_required" => JSON::Any.new(reloaded.restart_required.map { |item| JSON::Any.new(item) }),
            "degraded"         => JSON::Any.new(reloaded.degraded.map { |item| JSON::Any.new(item) }),
            "warnings"         => JSON::Any.new(warnings.map { |item| JSON::Any.new(item) }),
          } of String => JSON::Any
          payload["health"] = JSON::Any.new(health) if health
          Result.ok(payload)
        end

        private def string_param(params : JSON::Any, key : String) : String?
          value = params.as_h?.try(&.[key]?)
          return unless value
          text = value.as_s?
          raise ArgumentError.new("#{key} must be a string") unless text
          text.strip
        end

        private def param_present?(params : JSON::Any, key : String) : Bool
          params.as_h?.try(&.has_key?(key)) || false
        end

        private def unknown_channel(channel : String) : Result
          Result.invalid("unknown channel: #{channel} (supported: #{CHANNELS.join("/")})")
        end

        private def not_found_account(channel : String, account_id : String) : Result
          Result.failure("not_found: account '#{channel}/#{account_id}'", 404)
        end

        private def conflict_account(channel : String, account_id : String) : Result
          Result.failure("conflict: account '#{channel}/#{account_id}' already exists", 409)
        end

        private def precondition(channel : String, account_id : String) : Result
          Result.failure("precondition_failed: account '#{channel}/#{account_id}' has incomplete credentials (rotate-credential first)", 412)
        end
      end
    end
  end
end
