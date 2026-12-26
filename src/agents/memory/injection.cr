# frozen_string_literal: true

require "./layer"
require "./settings"
require "./store"
require "../../sessions/compaction/token_estimate"
require "../../log"

module Sebas
  module Agents
    module Memory
      # 启动注入的三层组装（M11.3-WP2 #957，契约 agent-memory-layers.md §4.2）：
      # SOUL → MEMORY → USER，各层带固定小标题定界；层缺失（或空白）整层不出现。
      # 各层独立 token 预算，估算口径委托 `Sessions::Compaction::TokenEstimate`
      # （与 IdleSealer#estimate_tokens 同一实现）；超限保留头部并在尾部追加一行
      # 截断标注（注明省略的估算 token 数）；预算 0 不设限。
      #
      # `assemble` 是单一纯函数：输入三层文本与生效预算，输出注入段。
      # 文件读取（每 turn / 每次 fork 快照一次）由 `read_layers` / `for_agent`
      # 承担，不缓存；注入文本不写 transcript、不进日志。
      module Injection
        SOUL_HEADING   = "## SOUL"
        MEMORY_HEADING = "## MEMORY"
        USER_HEADING   = "## USER"

        Log = Sebas::Log.for("agents.memory.injection")

        record Layers, soul : String, memory : String, user : String
        record LayerSection, kind : String, content : String

        # 纯函数组装：三层文本与生效预算 → 注入段。
        # 预算 <= 0 视为不设限（契约 §4.2：预算 0 不设限）。
        def self.assemble(soul : String, memory : String, user : String,
                          soul_budget : Int32, memory_budget : Int32,
                          user_budget : Int32) : String
          sections(soul, memory, user, soul_budget, memory_budget, user_budget)
            .map(&.content).join("\n\n")
        end

        # 与 assemble 同源的分段视图：供 WP3 宿主强制段（SOUL/MEMORY/USER）
        # 与记忆只读视图使用；各段内容带固定小标题，拼接仍与 assemble 逐字节一致。
        def self.sections(soul : String, memory : String, user : String,
                          soul_budget : Int32, memory_budget : Int32,
                          user_budget : Int32) : Array(LayerSection)
          result = [] of LayerSection
          append_section(result, "soul", SOUL_HEADING, soul, soul_budget)
          append_section(result, "memory", MEMORY_HEADING, memory, memory_budget)
          append_section(result, "user", USER_HEADING, user, user_budget)
          result
        end

        # 读一次三层文件（缺失层返回空，不报错、不建文件）。
        def self.read_layers(agent_dir : Path | String) : Layers
          store = Store.new(agent_dir)
          Layers.new(
            read_layer(store, Layer::Soul),
            read_layer(store, Layer::Memory),
            read_layer(store, Layer::User),
          )
        end

        # 单 turn / 单次 fork 快照的注入入口：开关关闭直接返回空串（不读盘）；
        # 否则读一次三层并组装。调用方保证每 turn 只调用一次。
        def self.for_agent(agent_dir : Path | String, inject : Settings::InjectSettings) : String
          return "" unless inject.enabled
          sections_for_agent(agent_dir, inject).map(&.content).join("\n\n")
        end

        # 读一次三层并返回分段（不重复读盘）；gateway 每 turn 用同一份结果同时
        # 生成宿主 SOUL/MEMORY/USER 强制段与记忆只读视图。
        def self.sections_for_agent(agent_dir : Path | String,
                                    inject : Settings::InjectSettings) : Array(LayerSection)
          return [] of LayerSection unless inject.enabled
          layers = read_layers(agent_dir)
          sections(layers.soul, layers.memory, layers.user,
            inject.soul, inject.memory, inject.user)
        end

        # 截断标注文案（尾部追加一行；省略数按估算 token 计）。
        def self.truncation_marker(omitted : Int64) : String
          "[truncated: #{omitted} estimated tokens omitted]"
        end

        private def self.read_layer(store : Store, layer : Layer) : String
          store.read(layer)
        rescue ex : ::Exception
          # 不记正文；读取失败按缺失层处理，不阻断 turn。
          Log.warn { "memory layer read failed (dir=#{store.agent_dir}, layer=#{layer.key}): #{ex.class}" }
          ""
        end

        private def self.append_section(sections : Array(LayerSection), kind : String, heading : String,
                                        text : String, budget : Int32) : Nil
          rendered = render_content(text, budget)
          return if rendered.nil?
          sections << LayerSection.new(kind, "#{heading}\n\n#{rendered}")
        end

        # 空白层视为缺失；超预算保留头部并追加一行截断标注。
        private def self.render_content(text : String, budget : Int32) : String?
          content = text.strip
          return if content.empty?
          return content if budget <= 0

          total = ::Sebas::Sessions::Compaction::TokenEstimate.estimate(content)
          return content if total <= budget.to_i64

          head = prefix_within_budget(content, budget).rstrip
          omitted = total - ::Sebas::Sessions::Compaction::TokenEstimate.estimate(head)
          "#{head}\n#{truncation_marker(omitted)}"
        end

        # 取估算 token 不超过 budget 的最长字符前缀（口径与 TokenEstimate 一致：
        # CJK 字符按 1，其余 4 字符向上取整为 1）。按字符边界切片，不拆多字节。
        private def self.prefix_within_budget(text : String, budget : Int32) : String
          cjk = 0
          other = 0
          count = 0
          text.each_char do |char|
            cjk_char = char.ord >= ::Sebas::Sessions::Compaction::TokenEstimate::CJK_START
            next_cjk = cjk_char ? cjk + 1 : cjk
            next_other = cjk_char ? other : other + 1
            break if next_cjk + (next_other + 3) // 4 > budget
            cjk = next_cjk
            other = next_other
            count += 1
          end
          text[0, count]
        end
      end
    end
  end
end
