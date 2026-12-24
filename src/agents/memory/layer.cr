# frozen_string_literal: true

require "time"

module Sebas
  module Agents
    module Memory
      # 五层记忆文件闭集（M11.3-WP1 #956，契约 agent-memory-layers.md §4.1）：
      # soul / memory / user / history / note。层名与路径解析只在本模块定义。
      LAYERS = %w[soul memory user history note]

      enum Layer
        Soul
        Memory
        User
        History
        Note

        # 层名闭集里的规范小写名（Enum#to_s 返回成员名，不直接用）。
        def key : String
          case self
          when Soul    then "soul"
          when Memory  then "memory"
          when User    then "user"
          when History then "history"
          else              "note"
          end
        end
      end

      class MemoryError < ::Exception; end

      class InvalidLayerError < MemoryError; end

      class InvalidNoteDateError < MemoryError; end

      # 每日笔记目录与文件名校验：memory/YYYY-MM-DD.md（严格日期，拒绝路径穿越）。
      NOTES_DIR         = "memory"
      NOTE_DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/

      # 层名解析单点：只接受闭集里的小写规范名。
      def self.layer(name : String) : Layer?
        return Layer::Soul if name == "soul"
        return Layer::Memory if name == "memory"
        return Layer::User if name == "user"
        return Layer::History if name == "history"
        return Layer::Note if name == "note"
        nil
      end

      def self.layer!(name : String) : Layer
        layer(name) ||
          raise InvalidLayerError.new(
            "unknown memory layer: #{name.inspect} (expected one of #{LAYERS.join(", ")})")
      end

      def self.resolve_layer(layer : Layer | String) : Layer
        layer.is_a?(Layer) ? layer : layer!(layer)
      end

      def self.valid_note_date?(date : String) : Bool
        return false unless date.matches?(NOTE_DATE_PATTERN)
        parsed = Time.parse(date, "%Y-%m-%d", Time::Location::UTC)
        parsed.to_s("%Y-%m-%d") == date
      rescue ArgumentError
        false
      end

      def self.validate_note_date!(date : String) : String
        unless valid_note_date?(date)
          raise InvalidNoteDateError.new("invalid note date: #{date.inspect} (expected YYYY-MM-DD)")
        end
        date
      end

      def self.note_filename(date : String) : String
        "#{validate_note_date!(date)}.md"
      end

      def self.parse_note_filename(filename : String) : String?
        return unless filename.ends_with?(".md")
        date = filename[0...-3]
        valid_note_date?(date) ? date : nil
      end

      # 路径解析单点：目录沿用 agents_root/<id>/，每日笔记在 memory/YYYY-MM-DD.md。
      def self.path(agent_dir : Path | String, layer : Layer | String, date : String? = nil) : Path
        resolved = resolve_layer(layer)
        base = Path[agent_dir]
        case resolved
        when Layer::Soul    then base / "SOUL.md"
        when Layer::Memory  then base / "MEMORY.md"
        when Layer::User    then base / "USER.md"
        when Layer::History then base / "HISTORY.md"
        when Layer::Note
          day = date || raise InvalidNoteDateError.new("note layer requires date (YYYY-MM-DD)")
          base / NOTES_DIR / note_filename(day)
        else
          raise InvalidLayerError.new("unknown memory layer")
        end
      end
    end
  end
end
