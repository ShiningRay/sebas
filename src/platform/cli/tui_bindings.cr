require "../config/schema"
require "../../routing/binding"
require "../../agents/pool" # session_key 的五段键格式（与调度派发同源）

module Sebas
  module Platform
    module CLI
      # TUI 缺省 agent 解析（M7.3-WP0 #571；提案 tui-conversational-console.md §2
      # 「零 binding 启动」）。
      #
      # 语义只有一份，`tui.input`、`sessions.ensure`、`sebas tui` 三处都调用这里，
      # 禁止各写一套：
      #
      # 1. 显式 `channel: tui` binding（经 Routing::Table 按特异性排序）优先；
      # 2. 其次配置里存在名为 `main` 的 agent；
      # 3. 再次配置里只有一个 agent 时的那个；
      # 4. 多 agent 且无 `main` 且无显式 binding 时报错，列出候选与 `--agent` 用法，
      #    绝不静默挑一个。
      #
      # 仅 `tui` 渠道放宽；其它渠道仍由 Routing::Table 解析、缺 binding 即拒。
      module TuiBindings
        extend self

        CHANNEL      = "tui"
        ACCOUNT      = "local"
        DEFAULT_PEER = "operator"

        # 多条候选、无法确定缺省 agent 时的可操作错误。
        class ResolveError < Exception
          getter peer : String
          getter candidates : Array(String)

          def initialize(@peer : String, @candidates : Array(String))
            super(describe(@peer, @candidates))
          end

          private def describe(peer : String, candidates : Array(String)) : String
            listed = candidates.empty? ? "（配置里没有 agent）" : candidates.join(", ")
            "cannot pick a default tui agent for peer #{peer}: #{candidates.size} agents " \
            "configured (#{listed}) and none is named `main`; " \
            "run `sebas tui --agent <id>` or add `bindings: " \
            "[{ channel: tui, account: #{ACCOUNT}, peer: \"#{peer}\", agent: <id> }]`"
          end
        end

        # 显式 binding 解析：与 gateway 入站路由同一张表（BindingRule + 特异性），
        # 避免「配置看着有、CLI 反解不到」的两套判定。
        def explicit_agent(config : ::Sebas::Platform::Config::Config, peer : String = DEFAULT_PEER) : String?
          rules = config.bindings.map do |binding|
            ::Sebas::Routing::BindingRule.new(binding.channel, binding.account || "*",
              binding.peer || "*", binding.agent)
          end
          ::Sebas::Routing::Table.resolve(rules, CHANNEL, ACCOUNT, peer, "local")
        end

        # 缺省 agent：solo 唯一 agent > 显式 binding > main > 唯一 agent；否则 ResolveError。
        def resolve(config : ::Sebas::Platform::Config::Config, peer : String = DEFAULT_PEER) : String
          if solo_id = config.solo_agent_id
            return solo_id
          end
          if agent = explicit_agent(config, peer)
            return agent
          end
          ids = config.agents.keys.sort!
          return "main" if ids.includes?("main")
          return ids.first if ids.size == 1
          raise ResolveError.new(peer, ids)
        end

        # `tui.input` / `sessions.ensure` 的受理判定：agent 必须属于当前配置；
        # solo 只受理唯一 agent；非 solo 显式 binding 存在时仍须一致（提案 §3.1）。
        def accepts?(config : ::Sebas::Platform::Config::Config, peer : String, agent : String) : Bool
          if config.solo?
            return agent == config.solo_agent_id
          end
          return false unless config.agents.has_key?(agent)
          explicit = explicit_agent(config, peer)
          explicit.nil? || explicit == agent
        end

        # `sebas tui` 预登记的会话键集合：`--agent` 给定时只登记该 agent，solo 只登记唯一
        # agent，否则按配置里全部 agent；`agents.list` 的可达集合由调用方再求交。
        def session_keys(config : ::Sebas::Platform::Config::Config, peer : String,
                         only : String? = nil) : Array(String)
          ids = if only
                  [only]
                elsif solo_id = config.solo_agent_id
                  [solo_id]
                else
                  config.agents.keys.sort!
                end
          ids.map { |id| ::Sebas::Agents.session_key(id, ACCOUNT, CHANNEL, peer) }
        end
      end
    end
  end
end
