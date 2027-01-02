require "json"
require "./result"
require "./command_definition"
require "./command_handler"
require "./command_registry"
require "./command_params"
require "./command_handlers/**"
require "./command_executors"
require "./command_executors_writes"
require "./command_executors_flows"
require "./command_executors_memory"
require "./memory"
require "./memory_entries"
require "./sessions"
require "./transcript_search"
require "./inbound_drops"
require "./notices"
require "./update_view"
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
require "./mcp_view"
require "../http/hook_observability"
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
# 传输层不得再各自另立 HTTP 口径。
module Sebas
  module Admin
    module Service
      class Commands
        # 匿名口径（2026-12-16 收紧裁决；M10.1-WP5 #1024 删除 ANONYMOUS_READ
        # 旧清单——sessions.list 匿名由 SessionsListHandler#anonymous? 承载，
        # registry 的 anonymous 字段为唯一认证权威，全仓无第二份清单）。

        # 83 条命令注册表（M10.1-WP2 #1021；M11.5-WP4 #974 补 sessions.search；M12-WP3 #1018 补四条 MCP 只读；M12.2-WP3 #1028 补 metrics.hooks；M12.3-WP3 #1040 补 inbound.drops.list；补 memory.entries.list；M12.6-WP3 #1067 补 notices.broadcast/list）：known/auth/call/IPC/HTTP 只读
        # 本表——由 command_handlers/** 的全部 CommandHandler 子类构造（宏在
        # 运行时枚举 all_subclasses），name 与 {method, path} 双索引构造期校验。
        REGISTRY = build_registry

        # 83 条命令名（registry 派生；manifest spec 以此为基线快照）。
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
        # memory.list / read / write / status（M11.3-WP5 #960）：网关注入带
        # live consolidator 的实例（在途状态可见）；未注入时执行体按 store +
        # data_dir/agents 惰性构造，单命令可用。
        setter memory_service : ::Sebas::Admin::Service::MemoryService?
        # mcp.servers.* / mcp.bridge.tools.list / mcp.calls.get 只读视图
        # （M12-WP3 #1018）：网关注入当前 RuntimeSnapshot 提供者；未注入时 501。
        setter mcp_view : ::Sebas::Admin::Service::McpView?
        # metrics.hooks 只读快照（M12.2-WP3 #1028）：Gateway 注入同一
        # HookMetrics 实例；未注入时回 503（不伪报空 hooks）。
        setter hook_metrics : ::Sebas::Admin::HTTP::HookMetrics?
        # notices.broadcast / notices.list 管理面（M12.6-WP3 #1067）：网关注入
        # NoticesService（目标/limits 读当前配置快照，admission 回调走 admit_notice）；
        # 未注入时两命令统一 501 unavailable。
        property notices_service : ::Sebas::Admin::Service::NoticesService?
        # messages.send（M12.5-WP4 #1058）：网关注入 MessagesService（admission
        # 回调走 Gateway inject_cli 统一入口，WP0 #1054 裁决 A）；未注入时 501。
        property messages_service : ::Sebas::Admin::Service::MessagesService?
        # update.status 只读视图（self-update.md §9，M13-WP4 #1144）：网关注入受管根
        # 提供者；未注入时 update_status 回 501（不伪报空状态）。
        property update_view : ::Sebas::Admin::Service::UpdateView?

        def initialize(@store : ::Sebas::Platform::Store::Store, @data_dir : Path,
                       @metrics : ::Sebas::Admin::IPC::MetricsRegistry = ::Sebas::Admin::IPC::MetricsRegistry.new)
        end

        # update.status 只读投影（非 REGISTRY 命令：不进命令 manifest 基线，仅 IPC 专有
        # 帧与 HTTP 专用路由共用本方法；IPC/HTTP 均要求认证，无 Web 写入口）。
        def update_status(params : Hash(String, JSON::Any)) : Result
          view = @update_view
          return Result.unavailable("update.status unavailable: update view 未装配") unless view
          view.status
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

        # 域执行体（M10.1-WP5 #1024）：accounts/workflows/agents 等 47 个执行
        # 方法移入 CommandExecutors module（include 共享 setter 注入的 @ivar），
        # 本文件只保留组合根：requires、REGISTRY/COMMANDS、known/auth/call 与
        # 装配 setter——满足单文件 400 行约束。
        include CommandExecutors
        include CommandExecutorWrites
        include CommandExecutorFlows
        include CommandExecutorMemory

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
