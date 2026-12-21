require "json"
require "./result"
require "./command_definition"
require "./command_handler"
require "./command_registry"
require "./command_params"
require "./command_handlers/**"
require "./sessions"
require "./workflows"
require "./workflow_writer"
require "./run_cancel_writer"
require "./run_replay_writer"
require "./recovery_writer"
require "./tools_view"
require "./skills_view"
require "./plugins_view"
require "./plugins_writer"
require "./providers_view"
require "./providers_writer"
require "./bindings_writer"
require "./accounts"
require "./accounts_pipeline"
require "./models_view"
require "../ipc/metrics_registry"
require "../../agents/agent_admin"
require "../../orchestration/approvals/approvals"
require "../../platform/store/store"

# 管理命令服务（M9.1-WP1 #677，契约 web-agent-console.md §3）。
#
# 六域命令的唯一语义实现：入参校验、认证要求、结果形状、错误码都收敛在这里。
# IPC 只做 NDJSON 帧编解码，HTTP 只做请求/响应编解码；两个传输共用同一份
# `call`，验收要求的「同一份 spec 断言两种传输」才有意义。
#
# 认证口径（2026-12-16 Maintainer 裁决收紧，原 §4.2「只读匿名」口径废止）：
# 除匿名白名单外的全部命令都要 token——数据面读命令（agents/workflows/
# plugins/providers/工具技能等）不再匿名暴露；sessions.list 保持匿名，
# 供控制台连接探针徽标使用。fail-closed：新增命令默认需 token，
# 显式进 `ANONYMOUS_READ` 才匿名。IPC 分派不查本表（socket 既有边界），
# 传输层不得再各自另立 HTTP 口径。
module Sebas
  module Admin
    module Service
      class Commands
        # 匿名可调白名单：仅连接探针。其余已注册命令一律要 token
        # （2026-12-16 Maintainer 收紧裁决；accounts 读命令亦不匿名）。
        ANONYMOUS_READ = %w[
          sessions.list
        ]

        # 67 条命令注册表（M10.1-WP2 #1021）：known/auth/call/IPC/HTTP 只读
        # 本表——由 command_handlers/** 的全部 CommandHandler 子类构造（宏在
        # 运行时枚举 all_subclasses），name 与 {method, path} 双索引构造期校验。
        REGISTRY = build_registry

        # 67 条命令名（registry 派生；manifest spec 以此为基线快照）。
        COMMANDS = REGISTRY.names

        getter store : ::Sebas::Platform::Store::Store
        getter data_dir : Path
        getter metrics : ::Sebas::Admin::IPC::MetricsRegistry

        setter approvals_center : ::Sebas::Orchestration::Approvals::Center?
        # TUI 三个命令的处理体（GatewayTui）：校验与幂等落库在那里，服务层
        # 不复制一份准入逻辑。
        setter tui_handler : (String, ::JSON::Any -> ::JSON::Any)?
        # fork / join：网关注入的编排实现（与 IPC 时代同一份）。
        setter fork_handler : (::JSON::Any -> ::JSON::Any)?
        # agents.create / update：配置写路径（AgentAdmin）。
        setter agent_admin : ::Sebas::Agents::AgentAdmin?
        # 事件发布（agent.created / agent.updated）：在事务提交之后由服务层发出。
        setter event_sink : (String, Hash(String, JSON::Any) -> Nil)?
        # 当前引擎已注册的 workflow id（M9.2-WP1 #708）：网关注入；未注入时
        # workflows.list 以目录扫描的 Loaded 集合为准（只读视图自洽）。
        setter workflow_ids_getter : (-> Array(String))?
        # workflow 写命令实现（M9.2-WP2 #709）：网关注入（需要引擎/触发器/账本）。
        setter workflow_writer : ::Sebas::Admin::Service::WorkflowWriter?
        # runs.cancel 实现（M9.2-WP3 #710）：网关注入（与引擎共享取消标记）。
        setter run_cancel_writer : ::Sebas::Admin::Service::RunCancelWriter?
        # runs.replay 实现（M9.2-WP4 #711）：网关注入（需要引擎注册表新城 run）。
        setter run_replay_writer : ::Sebas::Admin::Service::RunReplayWriter?
        # workflows.run 实现（手动立即运行）：网关注入（需要引擎注册表与账本）。
        setter workflow_run_writer : ::Sebas::Admin::Service::WorkflowRunWriter?
        # recoveries.resume / retry / skip / cancel 写服务（M10-WP4 #832）：网关注入
        # （同一恢复服务口径——guarded transition + 账本审计 + 与自动派发互斥）。
        setter recovery_writer : ::Sebas::Admin::Service::RecoveryWriteService?
        # tools.list 只读视图（M9.3-WP2 #715）：网关注入（需要渠道表/协作面/技能根）。
        setter tools_view : ::Sebas::Admin::Service::ToolsView?
        # skills.list / skills.view 只读视图（M9.3-WP3 #716）：网关注入（技能库根）。
        setter skills_view : ::Sebas::Admin::Service::SkillsView?
        # providers.list / providers.get 只读视图（M9.4-WP1 #720）：网关注入
        # （配置真相源 + vault 密钥状态）。
        setter providers_view : ::Sebas::Admin::Service::ProvidersView?
        # models.list / models.refresh（M9.5-WP2 #727）：网关注入（provider 配置 +
        # vault 密钥 + 进程内缓存；refresh 恒拉取）。
        setter models_view : ::Sebas::Admin::Service::ModelsView?
        # agents.create / update 的模型软校验（M9.5-WP3 #728）：网关注入
        # 「provider → 缓存中的模型 id 列表（未命中回 nil）」；只读缓存，不拉取。
        setter model_catalog : (String -> Array(String)?)?
        # plugins.list / get / validate 只读视图（M9.7-WP1 #743）：网关注入
        # （data_dir 装配的 PluginService；validate 读本地目录不写盘）。
        setter plugins_view : ::Sebas::Admin::Service::PluginsView?
        # plugins 状态机写命令（M9.7-WP3 #745）：网关注入（同一 PluginService +
        # config 根，引用扫描与 uninstall 同源）。
        setter plugins_writer : ::Sebas::Admin::Service::PluginsWriter?
        # providers.create / update / delete 写管线（M9.4-WP2 #721）：网关注入
        # （config 路径 + 热重载 + vault 清理）。
        setter providers_writer : ::Sebas::Admin::Service::ProvidersWriter?
        # bindings.list / create / remove（M9.5 扩展：概览画布连线落盘）：网关注入
        # （与 providers writer 同一份 reload 通道；绑定规则热换无需重启）。
        setter bindings_writer : ::Sebas::Admin::Service::BindingsWriter?
        # accounts 域七命令（M8.8-WP1 #846）：网关注入（config 路径 + 热重载 +
        # registry/supervisor 双键摘除 + vault + 重建回调）。status 运行期内省
        # 随 M8.8-WP2 #847 落在同一服务；未注入实现前命令存在但回 501。
        setter accounts_service : ::Sebas::Admin::Service::AccountsService?
        # onboarding.begin / poll / cancel（Web 扫码接线 #867）：网关注入
        # （config 路径 + data_dir setup 锁 + vault + 热重载；会话簿记在服务
        # 内部）。未注入实现前命令存在但回 501。
        setter onboarding_service : ::Sebas::Admin::Service::OnboardingService?

        def initialize(@store : ::Sebas::Platform::Store::Store, @data_dir : Path,
                       @metrics : ::Sebas::Admin::IPC::MetricsRegistry = ::Sebas::Admin::IPC::MetricsRegistry.new)
        end

        def self.known?(command : String) : Bool
          !REGISTRY.find(command).nil?
        end

        def self.auth_required?(command : String) : Bool
          definition = REGISTRY.find(command)
          definition ? !definition.anonymous : true
        end

        # 返回 nil 表示命令不在本服务管辖（传输层按 unknown command 处理）。
        # 统一入口（M10.1-WP2 #1021）：registry 查 definition 后调 handler。
        # 未知命令返回 nil（传输层映射 unknown command，契约不变）。
        def call(command : String, params : Hash(String, JSON::Any)) : Result?
          definition = REGISTRY.find(command)
          return unless definition
          definition.handler.call(self, params)
        end

        # 过渡期委托目标（WP3/WP4 逐域迁入 handler 后逐段删除）：原顶层 case
        # 原样保留，LegacyHandler 变体经此执行既有业务方法。分支表复杂度即
        # 「一条命令一个分支」的契约形状，豁免圈复杂度检查。
        # ameba:disable Metrics/CyclomaticComplexity
        def call_legacy(command : String, params : Hash(String, JSON::Any)) : Result?
          case command
          when "agents.list"       then agents_list
          when "agents.create"     then agents_create(params)
          when "agents.update"     then agents_update(params)
          when "sessions.list"     then Sessions.list(@store, params)
          when "sessions.read"     then Sessions.read(@store, @data_dir, params)
          when "approvals.pending" then approvals_pending
          when "approvals.approve" then approvals_decide("approvals.approve", params)
          when "approvals.deny"    then approvals_decide("approvals.deny", params)
          when "tui.input", "tui.submissions.get", "sessions.ensure"
            tui_dispatch(command, params)
          when "fork"                       then fork_join(command, params)
          when "join"                       then fork_join(command, params)
          when "llm.metrics.snapshot"       then metrics_snapshot(params)
          when "workflows.list"             then workflows_list
          when "workflows.get"              then workflows_get(params)
          when "workflows.create"           then workflows_write("workflows.create", params)
          when "workflows.update"           then workflows_write("workflows.update", params)
          when "workflows.delete"           then workflows_write("workflows.delete", params)
          when "workflows.enable"           then workflows_write("workflows.enable", params)
          when "workflows.run"              then workflows_run(params)
          when "runs.cancel"                then runs_cancel(params)
          when "runs.replay"                then runs_replay(params)
          when "recoveries.resume"          then recoveries_write("resume", params)
          when "recoveries.retry"           then recoveries_write("retry", params)
          when "recoveries.skip"            then recoveries_write("skip", params)
          when "recoveries.cancel"          then recoveries_write("cancel", params)
          when "tools.list"                 then tools_list(params)
          when "skills.list"                then skills_list(params)
          when "skills.view"                then skills_view_read(params)
          when "providers.list"             then providers_list(params)
          when "providers.get"              then providers_get(params)
          when "models.list"                then models_list(params)
          when "models.refresh"             then models_refresh(params)
          when "providers.create"           then providers_write("providers.create", params)
          when "providers.update"           then providers_write("providers.update", params)
          when "providers.delete"           then providers_write("providers.delete", params)
          when "providers.rotate-key"       then providers_rotate(params)
          when "plugins.list"               then plugins_list(params)
          when "plugins.get"                then plugins_get(params)
          when "plugins.validate"           then plugins_validate(params)
          when "plugins.install"            then plugins_write("plugins.install", params)
          when "plugins.enable"             then plugins_write("plugins.enable", params)
          when "plugins.disable"            then plugins_write("plugins.disable", params)
          when "plugins.activate"           then plugins_write("plugins.activate", params)
          when "plugins.rollback"           then plugins_write("plugins.rollback", params)
          when "plugins.uninstall"          then plugins_write("plugins.uninstall", params)
          when "accounts.list"              then accounts_dispatch("accounts.list", params)
          when "accounts.get"               then accounts_dispatch("accounts.get", params)
          when "accounts.status"            then accounts_status(params)
          when "accounts.create"            then accounts_dispatch("accounts.create", params)
          when "accounts.update"            then accounts_dispatch("accounts.update", params)
          when "accounts.delete"            then accounts_dispatch("accounts.delete", params)
          when "accounts.enable"            then accounts_dispatch("accounts.enable", params)
          when "accounts.disable"           then accounts_dispatch("accounts.disable", params)
          when "accounts.rotate-credential" then accounts_dispatch("accounts.rotate-credential", params)
          when "channels.probe"             then accounts_dispatch("channels.probe", params)
          when "onboarding.begin"           then onboarding_dispatch("onboarding.begin", params)
          when "onboarding.poll"            then onboarding_dispatch("onboarding.poll", params)
          when "onboarding.cancel"          then onboarding_dispatch("onboarding.cancel", params)
          when "onboarding.verify"          then onboarding_dispatch("onboarding.verify", params)
          when "models.add"                 then models_write("models.add", params)
          when "models.remove"              then models_write("models.remove", params)
          when "models.enable"              then models_write("models.enable", params)
          when "bindings.list"              then bindings_list
          when "bindings.create"            then bindings_write("bindings.create", params)
          when "bindings.remove"            then bindings_write("bindings.remove", params)
          end
        end

        # ---- accounts ----

        # 运行期状态内省（契约 §4.1，M8.8-WP2 #847）：与 accounts 域共用
        # AccountsService；未装配（gateway 未启动）即 501，不用空对象冒充。
        private def accounts_status(params : Hash(String, JSON::Any)) : Result
          service = @accounts_service
          return Result.unavailable("accounts.status not wired") if service.nil?
          service.status(JSON::Any.new(params))
        end

        # accounts 域分派：网关注入 AccountsService（#846）时按命令转接；
        # 未装配统一 501（无热重载上下文的嵌入式场景），不返回空对象。
        private def accounts_dispatch(command : String, params : Hash(String, JSON::Any)) : Result
          service = @accounts_service
          return Result.unavailable("accounts commands not wired") if service.nil?
          case command
          when "accounts.list"              then service.list
          when "accounts.get"               then service.get(JSON::Any.new(params))
          when "channels.probe"             then service.probe
          when "accounts.create"            then service.create(JSON::Any.new(params))
          when "accounts.update"            then service.update(JSON::Any.new(params))
          when "accounts.delete"            then service.delete(JSON::Any.new(params))
          when "accounts.enable"            then service.enable(JSON::Any.new(params))
          when "accounts.disable"           then service.disable(JSON::Any.new(params))
          when "accounts.rotate-credential" then service.rotate(JSON::Any.new(params))
          else
            Result.invalid("unknown accounts command: #{command}")
          end
        end

        # ---- onboarding ----

        # Web 扫码接线（#867）：网关注入 OnboardingService 时按命令转接；
        # 未装配统一 501，不返回空对象。
        private def onboarding_dispatch(command : String, params : Hash(String, JSON::Any)) : Result
          service = @onboarding_service
          return Result.unavailable("onboarding commands not wired") if service.nil?
          case command
          when "onboarding.begin"  then service.begin_session(JSON::Any.new(params))
          when "onboarding.poll"   then service.poll(JSON::Any.new(params))
          when "onboarding.cancel" then service.cancel(JSON::Any.new(params))
          when "onboarding.verify" then service.verify(JSON::Any.new(params))
          else
            Result.invalid("unknown onboarding command: #{command}")
          end
        end

        # ---- tools ----

        # 只读视图（契约 §3.2）：未注入时 501，与其余组件同口径。
        private def tools_list(params : Hash(String, JSON::Any)) : Result
          view = @tools_view
          return Result.unavailable("tools.list not wired") if view.nil?
          view.list(params)
        end

        # ---- skills ----

        # 只读视图（契约 §3.3–§3.4）：未注入时 501；读取不写 usage、不过审批门。
        private def skills_list(params : Hash(String, JSON::Any)) : Result
          view = @skills_view
          return Result.unavailable("skills.list not wired") if view.nil?
          view.list(params)
        end

        private def skills_view_read(params : Hash(String, JSON::Any)) : Result
          view = @skills_view
          return Result.unavailable("skills.view not wired") if view.nil?
          view.view(params)
        end

        # ---- providers ----

        # 写命令分派（契约 §3–§6）：未注入实现时 501；入参校验在 writer 内单点。
        private def providers_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @providers_writer
          return Result.unavailable("provider write commands not wired") if writer.nil?
          case command
          when "providers.create" then writer.create(JSON::Any.new(params))
          when "providers.update" then writer.update(JSON::Any.new(params))
          when "providers.delete"
            name = params["name"]?.try(&.as_s?)
            return Result.invalid("name is required") if name.nil? || name.strip.empty?
            writer.delete(name.strip)
          else
            Result.invalid("unknown provider command: #{command}")
          end
        end

        # ---- bindings ----

        # 绑定管理（M9.5 扩展）：list 只读 CURRENT bindings 段；create/remove
        # 走 bindings writer 同一 reload 先验后换通道（规则热换无需重启）；
        # 未注入实现时 501。
        private def bindings_list : Result
          writer = @bindings_writer
          return Result.unavailable("bindings.list not wired") if writer.nil?
          writer.list
        end

        private def bindings_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @bindings_writer
          return Result.unavailable("bindings write commands not wired") if writer.nil?
          case command
          when "bindings.create" then writer.create(JSON::Any.new(params))
          when "bindings.remove" then writer.remove(JSON::Any.new(params))
          else
            Result.invalid("unknown bindings command: #{command}")
          end
        end

        # ---- models（手动条目管理） ----

        # models.add / models.remove（M9.5 扩展）：手动补充/隐藏模型条目，
        # 走 providers 同一写管线（providers.<name>.extra_models / hidden_models
        # 落盘）；未注入实现时 501。
        private def models_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @providers_writer
          return Result.unavailable("model write commands not wired") if writer.nil?
          case command
          when "models.add"    then writer.add_model(JSON::Any.new(params))
          when "models.remove" then writer.remove_model(JSON::Any.new(params))
          when "models.enable" then writer.enable_model(JSON::Any.new(params))
          else
            Result.invalid("unknown model command: #{command}")
          end
        end

        # rotate-key（契约 §7）：只写 vault；未注入实现时 501。载荷不进日志。
        private def providers_rotate(params : Hash(String, JSON::Any)) : Result
          writer = @providers_writer
          return Result.unavailable("provider write commands not wired") if writer.nil?
          writer.rotate_key(JSON::Any.new(params))
        end

        # 只读视图（契约 provider-admin.md §3）：未注入时 501；密钥只回状态。
        private def providers_list(params : Hash(String, JSON::Any)) : Result
          view = @providers_view
          return Result.unavailable("providers.list not wired") if view.nil?
          view.list(params)
        end

        private def providers_get(params : Hash(String, JSON::Any)) : Result
          view = @providers_view
          return Result.unavailable("providers.get not wired") if view.nil?
          view.get(params)
        end

        # models.list / models.refresh（契约 models-admin.md §3）：未注入时 501；
        # 失败错误码由视图给出（404/401/502），不返回空清单。
        private def models_list(params : Hash(String, JSON::Any)) : Result
          view = @models_view
          return Result.unavailable("models.list not wired") if view.nil?
          view.list(params)
        end

        private def models_refresh(params : Hash(String, JSON::Any)) : Result
          view = @models_view
          return Result.unavailable("models.refresh not wired") if view.nil?
          view.refresh(params)
        end

        # ---- plugins ----

        # 只读视图（契约 plugins-admin.md §4）：未注入时 501；list/get 匿名只读
        # registry，validate 读本地目录（token 口径见 auth_required?）。
        private def plugins_list(params : Hash(String, JSON::Any)) : Result
          view = @plugins_view
          return Result.unavailable("plugins.list not wired") if view.nil?
          view.list(params)
        end

        private def plugins_get(params : Hash(String, JSON::Any)) : Result
          view = @plugins_view
          return Result.unavailable("plugins.get not wired") if view.nil?
          view.get(params)
        end

        private def plugins_validate(params : Hash(String, JSON::Any)) : Result
          view = @plugins_view
          return Result.unavailable("plugins.validate not wired") if view.nil?
          view.validate(params)
        end

        # 状态机写命令（契约 §4/§6）：未注入时 501，与其余写命令同口径。
        private def plugins_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @plugins_writer
          return Result.unavailable("#{command} not wired") if writer.nil?
          case command
          when "plugins.install"  then writer.install(params)
          when "plugins.enable"   then writer.enable(params)
          when "plugins.disable"  then writer.disable(params)
          when "plugins.activate" then writer.activate(params)
          when "plugins.rollback" then writer.rollback(params)
          else                         writer.uninstall(params)
          end
        end

        # ---- workflows ----

        # 写命令分派（契约 §3.3–§3.6）：参数校验留在服务层，传输层只解码。
        # 未注入实现时 501，与其余组件未装配口径一致。
        private def workflows_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @workflow_writer
          return Result.unavailable("workflow write commands not wired") if writer.nil?
          id = params["id"]?.try(&.as_s?)
          case command
          when "workflows.create"
            source = params["source"]?.try(&.as_s?)
            return Result.invalid("source is required") if source.nil?
            writer.create(source)
          when "workflows.update"
            return Result.invalid("id is required") if id.nil?
            source = params["source"]?.try(&.as_s?)
            return Result.invalid("source is required") if source.nil?
            writer.update(id, source, params["if_revision"]?.try(&.as_s?))
          when "workflows.delete"
            return Result.invalid("id is required") if id.nil?
            writer.delete(id)
          when "workflows.enable"
            return Result.invalid("id is required") if id.nil?
            enabled = params["enabled"]?.try(&.as_bool?)
            return Result.invalid("enabled is required") if enabled.nil?
            writer.enable(id, enabled)
          else
            Result.invalid("unknown workflow command: #{command}")
          end
        end

        # 只读视图（契约 §3.2）：workflows[] 的 revision 是文件 sha256，directory
        # 段把「目录里有但没装载」的文件连同 reason 一起还给运维。
        # runs.cancel（M9.2-WP3 #710）：run_id 必填，force 缺省 false。
        private def runs_cancel(params : Hash(String, JSON::Any)) : Result
          writer = @run_cancel_writer
          return Result.unavailable("runs.cancel not available: run cancel writer 未装配") unless writer

          run_id = params["run_id"]?.try(&.as_s?)
          return Result.invalid("run_id is required") if run_id.nil? || run_id.empty?

          force = params["force"]?.try(&.as_bool?) || false
          writer.cancel(run_id, force)
        rescue ex : JSON::ParseException
          Result.invalid("runs.cancel: invalid params (#{ex.message})")
        end

        # runs.replay（M9.2-WP4 #711）：run_id 必填；operator 记入账本载荷。
        private def runs_replay(params : Hash(String, JSON::Any)) : Result
          writer = @run_replay_writer
          return Result.unavailable("runs.replay not available: run replay writer 未装配") unless writer

          run_id = params["run_id"]?.try(&.as_s?)
          return Result.invalid("run_id is required") if run_id.nil? || run_id.empty?

          operator = params["operator"]?.try(&.as_s?) || "token-authenticated"
          writer.replay(run_id, operator)
        rescue ex : JSON::ParseException
          Result.invalid("runs.replay: invalid params (#{ex.message})")
        end

        # recoveries.resume / retry / skip / cancel（M10-WP4 #832，§10「全部经
        # 同一恢复服务、鉴权和 guarded transition」）：recovery_id 必填；operator
        # 记入账本载荷。语义单点在 RecoveryWriteService（与自动派发共用
        # claim/审计/互斥），传输层不得直连 SQLite 另造语义。
        private def recoveries_write(action : String, params : Hash(String, JSON::Any)) : Result
          writer = @recovery_writer
          return Result.unavailable("recoveries.#{action} not available: recovery writer 未装配") unless writer

          recovery_id = params["recovery_id"]?.try(&.as_s?)
          return Result.invalid("recovery_id is required") if recovery_id.nil? || recovery_id.empty?

          operator = params["operator"]?.try(&.as_s?) || "token-authenticated"
          case action
          when "resume" then writer.resume(recovery_id, operator)
          when "retry"  then writer.retry(recovery_id, operator)
          when "skip"   then writer.skip(recovery_id, operator)
          else               writer.cancel(recovery_id, operator)
          end
        rescue ex : JSON::ParseException
          Result.invalid("recoveries.#{action}: invalid params (#{ex.message})")
        end

        private def workflows_get(params : Hash(String, JSON::Any)) : Result
          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") if id.nil?
          Workflows.get(@data_dir, id)
        end

        # workflows.run（手动立即运行）：id 必填；operator 记入账本载荷；
        # event_id 可选（显式传时经引擎 intent 幂等去重，缺省一次性新 run）。
        private def workflows_run(params : Hash(String, JSON::Any)) : Result
          writer = @workflow_run_writer
          return Result.unavailable("workflows.run not available: run writer 未装配") unless writer

          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") if id.nil? || id.empty?

          operator = params["operator"]?.try(&.as_s?) || "token-authenticated"
          writer.run(id, operator, params["event_id"]?.try(&.as_s?))
        end

        private def workflows_list : Result
          agent_ids = ::Sebas::Platform::Config::CURRENT.get.agents.keys
          Workflows.list(@data_dir, agent_ids, @workflow_ids_getter.try(&.call))
        end

        # ---- agents ----

        # 只读无副作用，数据取自当前 Config.agents（配置真相源，不读 registry
        # 缓存——热更新后立即可见），按 id 字典序；未分类 category 输出 JSON null。
        private def agents_list : Result
          config = ::Sebas::Platform::Config::CURRENT.get
          ids = config.agents.keys
          ids.sort!
          entries = ids.map do |id|
            agent = config.agents[id]
            JSON::Any.new({
              "id"           => JSON::Any.new(id),
              "display_name" => JSON::Any.new(agent.display_name),
              "model"        => JSON::Any.new(agent.model),
              "category"     => JSON::Any.new(agent.category),
              "tags"         => JSON::Any.new(agent.tags.map { |tag| JSON::Any.new(tag) }),
              # avatar（M9.1-WP3 #679）：原文 + 现算 kind；未设置时两者都是 null。
              # kind 不进实例：实例只在首建固化，热更新不刷新，放进去必然
              # 出现「配置已改、实例未变」的双份状态（提案 §6.3）。
              "avatar"      => JSON::Any.new(agent.avatar),
              "avatar_kind" => JSON::Any.new(::Sebas::Platform::Config::Avatar.kind?(agent.avatar || "").try(&.to_wire)),
              # 未暴露字段显式 null，不留空键（提案 §4.3）：Web 端据此区分
              # 「没有」与「未暴露」，M9.1-WP4 的只读视图按 null 渲染「未暴露」。
              "persona" => JSON::Any.new(nil),
              "skills"  => JSON::Any.new(nil),
            } of String => JSON::Any)
          end
          Result.ok({"agents" => JSON::Any.new(entries)})
        end

        private def agents_create(params : Hash(String, JSON::Any)) : Result
          admin = @agent_admin
          return Result.unavailable("agents.create not available: agent admin 未装配") unless admin

          agent_id = params["agent_id"]?.try(&.as_s?)
          return Result.invalid("agent_id is required") if agent_id.nil? || agent_id.empty?
          # template 可空（2026-12-19 裁决）：空 = 从零建档，非空 = 克隆该 agent 目录
          template = params["template"]?.try(&.as_s?) || ""
          display_name = optional_string(params, "display_name")
          model = optional_string(params, "model")
          persona_patch = optional_string(params, "persona_patch")
          avatar = optional_string(params, "avatar")
          begin
            tags = string_array(params, "tags")
            receipt = admin.create(template, agent_id, display_name, model, tags, persona_patch, avatar)
            @event_sink.try(&.call("agent.created", {
              "agent_id" => JSON::Any.new(receipt["agent_id"].as_s),
              "template" => JSON::Any.new(receipt["template"].as_s),
            }))
            Result.ok(with_model_warnings(receipt))
          rescue ex : ::Sebas::Agents::AgentAdminError
            Result.invalid(ex.message.to_s)
          rescue ex : ArgumentError
            Result.invalid(ex.message.to_s)
          end
        end

        private def agents_update(params : Hash(String, JSON::Any)) : Result
          admin = @agent_admin
          return Result.unavailable("agents.update not available: agent admin 未装配") unless admin

          agent_id = params["agent_id"]?.try(&.as_s?)
          return Result.invalid("agent_id is required") if agent_id.nil? || agent_id.empty?
          patch_field = params["patch"]?
          return Result.invalid("patch is required") unless patch_field
          patch = patch_field.as_h?
          return Result.invalid("patch must be an object") unless patch
          begin
            receipt = admin.update(agent_id, patch)
            @event_sink.try(&.call("agent.updated", {
              "agent_id" => JSON::Any.new(receipt["agent_id"].as_s),
              "changed"  => receipt["changed"],
            }))
            Result.ok(with_model_warnings(receipt))
          rescue ex : ::Sebas::Agents::AgentAdminError
            Result.invalid(ex.message.to_s)
          rescue ex : ArgumentError
            Result.invalid(ex.message.to_s)
          end
        end

        # agents.create / update 软校验（models-admin.md §6）：写成功后只读缓存，
        # 缓存命中且 model 不在清单中 → 回执加 warnings；未命中/不可解析不警告、
        # 不拉取、不阻断（model 仍是自由字符串）。
        private def with_model_warnings(receipt : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          catalog = @model_catalog
          return receipt unless catalog
          agent_id = receipt["agent_id"]?.try(&.as_s?) || return receipt
          cfg = ::Sebas::Platform::Config::CURRENT.get.agents[agent_id]?
          return receipt unless cfg
          model = cfg.model
          return receipt if model.empty?
          provider = cfg.provider || cfg.provider_ref || provider_prefix(model)
          return receipt unless provider
          ids = catalog.call(provider)
          return receipt unless ids
          return receipt if ids.includes?(model)
          receipt.merge({"warnings" => JSON::Any.new(
            ["model '#{model}' not found in #{provider} model list"].map { |text| JSON::Any.new(text) }
          )})
        end

        # `provider/model` 旧写法的前缀推断（#214 之后 provider 字段优先）。
        private def provider_prefix(model : String) : String?
          index = model.index('/')
          return unless index && index > 0
          model[0, index]
        end

        # ---- approvals ----

        private def approvals_pending : Result
          center = @approvals_center
          return Result.unavailable("approvals.pending not available: approvals 组件未装配") unless center

          items = center.pending_requests.map do |req|
            JSON::Any.new({
              "id"        => JSON::Any.new(req.id),
              "tool"      => JSON::Any.new(req.tool),
              "args"      => JSON::Any.new(req.args_summary),
              "run_id"    => JSON::Any.new(req.run_id),
              "deadline"  => JSON::Any.new(req.deadline.to_rfc3339),
              "deny_only" => JSON::Any.new(req.deny_only),
            }.as(Hash(String, JSON::Any)))
          end
          Result.ok({"pending" => JSON::Any.new(items)})
        end

        private def approvals_decide(command : String, params : Hash(String, JSON::Any)) : Result
          center = @approvals_center
          return Result.unavailable("#{command} not available: approvals 组件未装配") unless center

          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") unless id
          by = params["by"]?.try(&.as_s?) || "operator"
          approved = command == "approvals.approve"
          ok = approved ? center.approve(id, by) : center.deny(id, by)
          return Result.failure("no pending approval #{id}", 404) unless ok
          Result.ok({
            "id"       => JSON::Any.new(id),
            "decision" => JSON::Any.new(approved ? "approved" : "denied"),
          })
        end

        # ---- tui ----

        # 校验与幂等落库在 GatewayTui（handler）；这里只做错误形状归一：
        # StoreError 一律 400，与 IPC 时代 error_response 的语义对齐。
        private def tui_dispatch(command : String, params : Hash(String, JSON::Any)) : Result
          handler = @tui_handler
          return Result.unavailable("#{command} not available: tui 组件未装配") unless handler

          begin
            result = handler.call(command, JSON::Any.new(params))
            Result.ok(result.as_h? || {} of String => JSON::Any)
          rescue ex : ::Sebas::Platform::Store::StoreError
            Result.invalid(ex.message.to_s)
          end
        end

        # ---- fork / join ----

        private def fork_join(command : String, params : Hash(String, JSON::Any)) : Result
          handler = @fork_handler
          return Result.unavailable("#{command} not available: fork 组件未装配") unless handler

          begin
            Result.ok({"result" => handler.call(JSON::Any.new(params))})
          rescue ex : ::Sebas::Platform::Store::StoreError
            # 校验异常（缺 task / 缺 main agent 配置）转可读错误，不静默空结果。
            Result.invalid(ex.message.to_s)
          end
        end

        # ---- metrics ----

        private def metrics_snapshot(params : Hash(String, JSON::Any)) : Result
          session_key = params["session_key"]?.try(&.as_s?)
          return Result.invalid("session_key required") if session_key.nil? || session_key.empty?
          Result.ok(@metrics.snapshot(session_key).as_h)
        end

        # 可选字符串字段：缺省 nil；显式 null 视为未传；非字符串一律 400。
        private def optional_string(params : Hash(String, JSON::Any), name : String) : String?
          raw = params[name]?
          return unless raw
          raw.as_s? || raise ArgumentError.new("#{name} must be a string")
        end

        # 可选字符串数组字段：缺省 nil；非数组/非字符串元素一律 ArgumentError
        private def string_array(params : Hash(String, JSON::Any), name : String) : Array(String)?
          raw = params[name]?
          return unless raw
          values = raw.as_a?
          raise ArgumentError.new("#{name} must be an array of strings") unless values
          values.map do |value|
            value.as_s? || raise ArgumentError.new("#{name} must be an array of strings")
          end
        end

        # 编译期发现（M10.1-WP2 #1021）：枚举 CommandHandler 全部具体子类，
        # 实例化并交给 CommandRegistry 校验构造。abstract 过滤排除基类。
        private def self.build_registry : CommandRegistry
          {% begin %}
            {% handlers = CommandHandler.all_subclasses.select { |_s| !_s.abstract? } %}
            CommandRegistry.new([
              {% for h in handlers %}
                {{ h.id }}.new.as(CommandHandler),
              {% end %}
            ])
          {% end %}
        end
      end
    end
  end
end
