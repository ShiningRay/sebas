# frozen_string_literal: true

require "../platform/config/schema"

# Agent 名册配置投影（M12.4-WP2 #1049，契约 agent-roster-discovery.md §5.3）：
# 只读取配置里的 agents 哈希并投影为固定四字段，按 id 字典序；不读 AgentRegistry、
# 磁盘或会话，不做 IO。工具 agents.list 与管理面 agents.list 共用本纯函数。
# M12.4-WP3 #1050：同模块提供 system prompt 紧凑名册纯渲染（§5.4），由 turn 快照
# 的 agents 驱动；有界、净化、按 Unicode 标量截断且同输入字节稳定。
module Sebas
  module Agents
    module AgentRoster
      record Entry, id : String, display_name : String?, category : String?, tags : Array(String)

      MAX_PROMPT_ENTRIES =   32
      MAX_PROMPT_BYTES   = 4096
      MAX_FIELD_SCALARS  =   64
      MAX_TAGS_PER_LINE  =    8
      PROMPT_HEADER      = "## Agent roster"
      ELLIPSIS           = "…"

      def self.entries(agents : Hash(String, ::Sebas::Platform::Config::AgentConfig)) : Array(Entry)
        ids = agents.keys
        ids.sort!
        ids.map do |id|
          agent = agents[id]
          Entry.new(
            id: id,
            display_name: agent.display_name,
            category: agent.category,
            tags: agent.tags.dup,
          )
        end
      end

      # 名册 prompt 渲染纯函数（契约 §5.4 / E6–E8）：空名册返回空串（不注入）；
      # 按 id 升序最多 32 条、整段 ≤4 KiB UTF-8；超量由调用方提示 agents.list。
      def self.prompt(agents : Hash(String, ::Sebas::Platform::Config::AgentConfig)) : String
        render_prompt(entries(agents))
      end

      def self.render_prompt(entries : Array(Entry)) : String
        sorted = entries.sort_by(&.id)
        return "" if sorted.empty?
        total = sorted.size
        candidates = sorted[0, Math.min(total, MAX_PROMPT_ENTRIES)].map { |entry| format_prompt_line(entry) }
        included = candidates.size
        loop do
          omitted = total - included
          text = join_prompt(candidates[0, included], omitted)
          return text if text.bytesize <= MAX_PROMPT_BYTES
          break if included == 0
          included -= 1
        end
        join_prompt([] of String, total)
      end

      def self.format_prompt_line(entry : Entry) : String
        id = sanitize_field(entry.id)
        display = sanitize_field(entry.display_name || "")
        display = id if display.empty?
        display = truncate_field(display)
        category = truncate_field(sanitize_field(entry.category || ""))
        tags = entry.tags.map { |tag| truncate_field(sanitize_field(tag)) }.reject(&.empty?)
        String.build do |io|
          io << "- id=" << id << " display_name=" << display
          io << " category=" << category unless category.empty?
          unless tags.empty?
            shown = tags.first(MAX_TAGS_PER_LINE)
            io << " tags=" << shown.join(",")
            omitted = tags.size - shown.size
            io << " (+" << omitted << ")" if omitted > 0
          end
        end
      end

      # CR/LF/控制字符（含 U+2028/U+2029 行分隔符）替换为空格并 trim；
      # scrub 先保证输出合法 UTF-8，字段值无法伪造额外名册行。
      def self.sanitize_field(raw : String) : String
        String.build do |io|
          raw.scrub.each_char do |char|
            if char == '\r' || char == '\n' || char.control? || char.ord == 0x2028 || char.ord == 0x2029
              io << ' '
            else
              io << char
            end
          end
        end.strip
      end

      # 截断到 64 个 Unicode 标量（含省略号标量）；按字符边界切，不破坏 UTF-8。
      def self.truncate_field(value : String) : String
        chars = value.chars
        return value if chars.size <= MAX_FIELD_SCALARS
        chars[0, MAX_FIELD_SCALARS - 1].join + ELLIPSIS
      end

      private def self.join_prompt(lines : Array(String), omitted : Int32) : String
        String.build do |io|
          io << PROMPT_HEADER
          lines.each { |line| io << '\n' << line }
          io << "\n(+" << omitted << " more; call agents.list)" if omitted > 0
        end
      end
    end
  end
end
