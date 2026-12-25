require "json"
require "../config/reload"

# 配置热更新触发面（#163 拆分口径：gateway.cr 行数回归闸内）：reload 命令
# 响应载荷与触发 + 组件重应用矩阵 apply_config（#287 review 移入——reload
# 语义同族，含 degraded 降级通道）。IPC/HTTP 的 reload 入口经
# `&->trigger_reload` 引用本方法。
module Sebas
  module Platform
    module CLI
      module GatewayReload
        def reload_result_payload(result : Config::ReloadResult) : Hash(String, JSON::Any)
          {
            "accepted"         => JSON::Any.new(result.accepted),
            "errors"           => JSON::Any.new(result.errors.map { |e| JSON::Any.new(e) }),
            "restart_required" => JSON::Any.new(result.restart_required.map { |e| JSON::Any.new(e) }),
            "degraded"         => JSON::Any.new(result.degraded.map { |e| JSON::Any.new(e) }),
          }
        end

        def trigger_reload : Hash(String, JSON::Any)
          manager = @reload_manager
          return {"accepted" => JSON::Any.new(false), "errors" => JSON::Any.new([JSON::Any.new("no config path; reload unavailable")]), "restart_required" => JSON::Any.new([] of JSON::Any), "degraded" => JSON::Any.new([] of JSON::Any)} if manager.nil?
          result = manager.reload_from_file
          reload_result_payload(result)
        end

        # email 账号热换（apply_config 调用，§11.3 组件重应用矩阵）：增删=监督体
        # 启停；新增显式启动（M10.2-WP2 #876：boot 路径由 start_all 统一启动）
        private def reapply_email_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.email.try(&.accounts.map(&.id)) || [] of String
          new_accounts = new_config.channels.email.try(&.accounts.map(&.id)) || [] of String
          (old_accounts - new_accounts).each do |removed|
            @channels.remove("email", removed)
            @supervisor.remove_account("email", removed)
          end
          (new_accounts - old_accounts).each do |added|
            account = new_config.channels.email.try(&.accounts.find(&.id.==(added)))
            next unless account
            # Q4（M8.8-WP1 #846）：凭据不齐的显式账号不装配
            next unless account.credentials_complete?
            adapter = Channels::Email::EmailChannelAdapter.new(account, @bus,
              inbound_raw: new_config.inbound_raw, store: @store, data_dir: @data_dir)
            @channels.register(adapter)
            @supervisor.register(adapter) == :parked || @supervisor.start_account(adapter)
          end
        end

        # #560：email 账号凭据轮换 = 重建适配器（适配器持有账号快照；只做增删会让
        # 旧密码继续生效）。比较的是解析后的 credentials。
        private def rotate_email_accounts(new_config : Config::Config) : Nil
          old_email = old_email_config
          return if old_email.nil?
          new_email = new_config.channels.email
          return if new_email.nil?

          new_email.accounts.each do |account|
            previous = old_email.accounts.find(&.id.==(account.id))
            next if previous.nil?
            next if previous.credentials == account.credentials && previous.platform == account.platform
            # Q4（M8.8-WP1 #846）：凭据仍不齐的账号不装配，等 rotate 补齐
            next unless account.credentials_complete?

            # 世代隔离热换（M10.2-WP2 #876，契约 §7）：先锚定旧实例对象——
            # stop 只作用于旧对象（迟到的旧代通知不伤新实例），再「停旧 →
            # 注册新 → 启动新」（replace_account）
            old_adapter = @supervisor.adapter_for("email", account.id)
            adapter = Channels::Email::EmailChannelAdapter.new(account, @bus,
              inbound_raw: new_config.inbound_raw, store: @store, data_dir: @data_dir)
            @channels.remove("email", account.id)
            if old_adapter
              @supervisor.replace_account(old_adapter, adapter)
            else
              @supervisor.register(adapter)
              @supervisor.start_account(adapter)
            end
            @channels.register(adapter)
          end
        end

        # apply_config 里 @config 仍是旧 root，这里显式取旧 email 通道（#560 轮换比较用）
        private def old_email_config : Config::EmailChannel?
          @config.channels.email
        end

        private def apply_config(new_config : Config::Config) : Config::ApplyOutcome
          restart_required = [] of String
          degraded = [] of String

          old_http = @config.gateway.http
          new_http = new_config.gateway.http
          if old_http && new_http && (old_http.port != new_http.port || old_http.bind != new_http.bind)
            restart_required << "gateway.http.port/bind changed: sockets are process resources, restart required"
          end

          # 数据路径是启动资源（sebas-home.md §3）：热更新不重读 SEBAS_HOME、
          # 不改换数据库/vault/IPC discovery；data_dir 配置变更一律标 restart-required，
          # 不允许半途换根。比较配置本身的原始语义（省略 vs 显式值），不比较
          # 解析后的机器相关绝对路径
          if @config.gateway.data_dir != new_config.gateway.data_dir
            restart_required << "gateway.data_dir changed: database/vault paths are startup resources, restart required"
          end

          # 先迁移密钥再构建 provider；迁移前快照，构建失败完整回滚密钥状态
          # （CURRENT 由 ReloadManager 恢复）。路由只计算不提交。
          snapshot = snapshot_secrets(new_config)
          begin
            # 先重开 vault 再迁移与解析（#560/#848）：常驻实例的内存快照不含
            # 其他写入方刚落盘的条目——setup 另进程写的、accounts.rotate-credential
            # 同进程经旧实例写的都一样；migrate_secrets 末尾就做 refs 解析，
            # 不先重开就会拿旧实例判「条目不存在」。
            reload_vault
            migrate_secrets(new_config)
            # #560：渠道凭据引用在新 root 上重新解析——vault 里轮换过的值于是
            # 在本次重建适配器时生效；缺条目仍 fail-closed（回滚密钥快照后抛）。
            resolve_channel_credentials(new_config)
            rebuilt_providers = new_config.agents.map do |name, agent|
              {name, @provider_factory.call(agent, nil)}
            end
          rescue ex
            restore_secrets(snapshot)
            raise ex
          end
          rebuilt_rules = build_rules(new_config)
          # 协作防环上限（数据类热换，#185）：在途链路不变，下条投递按新值判
          @collaboration_messenger.try(&.max_hops = new_config.gateway.collaboration.max_hops)

          # 账号增删 = 监督体启停（email 渠道；wecom/lark M1-WP4/5 合流）
          reapply_email_accounts(new_config)

          rotate_email_accounts(new_config)
          # Telegram 账号热换（M3-WP8 装配）：增删=监督体启停
          reapply_telegram_accounts(new_config)

          # TUI 本地渠道（M6.5-WP4 #267）：适配器无连接状态，按新配置重注册即可
          reapply_tui_accounts(new_config)

          # 企微/飞书（M4x-Setup-前置B #561）：增删=监督体启停；形态或凭据变更
          # 重建适配器（适配器持有配置快照，不重建则旧凭据继续生效）
          reapply_messenger_accounts(new_config)

          # 插件面热更新（M3-WP4），hook 门面与压缩运行器同步刷新（M3-WP5
          # review：CompactionRunner 按值持有 HookBus struct，不重建则
          # session.compact.* 仍绑定启动代总线）；hook 门面刷新含 task 域
          # （M3-WP5 #17）；装配失败记降级（不与 restart_required 混用）
          unless wire_plugins(new_config)
            degraded << "plugins face wiring failed: hooks and plugin tools disabled"
          end
          # wire_compaction 含 idle_sealer 处理：复用运行中的封口作业，只换
          # runner/compactor（#554 核验 m2）——重建实例会既未 start 也漏 stop
          wire_hook_faces; wire_compaction; @engine.hook_bus = @hook_bus
          # M12-WP2 #1017：先 prepare 候选 MCP generation（合法配置连接失败只
          # degraded，不阻断 apply）；再提交 MCP RuntimeSnapshot（目录/授权/Manager），
          # 随后 seal/drain/stop 旧代。Gateway 的 @config/@rules 不在此提前换。
          candidate = prepare_mcp_candidate(new_config)
          begin
            commit_mcp_candidate(candidate)
          rescue ex
            candidate.rollback!
            raise ex
          end
          update_email_inbound_raw(new_config.inbound_raw)
          reapply_calendar_sync(new_config) # 只读镜像驱动：连接器签名变了才停旧起新；提交前最后一步
          # 先替换已构建好的 provider（池内纯内存写）；管理 token（gateway.http.token 或 .env 的
          # SEBAS_HTTP_TOKEN）同步在末尾更新。下方 update_token / @config / @rules 紧邻执行，
          # 之后没有任何可失败步骤——此前 MCP prepare/drain、inbound_raw 或日历重挂任一失败时，
          # 运行中的 token、@config 与 @rules 均保持旧值（ReloadManager 回滚 CURRENT）。
          rebuilt_providers.each { |name, provider| @providers.replace(name, provider) }
          @http.update_token(Gateway.resolve_http_token(new_http))
          @config = new_config
          @rules = rebuilt_rules
          Config::ApplyOutcome.new(restart_required, degraded)
        end

        # inbound_raw 快照热换：已运行 email 适配器共用同一配置值对象引用；
        # 配置重载成功（MCP generation 已提交）后一次性替换，下一次收信生效。
        private def update_email_inbound_raw(snapshot : Config::InboundRawConfig) : Nil
          @channels.all.each do |adapter|
            if email = adapter.as?(Channels::Email::EmailChannelAdapter)
              email.inbound_raw = snapshot
            end
          end
        end
      end
    end
  end
end
