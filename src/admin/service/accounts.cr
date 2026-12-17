require "json"
require "yaml"
require "./result"
require "./accounts_pipeline"
require "./accounts_status_view"
require "../../channels/registry"
require "../../channels/common/account_events"
require "../../platform/config/schema"
require "../../platform/config/reload"
require "../../platform/keys/vault"
require "../../platform/supervisor/supervisor"
require "../../log"

# 账号命令服务（M8.8-WP1 #846，契约 accounts-admin-write.md §4–§6）。
#
# accounts 域的唯一语义实现：list/probe 是只读投影（配置为准，注册表补
# bound/health）；create/update/delete/enable/disable 走「候选 YAML → Loader
# 先验 → 原子写回 → 运行态变更（失败逆序回滚）」管线；rotate 迁移 M8.2 的既有
# 语义（vault 先写 + 内存凭据补丁 + 按配置 enabled 重建），source-only 改造与
# 存量明文迁移归 M8.8-WP3 #848，本类不提前实现。
#
# status 是运行期内省（M8.8-WP2 #847，§4.1）：health/bound 来自监督体双键
# 只读快照 + 适配器，token/限流来自渠道只读 API，last_error/last_success_at
# 来自进程内事件环；全部只读，不触发刷新/发送/探测，不落 SQLite，不返回任何
# token 或凭据值。
#
# 口径（§4/§5）：身份定位一律 `(channel, account_id)` 双键；读命令匿名，写命令
# 经 AUTH_REQUIRED 单点要求 token；凭据真值只进 vault，`credentials`/
# `credential_refs` 不接受客户端提交，回执、日志与错误永不回显凭据值；
# 未装配统一 501（由 Commands 的 setter 缺省保证）。
module Sebas
  module Admin
    module Service
      class AccountsService
        include ::Sebas::Admin::Service::ConfigWritePipeline
        include ::Sebas::Admin::Service::AccountsStatusView

        Log = Sebas::Log.for("admin.accounts")

        ACCOUNT_ID_RE = /\A[a-z0-9][a-z0-9_-]{0,63}\z/
        IDENTITY_KEYS = %w[channel account_id]
        # update 的归口字段：凭据走 rotate-credential，启停走 enable/disable，
        # 缺凭据许可是 create 的一次性语义——都不在 update 的字段白名单里。
        FORBIDDEN_UPDATE_KEYS = %w[credentials credential_refs allow_missing_credentials enabled]
        alias Reload = ::Sebas::Platform::Config::ReloadResult

        record Entry, channel : String, account_id : String, bound : Bool, health : String,
          last_event_at : String?, error : String?, address : String? = nil

        # channels/bindings 走取值 proc（热更新整根替换后恒为新快照，不用启动期
        # 的旧对象）；rebuild 由 gateway 注入（按渠道重建适配器）。
        def initialize(@config_path : Path,
                       @reload : Proc(String, Reload),
                       @channels : Proc(::Sebas::Platform::Config::Channels),
                       @bindings : Proc(Array(::Sebas::Platform::Config::BindingConfig)),
                       @registry : ::Sebas::Channels::Registry,
                       @supervisor : ::Sebas::Platform::Supervisor::Supervisor,
                       @vault : ::Sebas::Platform::Keys::Vault?,
                       @last_event_at : Proc(String, String, String?),
                       @rebuild : Proc(String, String, Nil))
        end

        # ---- 读命令（匿名）：list / probe 形状与 M8.2 一致 ----

        def list : Result
          Result.ok({"accounts" => JSON::Any.new(rows(probe: false))})
        end

        def probe : Result
          entries = CHANNELS.flat_map { |channel| channel_entries(channel) }
          entries.each { |entry| record_probe(entry) }
          Result.ok({"accounts" => JSON::Any.new(entries.map { |entry| row(entry, probe: true) })})
        end

        # health 映射：disabled（配置开关）> 绑定适配器健康 > missing（Q4 显式
        # 缺凭据账号，凭据待 rotate）> unbound。
        private def rows(probe : Bool) : Array(JSON::Any)
          CHANNELS.flat_map { |channel| channel_entries(channel) }.map { |entry| row(entry, probe) }
        end

        private def row(entry : Entry, probe : Bool) : JSON::Any
          error = entry.error
          if probe && error.nil?
            error = "not bound" unless entry.bound
            error = "unhealthy: #{entry.health}" if error.nil? && {"offline", "degraded"}.includes?(entry.health)
          end
          JSON::Any.new({
            "channel"       => JSON::Any.new(entry.channel),
            "account_id"    => JSON::Any.new(entry.account_id),
            "bound"         => JSON::Any.new(entry.bound),
            "health"        => JSON::Any.new(entry.health),
            "last_event_at" => JSON::Any.new(entry.last_event_at),
            "error"         => JSON::Any.new(error),
            "address"       => JSON::Any.new(entry.address),
          } of String => JSON::Any)
        end

        # probe 喂运行态事件环（M8.8-WP2 #847）：探测的成功/失败按行内既证
        # 记录（error 行失败；未绑定/离线退化为失败），不新增网络探测。
        private def record_probe(entry : Entry) : Nil
          if error = entry.error
            ::Sebas::Channels::Common::ACCOUNT_EVENTS.record(entry.channel, entry.account_id, "probe", false, error)
          elsif !entry.bound
            ::Sebas::Channels::Common::ACCOUNT_EVENTS.record(entry.channel, entry.account_id, "probe", false, "not bound")
          elsif {"offline", "degraded"}.includes?(entry.health)
            ::Sebas::Channels::Common::ACCOUNT_EVENTS.record(entry.channel, entry.account_id, "probe", false, "unhealthy: #{entry.health}")
          else
            ::Sebas::Channels::Common::ACCOUNT_EVENTS.record(entry.channel, entry.account_id, "probe", true, nil)
          end
        end

        private def channel_entries(channel : String) : Array(Entry)
          channel_accounts(channel).map do |account|
            bound = @registry.find(channel, account.id)
            health = if !account.enabled?
                       "disabled"
                     elsif bound
                       bound.health
                     elsif !account.credentials_complete?
                       "missing"
                     else
                       "unbound"
                     end
            Entry.new(channel, account.id, !bound.nil?, health,
              @last_event_at.call(channel, account.id), account.enabled? ? nil : "disabled",
              address_of(channel, account))
          end
        end

        # 四渠道账号投影为基类列表（list/probe 只读 id/凭据齐备性，够用）。
        private def channel_accounts(channel : String) : Array(::Sebas::Platform::Config::AccountBase)
          channels = @channels.call
          case channel
          when "email" then channels.email.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "wecom" then channels.wecom.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "lark"  then channels.lark.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "slack" then channels.slack.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          else              [] of ::Sebas::Platform::Config::AccountBase
          end
        end

        # ---- accounts.create（Q4）：落配置不接凭据，不启动适配器 ----

        def create(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          unless ACCOUNT_ID_RE.matches?(account_id)
            return Result.invalid("invalid account_id '#{account_id}': must match #{ACCOUNT_ID_RE.inspect}")
          end
          # Q4：凭据与引用都不接受——凭据补齐只走 rotate-credential（WP3 起 source-only）。
          %w[credentials credential_refs].each do |key|
            return Result.invalid("#{key} is not accepted by accounts.create (use accounts.rotate-credential)") if param_present?(params, key)
          end
          unknown = unknown_fields(params, IDENTITY_KEYS + channel_fields(channel))
          return Result.invalid("unknown fields: #{unknown.join(", ")}") unless unknown.empty?

          return conflict_account(channel, account_id) if find_account(channel, account_id)

          raw = read_config
          doc = parse_document(raw)
          accounts_node = ensure_accounts_list(doc, channel)
          accounts_node << account_node(channel, account_id, params)
          reloaded = commit(raw, doc.to_yaml)
          receipt(channel, account_id, reloaded, "missing")
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # ---- accounts.update：身份与凭据字段拒绝，仅白名单字段可变 ----

        # 校验闸按契约逐条分流，每个分支即一条验收口径（Commands.call 同款先例）。
        # ameba:disable Metrics/CyclomaticComplexity
        def update(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account

          # 身份字段出现且不同才是「改」；相同值视为无改动放行。
          IDENTITY_KEYS.each do |key|
            value = string_param(params, key)
            current = key == "channel" ? channel : account_id
            if value && value != current
              return Result.invalid("#{key} cannot be changed (accounts.update targets #{channel}/#{account_id})")
            end
          end
          forbidden = FORBIDDEN_UPDATE_KEYS.select { |key| param_present?(params, key) }
          return Result.invalid("forbidden fields for accounts.update: #{forbidden.join(", ")}") unless forbidden.empty?
          unknown = unknown_fields(params, IDENTITY_KEYS + channel_fields(channel))
          return Result.invalid("unknown fields: #{unknown.join(", ")}") unless unknown.empty?

          raw = read_config
          doc = parse_document(raw)
          mapping = find_account_node(doc, channel, account_id)
          raise WriteFailure.new("channels.#{channel}.accounts entry '#{account_id}' is not a YAML mapping") unless mapping
          apply_patch(mapping, channel, params)
          reloaded = commit(raw, doc.to_yaml)

          # 仅当账号启用且已装配时重建（装配输入可能变化；disabled 账号等 enable）。
          current = find_account(channel, account_id)
          @rebuild.call(channel, account_id) if current && current.enabled? && !@registry.find(channel, account_id).nil?
          receipt(channel, account_id, reloaded)
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # ---- accounts.delete：显式绑定引用 conflict；摘除走双键 drain ----

        def delete(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          return not_found_account(channel, account_id) unless find_account(channel, account_id)

          references = @bindings.call.select { |ref| ref.channel == channel && ref.account == account_id }
          unless references.empty?
            rows = references.map do |ref|
              JSON::Any.new({
                "agent"   => JSON::Any.new(ref.agent),
                "channel" => JSON::Any.new(ref.channel),
                "account" => JSON::Any.new(ref.account),
              } of String => JSON::Any)
            end
            return Result.new(409, {"referenced_by" => JSON::Any.new(rows)},
              "conflict: account is referenced by bindings (see referenced_by)")
          end

          raw = read_config
          doc = parse_document(raw)
          accounts_node = find_accounts_node(doc, channel)
          raise WriteFailure.new("channels.#{channel}.accounts is not a YAML array") unless accounts_node
          accounts_node.reject! do |entry_node|
            entry_node.as_h?.try { |mapping| mapping[YAML::Any.new("id")]?.try(&.as_s?) } == account_id
          end
          reloaded = commit(raw, doc.to_yaml)

          # 运行态摘除（双键 + 协作式 drain）；失败逆序恢复配置并重载，不谎报成功。
          begin
            @registry.remove(channel, account_id)
            @supervisor.remove_account(channel, account_id)
          rescue ex
            rollback_to(old_text: raw)
            raise WriteFailure.new("failed to detach adapter for #{channel}/#{account_id}: #{ex.message}")
          end
          warnings = ["vault namespace keyring:#{channel}/#{account_id}/* is not cleaned automatically"]
          # 运行态事件环回收（M8.8-WP2 #847）：账号注销后环条目一并清空。
          ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear(channel, account_id)
          receipt(channel, account_id, reloaded, "deleted", warnings)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # ---- accounts.enable / disable：写配置开关，经热更新管线生效（Q5）----

        def enable(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account

          # 凭据缺失 → precondition_failed 且配置不动（§4.2）；Q4 账号补齐凭据后
          # 才能启用。已启用且在册 = 无变更成功。
          return precondition(channel, account_id) unless account.credentials_complete?
          if account.enabled? && !@registry.find(channel, account_id).nil?
            return Result.ok({"channel" => JSON::Any.new(channel), "account_id" => JSON::Any.new(account_id),
                              "applied" => JSON::Any.new(false)} of String => JSON::Any)
          end

          raw = read_config
          doc = parse_document(raw)
          set_enabled_flag(doc, channel, account_id, true)
          reloaded = commit(raw, doc.to_yaml)
          # 重建即注册；同凭据冲突的 park 仍由监督体判定（Q5：enable 重建后
          # supervisor.register 成功路径会清自己的 parked 陈旧态）。
          @rebuild.call(channel, account_id)
          Log.info { "channel account enabled (channel=#{channel}, account=#{account_id}#{user_tag(channel, account_id)})" }
          receipt(channel, account_id, reloaded)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # ---- accounts.get：单账号事实面板（只读，凭据只给引用名不回显值）----

        # 回执字段按渠道逐项填充（email 展开.smtp 五件），分支即字段，不并块。
        # ameba:disable Metrics/CyclomaticComplexity
        def get(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account

          bound_adapter = @registry.find(channel, account.id)
          health = if !account.enabled?
                     "disabled"
                   elsif bound_adapter
                     bound_adapter.health
                   elsif !account.credentials_complete?
                     "missing"
                   else
                     "unbound"
                   end
          last_event = @last_event_at.call(channel, account.id)
          address = address_of(channel, account) || @vault.try(&.get(channel, account.id, "user"))
          payload = {
            "channel"         => JSON::Any.new(channel),
            "account_id"      => JSON::Any.new(account.id),
            "address"         => JSON::Any.new(address),
            "bound"           => JSON::Any.new(!bound_adapter.nil?),
            "health"          => JSON::Any.new(health),
            "last_event_at"   => JSON::Any.new(last_event),
            "platform"        => JSON::Any.new(nil),
            "receive"         => JSON::Any.new(nil),
            "smtp_host"       => JSON::Any.new(nil),
            "smtp_port"       => JSON::Any.new(nil),
            "smtp_tls"        => JSON::Any.new(nil),
            "credential_refs" => JSON::Any.new([] of JSON::Any),
          } of String => JSON::Any
          if email = account.as?(::Sebas::Platform::Config::EmailAccount)
            smtp = email.smtp
            payload["platform"] = JSON::Any.new(email.platform) if email.platform
            payload["receive"] = JSON::Any.new(email.receive)
            payload["smtp_host"] = JSON::Any.new(smtp.try(&.host)) if smtp.try(&.host)
            payload["smtp_port"] = JSON::Any.new(smtp.try(&.port).to_i64) if smtp
            payload["smtp_tls"] = JSON::Any.new(smtp.try(&.tls)) if smtp.try(&.tls)
            payload["credential_refs"] = JSON::Any.new(email.credential_refs.keys.sort!.map { |name| JSON::Any.new(name) })
          end
          Result.ok(payload)
        end

        # 展示用身份地址（非秘密）：email 渠道取收发地址 credentials["user"]；
        # 其他渠道无统一地址形态，保持 nil（诚实缺省，不造示意值）。
        private def address_of(channel : String, account : ::Sebas::Platform::Config::AccountBase) : String?
          return unless channel == "email"
          addr = account.as?(::Sebas::Platform::Config::EmailAccount).try(&.credentials["user"]?)
          addr.nil? || addr.empty? ? nil : addr
        end

        # 日志里账号标识旁附掩码邮箱（email 渠道，非秘密）；非邮箱渠道返回空串。
        private def user_tag(channel : String, account_id : String) : String
          masked = find_account(channel, account_id).as?(::Sebas::Platform::Config::EmailAccount).try(&.masked_user)
          masked && masked != "-" ? ", user=#{masked}" : ""
        end

        def disable(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account
          if !account.enabled? && @registry.find(channel, account_id).nil?
            return Result.ok({"channel" => JSON::Any.new(channel), "account_id" => JSON::Any.new(account_id),
                              "applied" => JSON::Any.new(false)} of String => JSON::Any)
          end

          raw = read_config
          doc = parse_document(raw)
          set_enabled_flag(doc, channel, account_id, false)
          reloaded = commit(raw, doc.to_yaml)
          # 协作式停止：先摘注册表（出站不再命中），再交监督体 drain；不删凭据。
          begin
            @registry.remove(channel, account_id)
            @supervisor.remove_account(channel, account_id)
          rescue ex
            rollback_to(old_text: raw)
            raise WriteFailure.new("failed to drain adapter for #{channel}/#{account_id}: #{ex.message}")
          end
          Log.info { "channel account disabled (channel=#{channel}, account=#{account_id}#{user_tag(channel, account_id)})" }
          receipt(channel, account_id, reloaded, "disabled")
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # ---- accounts.rotate-credential：M8.2 既有语义（WP1 迁移，WP3 改造）----

        def rotate(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account

          name = string_param(params, "name")
          return Result.invalid("name is required") if name.nil? || name.empty?
          # secret 不 strip：凭据值可能与首尾空白字符语义相关，只拦空串。
          secret = params.as_h?.try(&.["secret"]?).try(&.as_s?)
          return Result.invalid("secret is required") if secret.nil? || secret.strip.empty?

          vault = @vault
          return Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500) if vault.nil?
          begin
            vault.set(channel, account_id, name, secret)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            # 回执只带定位与错误类名，异常文本可能含实现细节；凭据值永不出现。
            Log.debug { "rotate '#{channel}/#{account_id}/#{name}': vault set failed (#{ex.class.name})" }
            return Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500)
          end

          # 内存凭据补丁（M8.2 语义）：明文账号不经落盘即让新值在重建后生效；
          # 引用账号本就按命名空间读 vault。配置真值不改盘（迁移事务归 WP3）。
          apply_rotated_credential(channel, account_id, name, secret)
          # disabled 账号不启动；凭据已可用，enable 后随重建生效。
          @rebuild.call(channel, account_id) if account.enabled?
          Result.ok({"channel" => JSON::Any.new(channel), "account_id" => JSON::Any.new(account_id),
                     "name" => JSON::Any.new(name), "applied" => JSON::Any.new(true),
                     "status" => JSON::Any.new("rotated")} of String => JSON::Any)
        rescue ex : ::Exception
          Result.failure("rotate failed: #{ex.message}", 409)
        end

        private def apply_rotated_credential(channel : String, account_id : String, name : String, secret : String) : Nil
          # 内存凭据补丁按渠道分派到具体子类（credentials 字典在子类上，
          # AccountBase 没有该字段——与 M8.2 rotate 同一约束）。
          case channel
          when "email"
            if account = find_account(channel, account_id).as?(::Sebas::Platform::Config::EmailAccount)
              account.credentials[name] = secret
            end
          when "wecom"
            if account = find_account(channel, account_id).as?(::Sebas::Platform::Config::WecomAccount)
              account.credentials[name] = secret
            end
          when "lark"
            if account = find_account(channel, account_id).as?(::Sebas::Platform::Config::LarkAccount)
              account.credentials[name] = secret
            end
          when "slack"
            if account = find_account(channel, account_id).as?(::Sebas::Platform::Config::SlackAccount)
              account.credentials[name] = secret
            end
          end
        end
      end
    end
  end
end
