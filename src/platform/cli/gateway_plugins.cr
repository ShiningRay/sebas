require "json"
require "../../log"
require "../../plugins/manifest"
require "../../plugins/registry"
require "../../plugins/runner"
require "../../plugins/dispatch"
# 本文件直接消费 HookBus/HookDispatcher/CapabilityDispatcher::MemoryDriver
# （#308）。此前 capabilities 只能经 src/sebas.cr 的 `plugins/**` glob 加载，
# 而本文件所在的编译子集——Crash-recovery drill（`crystal spec
# spec/platform/cli/gateway_spec.cr`，release build job 的收尾步）——只含
# gateway 链、不含该 glob，ivar 类型注解引用未定义类型即编译失败；hook_bus
# 有显式 require 源（agents/runtime 等）所以只有 MemoryDriver 报错。
# 显式 require 使单元自带定义，不再依赖 sebas.cr 的 glob 兜底。
require "../../plugins/hook_bus"
require "../../plugins/capabilities"
require "../../plugins/cache_store"
require "../../plugins/config_loader"

# 插件面装配（M3-WP4，#16；design.md §12）：gateway 启动/热更新时扫描
# plugins.dir，runner+派发接线，非生命周期 action 注册进宿主工具面
# （plugin.<id>.<action>），agent 经既有审批/衰减链调用。
#
# 热更新语义（数据类）：每动作新进程——目录内容即生效内容，无需 restart；
# manifest 缓存重扫同步，工具面按名单同步增删。
# capability driver 未装配（WP4 无生产 driver；WP5 接受控 memory.backend
# 与 scope 注入），插件调 capability 得结构化 capability_driver_missing。
module Sebas
  module Platform
    module CLI
      module GatewayPlugins
        Log = Sebas::Log.for("gateway")

        # 插件面 ivar（M3-WP4，#16）：dir 未配置 = 关闭（dispatch nil、工具面空）
        @plugin_dispatch : ::Sebas::Plugins::Dispatch? = nil
        @plugin_tool_names : Array(String) = [] of String

        # hook 门面（M3-WP5，#17）：gateway.start/stop 及各子系统注入点共用
        @hook_bus : ::Sebas::Plugins::HookBus = ::Sebas::Plugins::HookBus.disabled

        # 受控 memory.backend 实例（M3-WP5 review）：memory_id 与幂等表是
        # 已返回给插件/账本的持久承诺，配置重载不重置——所有权在 wire_plugins
        # 之外，gateway 进程生命周期内惰性建一次、跨重载复用；重载只经 write
        # 的显式 hook_bus 传参刷新派发总线（不重建实例）
        @memory_driver : ::Sebas::Plugins::CapabilityDispatcher::MemoryDriver? = nil
        # 版本化缓存存储（演进 P2，#26；§3.2）：跨重载保留实例，但每次读写由
        # (plugin_id, active_version, config_digest) 自动隔离，版本或配置变更即自然失效。
        @plugin_cache_store : ::Sebas::Plugins::VersionedCacheStore? = nil

        # 配置内相对路径基准（sebas-home.md §2.2）：有配置路径上下文时相对实际
        # 配置文件目录；无上下文（@config_path 空）回落 cwd，保留既有测试语义。
        private def resolve_config_relative(path : Path) : Path
          return path if path.absolute? || @config_path.empty?
          Path[Path[@config_path].parent, path]
        end

        # 插件面装配：返回 false = 装配失败（降级）——工具面/hook 门面全量
        # 停用且热更新结果记降级（M3-WP5 review）。all-or-nothing：全部构件
        # 就绪才换引用，装配中途失败时 @plugin_dispatch/@hook_bus 同步归零，
        # 注入点不出现「hook 新代 + 工具 nil」的混合态。
        # 返回 true 含「plugins.dir 未配置」的正常停用路径。
        private def wire_plugins(config : Config::Config) : Bool
          tools = @tools_registry || (Log.error { "plugins face wired before tool surface build" }; return false)
          # 工具面同步：先摘旧名单再挂新名单（registry.unregister 语义）
          @plugin_tool_names.each { |name| tools.unregister(name) }
          @plugin_tool_names = [] of String
          @plugin_dispatch = nil
          @hook_bus = ::Sebas::Plugins::HookBus.disabled

          dir = config.plugins.dir
          unless dir
            Log.info { "plugins face disabled (no plugins.dir)" }
            return true
          end
          # 相对 plugins.dir 以实际配置文件目录为基准（sebas-home.md §2.2）；
          # 无配置路径上下文（Gateway 直构的测试语义）保留 cwd 相对
          resolved_dir = resolve_config_relative(Path[dir])
          registry = ::Sebas::Plugins::Registry.new
          report = registry.load_dir(resolved_dir)
          report.errors.each { |e| Log.error { "plugin load failed: #{e}" } }
          if report.loaded.empty? && !report.errors.empty?
            Log.warn { "plugins face configured but no plugin loaded (dir=#{resolved_dir})" }
          end

          interpreter = config.plugins.interpreter || "mruby"
          args = config.plugins.interpreter_args || [] of String
          # 生产装配也承载 OS 配额（M3-WP5 review）：非法值 fail-closed——
          # 局部 rescue 吞掉异常会把「无资源限制」的插件面放行（与注释约定
          # 相反）。重抛给方法级 rescue：plugins face wiring failed → 整面
          # 停用（loader 启动期校验是第一道，此处是热更新路径的第二道）。
          limits = ::Sebas::Plugins::ResourceLimits.from_config(config.plugins.memory_mb,
            config.plugins.cpu_seconds)
          runner = ::Sebas::Plugins::Runner.new([interpreter] + args, limits: limits)
          dispatch = ::Sebas::Plugins::Dispatch.new(registry, runner)
          data_dir = @data_dir
          plugin_config_provider = ->(plugin_id : String) {
            ::Sebas::Plugins::PluginConfigLoader.load(data_dir, plugin_id)
          }
          dispatch.config_provider = plugin_config_provider

          # hook 订阅链装配（M3-WP5，#17）：逐插件逐 hook 订阅；敏感批准缺失/
          # 重复/未知钩子按单插件单订阅 fail-logged 跳过，不炸 gateway 装配
          hook_dispatcher = ::Sebas::Plugins::HookDispatcher.new
          hook_dispatcher.dispatch = dispatch
          registry.ids.each do |id|
            plugin = registry.plugin(id)
            next unless plugin
            plugin.manifest.hooks_list.each do |hook|
              # ameba:disable Style/RedundantBegin — 块内 inline rescue 必须显式 begin
              begin
                hook_dispatcher.subscribe(hook, plugin.manifest, id)
              rescue ex
                Log.error { "hook subscription rejected: plugin=#{id} hook=#{hook} (#{ex.message})" }
              end
            end
          end
          hook_bus = ::Sebas::Plugins::HookBus.new(hook_dispatcher)

          # capability driver 装配（M3-WP5，#17 §12.4 ③ §12.10）：双重白名单
          # 第二关——manifest 声明之外还须宿主登记 driver；受控 memory.backend
          # 提供 remember 写路径并承载 memory.remember 双 hook 注入点
          caps = ::Sebas::Plugins::CapabilityDispatcher.new
          caps.hook_bus = hook_bus
          memory_driver = @memory_driver ||= ::Sebas::Plugins::CapabilityDispatcher::MemoryDriver.new
          caps.register("memory_driver.write") do |plugin_id, params, context, replay_key|
            # 幂等键派生（M3-WP5 review）：task 重放身份（工具面 idempotency_key
            # 随 Request 透传）与 plugin_id、内容指纹共同编码——同 task 同内容
            # 重放命中同 key（gate/write memo 一并复用），不同 task 不误并；
            # 无 task 身份（hook 路径）不 memo。hook_bus 显式传参：重载换总线
            # 不随实例（实例跨重载复用）
            key = ::Sebas::Plugins::CapabilityDispatcher::MemoryDriver.idempotency_key(replay_key, plugin_id, params)
            memory_driver.write(plugin_id, params, context, hook_bus: hook_bus, idempotency_key: key)
          end
          cache_store = @plugin_cache_store ||= ::Sebas::Plugins::VersionedCacheStore.new
          cache_store.register_capabilities(
            caps,
            version_provider: ->(plugin_id : String) { registry.plugin(plugin_id).try(&.manifest.version) || "0.0.0" },
            config_provider: plugin_config_provider
          )
          runner.context_capability_handler = ->(plugin : ::Sebas::Plugins::LoadedPlugin, capability : String, params : JSON::Any, req_ctx : JSON::Any, replay_key : String?) do
            caps.dispatch(plugin.id, capability, params, build_capability_context(plugin.id, req_ctx), replay_key)
          end

          @plugin_dispatch = dispatch
          @plugin_tool_names = dispatch.register_tools_into(tools)
          @hook_bus = hook_bus # 全部就绪才换引用（all-or-nothing）
          Log.info { "plugins loaded: #{report.loaded.join(",")} (tools: #{@plugin_tool_names.size})" }
          true
        rescue ex : ::Exception
          Log.error(exception: ex) { "plugins face wiring failed: #{ex.message}" }
          @plugin_dispatch = nil
          @plugin_tool_names = [] of String
          @hook_bus = ::Sebas::Plugins::HookBus.disabled # 注入点一致：hook 门面随工具面同代停用
          false
        end

        # scope 注入（§12.10）：plugin_id 恒由宿主覆盖，并只白名单透传宿主
        # 原始 request.context 中的 agent_id/account_id/session_key 身份字段。
        private def build_capability_context(plugin_id : String, req_ctx : JSON::Any) : JSON::Any
          host_ctx = {} of String => JSON::Any
          if raw_ctx = req_ctx.as_h?
            {"agent_id", "account_id", "session_key"}.each do |field|
              if val = raw_ctx[field]?.try(&.as_s?)
                host_ctx[field] = JSON::Any.new(val) unless val.empty?
              end
            end
          end
          host_ctx["plugin_id"] = JSON::Any.new(plugin_id)
          JSON::Any.new(host_ctx)
        end

        # gateway 生命周期 hook 触发（M3-WP5，#17）：单行门面，保 gateway.cr
        # 400 行体量闸（GatewayDispatch 拆分回归 spec）
        def fire_gateway_start : Nil
          @hook_bus.observe("gateway.start", JSON.parse("{}"), JSON.parse("{}"))
        end

        def fire_gateway_stop : Nil
          @hook_bus.observe("gateway.stop", JSON.parse("{}"), JSON.parse("{}"))
        end

        # message.received（渠道验真/去重/解析完成后、路由前 observe）
        def observe_message_received(message : ::Sebas::Platform::Bus::InboundMessage) : Nil
          received = JSON.parse(JSON.build do |json|
            json.object do
              json.field "channel", message.channel_type
              json.field "account_id", message.account_id
              json.field "peer", message.peer
              json.field "message_id", message.event_id
              json.field "size", message.content.bytesize
            end
          end)
          @hook_bus.observe("message.received", JSON.parse("{}"), received)
        end

        def inject_runtime_hooks(runtime : ::Sebas::Agents::AgentRuntime,
                                 hook_bus : ::Sebas::Plugins::HookBus) : Nil
          runtime.hook_bus = hook_bus # agent/llm 域注入（turn 级 Budget 总线由 agent_turn 传入）
        end

        # 归档压缩接线（M3-WP5 review + M7.9-WP1 #424）：CompactionRunner +
        # 生产 compactor（LLM 摘要，走该 agent 绑定 Provider）。archive 与闲置
        # 封口共享同一 runner/compactor，真实触发 before/after。
        # Provider 取用失败（agent 未配置 provider）在压缩期抛异常 → runner
        # 跳过 after、归档继续（§12.11），不在装配期 fail-closed 阻断启动。
        def wire_compaction : Nil
          compactor = compaction_compactor
          runner = ::Sebas::Sessions::Compaction::CompactionRunner.new(@hook_bus)
          @lifecycle_store.compaction_runner = runner
          @lifecycle_store.session_compactor = compactor
          # 闲置封口作业（M4x-TopicSeg-WP2 #540）：独立 supervisor 子树共享同一
          # runner/compactor（#424 起为 LLM 摘要压缩器）。
          # 热更新会再次进入本方法（gateway_reload.cr）：复用运行中的实例、只换
          # runner/compactor——重建实例会既未 start 也漏 stop（#554 核验 m2）。
          if sealer = @idle_sealer
            sealer.runner = runner
            sealer.compactor = compactor
          else
            @idle_sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(
              @store, @lifecycle_store, runner, compactor)
          end
          wire_memory_consolidator
          wire_transcript_indexer
        end

        # 生产压缩器：provider_for 按 agent 取 Gateway 池中实例（与用户 turn
        # 同一来源，热更新换 provider 后下个 turn 即生效）。工厂抛错时压缩失败，
        # 不影响装配与归档。
        private def compaction_compactor : ::Sebas::Sessions::Compaction::SessionCompactor
          ::Sebas::Sessions::Compaction::LLMCompactor.new(->(agent_id : String) {
            agent = @config.agents[agent_id]?
            raise "compaction: unknown agent '#{agent_id}'" if agent.nil?
            @providers.for_agent(agent_id) { @provider_factory.call(agent, nil) }
          })
        end

        private def wire_hook_faces : Nil
          @executor.hook_bus = @hook_bus        # 工具域注入
          @lifecycle_store.hook_bus = @hook_bus # session 域注入
          if send_tool = @tools_registry.find("message.send").as?(Tools::MessageSendTool)
            send_tool.hook_bus = @hook_bus # 消息域注入
          end
        end
      end
    end
  end
end

# 尾拼压缩器（SessionCompactor 的确定性实现）：全量转写尾部拼接为摘要。
# #424 起生产装配改用 `Sessions::Compaction::LLMCompactor`；本类保留为
# 离线/降级口径与既有 spec 的确定性桩，生产路径不再引用。
class CompactionTailCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    summary = transcript.last(50).join("\n")[0, 2000]
    ::Sebas::Sessions::Compaction::CompactionResult.new(
      summary, summary.size, transcript.size - Math.min(transcript.size, 50))
  end
end
