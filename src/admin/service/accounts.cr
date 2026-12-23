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
# 先验 → 原子写回 → 运行态变更（失败逆序回滚）」管线；rotate 是 source-only
# 轮换（M8.8-WP3 #848，§4.3）：只接受来源（file/env/stdin）不接受明文载荷，
# 已迁移账号只写 vault 不改配置，存量明文账号首次 rotate 在同一配置写事务内
# 整组迁 `credential_refs`（vault 先写，任一步失败配置与 vault 都回滚）。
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
          last_event_at : String?, error : String?, address : String? = nil,
          display_name : String? = nil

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
            "display_name"  => JSON::Any.new(entry.display_name),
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
              address_of(channel, account), account.display_name)
          end
        end

        # 四渠道账号投影为基类列表（list/probe 只读 id/凭据齐备性，够用）。
        private def channel_accounts(channel : String) : Array(::Sebas::Platform::Config::AccountBase)
          channels = @channels.call
          case channel
          when "email"    then channels.email.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "wecom"    then channels.wecom.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "lark"     then channels.lark.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "slack"    then channels.slack.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          when "telegram" then channels.telegram.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
          else                 [] of ::Sebas::Platform::Config::AccountBase
          end
        end

        # ---- accounts.create（Q4）：默认落配置不接凭据；Telegram 可带 bot_token
        # 一步创建（写入 vault + credential_refs，不把明文放进 YAML）----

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
          allowed = IDENTITY_KEYS + channel_fields(channel)
          allowed += ["bot_token"] if channel == "telegram"
          unknown = unknown_fields(params, allowed)
          return Result.invalid("unknown fields: #{unknown.join(", ")}") unless unknown.empty?

          return conflict_account(channel, account_id) if find_account(channel, account_id)

          token = telegram_create_token(channel, params)
          token ? create_with_initial_token(channel, account_id, params, token) : create_missing_credential_account(channel, account_id, params)
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # Telegram 手工创建（BotFather bot_token）：与 providers.create 的
        # api_key 同口径，token 只在认证 HTTP 请求体里流转一次。取空串仍 invalid。
        private def telegram_create_token(channel : String, params : JSON::Any) : String?
          return unless channel == "telegram" && param_present?(params, "bot_token")
          token = string_param(params, "bot_token")
          raise ArgumentError.new("bot_token must not be empty") if token.nil? || token.empty?
          token
        end

        private def create_missing_credential_account(channel : String, account_id : String, params : JSON::Any) : Result
          raw = read_config
          doc = parse_document(raw)
          accounts_node = ensure_accounts_list(doc, channel)
          accounts_node << account_node(channel, account_id, params)
          reloaded = commit(raw, doc.to_yaml)
          receipt(channel, account_id, reloaded, "missing")
        end

        # 先写 vault 再提交配置：vault 写入失败配置不动；Loader 拒绝或写盘失败
        # 恢复 vault 快照（先于配置），成功则确保适配器重建/启动并如实回报 health。
        private def create_with_initial_token(channel : String, account_id : String,
                                              params : JSON::Any, token : String) : Result
          stored = store_initial_token(channel, account_id, token)
          return stored if stored.is_a?(Result)
          vault, previous = stored

          raw = read_config
          doc = parse_document(raw)
          accounts_node = ensure_accounts_list(doc, channel)
          accounts_node << initial_token_account_node(channel, account_id, params)
          begin
            reloaded = commit(raw, doc.to_yaml)
          rescue ex : Rejected
            restore_vault_entry(vault, channel, account_id, "bot_token", previous)
            return Result.invalid(ex.errors.join("; "))
          rescue ex : WriteFailure
            restore_vault_entry(vault, channel, account_id, "bot_token", previous)
            return Result.failure("internal: #{ex.message}")
          end
          finish_initial_token_create(channel, account_id, reloaded)
        end

        private def store_initial_token(channel : String, account_id : String,
                                        token : String) : {::Sebas::Platform::Keys::Vault, String?} | Result
          vault = @vault
          return Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500) if vault.nil?
          previous = vault.get(channel, account_id, "bot_token")
          vault.set(channel, account_id, "bot_token", token)
          {vault, previous}
        rescue ex : ::Sebas::Platform::Keys::VaultError
          Log.debug { "create '#{channel}/#{account_id}/bot_token': vault access failed (#{ex.class.name})" }
          Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500)
        end

        private def initial_token_account_node(channel : String, account_id : String, params : JSON::Any) : YAML::Any
          mapping = account_node(channel, account_id, params).as_h
          mapping.delete(YAML::Any.new("allow_missing_credentials"))
          refs = {} of YAML::Any => YAML::Any
          refs[YAML::Any.new("bot_token")] = YAML::Any.new(
            ::Sebas::Platform::Keys::CredentialRef.new(channel, account_id, "bot_token").to_s)
          mapping[YAML::Any.new("credential_refs")] = YAML::Any.new(refs)
          YAML::Any.new(mapping)
        end

        private def finish_initial_token_create(channel : String, account_id : String, reloaded : Reload) : Result
          if @registry.find(channel, account_id).nil?
            begin
              @rebuild.call(channel, account_id)
            rescue ex
              return Result.failure("account created but adapter rebuild failed (#{ex.class.name})", 409)
            end
          end
          bound = @registry.find(channel, account_id)
          receipt(channel, account_id, reloaded, bound ? bound.health : "unbound")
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
            "display_name"    => JSON::Any.new(account.display_name),
            "address"         => JSON::Any.new(address),
            "bound"           => JSON::Any.new(!bound_adapter.nil?),
            "health"          => JSON::Any.new(health),
            "last_event_at"   => JSON::Any.new(last_event),
            "platform"        => JSON::Any.new(nil),
            "receive"         => JSON::Any.new(nil),
            "smtp_host"       => JSON::Any.new(nil),
            "smtp_port"       => JSON::Any.new(nil),
            "smtp_tls"        => JSON::Any.new(nil),
            "bot_username"    => JSON::Any.new(nil),
            "api_base_url"    => JSON::Any.new(nil),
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
          if telegram = account.as?(::Sebas::Platform::Config::TelegramAccount)
            username = telegram.bot_username.strip
            payload["bot_username"] = JSON::Any.new(username) unless username.empty?
            payload["api_base_url"] = JSON::Any.new(telegram.api_base_url) if telegram.api_base_url
            payload["credential_refs"] = JSON::Any.new(telegram.credential_refs.keys.sort!.map { |name| JSON::Any.new(name) })
          end
          Result.ok(payload)
        end

        # 展示用身份地址（非秘密）：email 渠道取收发地址 credentials["user"]；
        # telegram 取 bot_username；其他渠道无统一地址形态，保持 nil
        # （诚实缺省，不造示意值）。
        private def address_of(channel : String, account : ::Sebas::Platform::Config::AccountBase) : String?
          case channel
          when "email"
            addr = account.as?(::Sebas::Platform::Config::EmailAccount).try(&.credentials["user"]?)
            addr.nil? || addr.empty? ? nil : addr
          when "telegram"
            username = account.as?(::Sebas::Platform::Config::TelegramAccount).try(&.bot_username)
            username.nil? || username.strip.empty? ? nil : username.strip
          end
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

        # ---- accounts.rotate-credential：source-only（WP3 #848，§4.3）----

        # 载荷 {channel, account_id, name, source}；stdin 值经 IPC 可信通道随
        # `stdin_value` 传入（HTTP 层拒收，见 http/server.cr 守卫）。
        def rotate(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account

          name = validated_rotate_name(params, account, channel, account_id)
          value = resolve_source_value(params)
          vault = @vault
          # vault 不可用 fail-closed：任何路径都不产生半态。
          return Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500) if vault.nil?

          # 形态判定以 YAML 节点（配置真值）为准：运行时 credentials 字典是
          # 「明文 + refs 解析值」的合并结果，不能当迁移判据。
          raw = read_config
          doc = parse_document(raw)
          mapping = find_account_node(doc, channel, account_id)
          raise WriteFailure.new("channels.#{channel}.accounts entry '#{account_id}' is not a YAML mapping") unless mapping
          plaintext = yaml_node_plaintext(channel, mapping)
          refs = mapping[YAML::Any.new("credential_refs")]?.try(&.as_h?)

          if plaintext.empty? && !refs.nil? && !refs.empty?
            return rotate_refs_only(vault, channel, account_id, name, value, account)
          end
          rotate_with_config_write(vault, channel, account_id, name, value, raw, doc, mapping,
            plaintext, migrated: !plaintext.empty?)
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # name 严格校验（§4.3）：只收该渠道/形态当前需要的凭据名（与 loader/
        # gateway 共用 required_credential_groups 单点）；Q3 的明文载荷显式
        # 拒绝也在此分流（v0.6.0 未发布，无兼容分支）。
        private def validated_rotate_name(params : JSON::Any, account : ::Sebas::Platform::Config::AccountBase,
                                          channel : String, account_id : String) : String
          if param_present?(params, "secret")
            raise ArgumentError.new("secret is not accepted: rotate-credential takes 'source', not a plaintext value")
          end
          name = string_param(params, "name")
          raise ArgumentError.new("name is required") if name.nil? || name.empty?
          groups = account.required_credential_groups.flatten
          allowed = groups.uniq
          unless allowed.includes?(name)
            raise ArgumentError.new("unknown credential name '#{name}' for #{channel}/#{account_id} (accepted: #{allowed.join(", ")})")
          end
          name
        end

        # 来源解析（§4.3）：file/env 由 gateway 就地读取；stdin 的值由本地 CLI
        # 经 IPC 可信通道随 `stdin_value` 传入。校验失败 typed invalid；读取
        # 错误只给定位，不回显内容。
        private def resolve_source_value(params : JSON::Any) : String
          hash = params.as_h?
          source = hash.try(&.["source"]?).try(&.as_h?)
          raise ArgumentError.new("source is required: {kind: file|env|stdin}") unless source
          kind = source["kind"]?.try(&.as_s?)
          stdin_value = hash.try(&.["stdin_value"]?)
          if stdin_value && kind != "stdin"
            raise ArgumentError.new("stdin_value is only valid with source kind 'stdin'")
          end
          case kind
          when "file"  then file_source_value(source)
          when "env"   then env_source_value(source)
          when "stdin" then stdin_source_value(stdin_value)
          else
            raise ArgumentError.new("unknown source kind (accepted: file/env/stdin)")
          end
        end

        # file 来源：gateway 本机可读文件；尾随换行去掉（与 stdin 口径一致）。
        private def file_source_value(source : Hash(String, JSON::Any)) : String
          raise ArgumentError.new("unknown source fields for kind 'file'") unless source.keys.sort! == %w[kind path]
          path = source["path"]?.try(&.as_s?)
          raise ArgumentError.new("source.file requires a non-empty path") if path.nil? || path.strip.empty?
          begin
            value = File.read(path).chomp
          rescue ex : ::File::Error
            raise ArgumentError.new("source file not readable: #{path} (#{ex.class.name})")
          end
          raise ArgumentError.new("source file is empty: #{path}") if value.empty?
          value
        end

        # env 来源：读 gateway 进程环境变量。
        private def env_source_value(source : Hash(String, JSON::Any)) : String
          raise ArgumentError.new("unknown source fields for kind 'env'") unless source.keys.sort! == %w[kind name]
          env_name = source["name"]?.try(&.as_s?)
          raise ArgumentError.new("source.env requires a non-empty name") if env_name.nil? || env_name.strip.empty?
          value = ENV[env_name]?
          raise ArgumentError.new("environment variable '#{env_name}' is not set or empty") if value.nil? || value.empty?
          value
        end

        # stdin 来源：值只来自 IPC 可信通道的 stdin_value 字段。
        private def stdin_source_value(stdin_value : JSON::Any?) : String
          value = stdin_value.try(&.as_s?)
          raise ArgumentError.new("stdin source requires the value via the local CLI channel (stdin_value)") if value.nil? || value.empty?
          value
        end

        # 已迁移账号（引用在、明文无）：只写 vault、不改配置；内存补丁让重建
        # 取到新值（M8.2 既有语义），disabled 账号不启动（§4.3）。
        private def rotate_refs_only(vault : ::Sebas::Platform::Keys::Vault, channel : String,
                                     account_id : String, name : String, value : String,
                                     account : ::Sebas::Platform::Config::AccountBase) : Result
          begin
            vault.set(channel, account_id, name, value)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            Log.debug { "rotate '#{channel}/#{account_id}/#{name}': vault set failed (#{ex.class.name})" }
            return Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500)
          end
          apply_rotated_credential(channel, account_id, name, value)
          @rebuild.call(channel, account_id) if account.enabled?
          Result.ok(rotate_receipt(channel, account_id, name, migrated: false))
        end

        # 配置写路径：存量明文账号首次 rotate 是显式迁移（整组明文 → vault +
        # `credential_refs`，同一配置写事务）；无明文无引用的 Q4 账号首填轮换名
        # 引用（只 vault 不落盘会让重启丢凭据）。顺序：先写 vault 再提交候选
        # 配置；任一步失败配置与 vault 都回滚（§4.3/§6）。
        private def rotate_with_config_write(vault : ::Sebas::Platform::Keys::Vault, channel : String,
                                             account_id : String, name : String, value : String,
                                             raw : String, doc : YAML::Any,
                                             mapping : Hash(YAML::Any, YAML::Any),
                                             plaintext : Hash(String, String), migrated : Bool) : Result
          # 回滚快照 + vault 侧先行：明文组迁入，再写轮换值（覆盖同名迁移值）；
          # 读快照或写条目任一失败都逆序恢复快照，配置不动（fail-closed）。
          snapshot = {} of String => String?
          begin
            (plaintext.keys + [name]).uniq.each { |entry| snapshot[entry] = vault.get(channel, account_id, entry) }
            plaintext.each { |entry, secret| vault.set(channel, account_id, entry, secret) }
            vault.set(channel, account_id, name, value)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            restore_vault_snapshot(vault, channel, account_id, snapshot)
            Log.debug { "rotate '#{channel}/#{account_id}/#{name}': vault set failed (#{ex.class.name})" }
            return Result.failure("key store unavailable for account '#{channel}/#{account_id}'", 500)
          end

          # 候选配置：整组明文换成 keyring 引用（Q4 只加轮换名）；其余键不动。
          mapping.delete(YAML::Any.new("credentials")) unless plaintext.empty?
          # Telegram 旧直写 bot_token 字段（M3 形态）也是明文，迁移时一并删掉。
          mapping.delete(YAML::Any.new("bot_token")) if plaintext.has_key?("bot_token")
          refs = mapping[YAML::Any.new("credential_refs")]?.try(&.as_h?) || {} of YAML::Any => YAML::Any
          (plaintext.keys + [name]).uniq.each do |entry|
            refs[YAML::Any.new(entry)] = YAML::Any.new(::Sebas::Platform::Keys::CredentialRef.new(channel, account_id, entry).to_s)
          end
          mapping[YAML::Any.new("credential_refs")] = YAML::Any.new(refs)

          begin
            commit(raw, doc.to_yaml)
          rescue ex : Rejected
            restore_vault_snapshot(vault, channel, account_id, snapshot)
            return Result.invalid(ex.errors.join("; "))
          rescue ex : WriteFailure
            restore_vault_snapshot(vault, channel, account_id, snapshot)
            return Result.failure("internal: #{ex.message}")
          end

          # 内存补丁 + 重建（真 gateway 的 reload 已随 apply_config 重解析 refs
          # 并重建；补丁保证无解析回调的嵌入式装配也一致）。重建失败如实报失败，
          # 不谎报成功；vault/配置已落的新值由下次重建/重启生效。
          apply_rotated_credential(channel, account_id, name, value)
          begin
            @rebuild.call(channel, account_id) if find_account(channel, account_id).try(&.enabled?)
          rescue ex
            return Result.failure("rotate failed: credential updated but adapter rebuild failed (#{ex.class.name})", 409)
          end
          Result.ok(rotate_receipt(channel, account_id, name, migrated: migrated))
        end

        # vault 回滚：逐名恢复快照（旧值回写；本无条目则删除）；恢复失败只记
        # 日志并如实带回执——回执携带可诊断信息，不谎报成功。
        private def restore_vault_snapshot(vault : ::Sebas::Platform::Keys::Vault, channel : String,
                                           account_id : String, snapshot : Hash(String, String?)) : Nil
          snapshot.each do |entry, old|
            restore_vault_entry(vault, channel, account_id, entry, old)
          end
        end

        private def restore_vault_entry(vault : ::Sebas::Platform::Keys::Vault, channel : String,
                                        account_id : String, entry : String, old : String?) : Nil
          old.nil? ? vault.delete(channel, account_id, entry) : vault.set(channel, account_id, entry, old)
        rescue ex : ::Sebas::Platform::Keys::VaultError
          Log.error { "vault restore failed for '#{channel}/#{account_id}/#{entry}' (#{ex.class.name})" }
        end

        private def rotate_receipt(channel : String, account_id : String, name : String,
                                   migrated : Bool) : Hash(String, JSON::Any)
          {
            "channel"    => JSON::Any.new(channel),
            "account_id" => JSON::Any.new(account_id),
            "name"       => JSON::Any.new(name),
            "applied"    => JSON::Any.new(true),
            "status"     => JSON::Any.new("rotated"),
            "migrated"   => JSON::Any.new(migrated),
          } of String => JSON::Any
        end

        # 账号 YAML 节点里的明文凭据（迁移判据与整组迁出的数据源）：节点为准，
        # 不看运行时合并后的 credentials 字典。非字符串标量按 loader 口径转字符串，
        # null 跳过（无值条目不迁空值进 vault）。
        private def yaml_node_plaintext(channel : String, mapping : Hash(YAML::Any, YAML::Any)) : Hash(String, String)
          raw = mapping[YAML::Any.new("credentials")]?.try(&.as_h?)
          result = {} of String => String
          if raw
            raw.each do |key, value|
              name = key.as_s?
              next if name.nil?
              text = value.as_s?
              if text.nil? && !value.raw.nil?
                text = value.to_s
              end
              result[name] = text if text
            end
          end
          # Telegram 旧直写 bot_token（M10.2-WP6 前的合法形态）同样是明文，
          # 首次 rotate 必须随 credentials 一组迁入 vault，不能留在 YAML。
          if channel == "telegram"
            legacy = mapping[YAML::Any.new("bot_token")]?
            if legacy
              text = legacy.as_s?
              text = legacy.to_s if text.nil? && !legacy.raw.nil?
              result["bot_token"] = text if text && !text.strip.empty?
            end
          end
          result
        end

        private def credentials_of(account : ::Sebas::Platform::Config::AccountBase) : Hash(String, String)?
          case account
          when ::Sebas::Platform::Config::EmailAccount    then account.credentials
          when ::Sebas::Platform::Config::WecomAccount    then account.credentials
          when ::Sebas::Platform::Config::LarkAccount     then account.credentials
          when ::Sebas::Platform::Config::SlackAccount    then account.credentials
          when ::Sebas::Platform::Config::TelegramAccount then account.credentials
          end
        end

        # 内存凭据补丁按渠道分派到具体子类（credentials 字典在子类上，
        # AccountBase 没有该字段——与 M8.2 rotate 同一约束）。
        private def apply_rotated_credential(channel : String, account_id : String, name : String, secret : String) : Nil
          if account = find_account(channel, account_id)
            credentials_of(account).try { |credentials| credentials[name] = secret }
          end
        end
      end
    end
  end
end
