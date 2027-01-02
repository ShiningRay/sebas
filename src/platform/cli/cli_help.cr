require "./cli_errors"

# 新 CLI 命令树帮助与未知命令候选（M12.5-WP1 #1055；Proposal §9）。
# WP2–WP5 通过 CommandCatalog.register 登记命令组/子命令，帮助与候选建议
# 自动同源；未登记的命令不会出现在已支持段。
module Sebas
  module Platform
    module CLI
      class HelpEntry
        getter name : String
        getter summary : String
        getter usage : String
        getter subcommands : Array(HelpEntry)
        getter options : Array(String)

        def initialize(@name : String, @summary : String, @usage : String,
                       @subcommands : Array(HelpEntry) = [] of HelpEntry,
                       @options : Array(String) = [] of String)
        end

        def help_text : String
          lines = ["usage: #{@usage}", "", @summary]
          unless @subcommands.empty?
            lines << ""
            lines << "Subcommands:"
            @subcommands.each do |sub|
              lines << "  #{sub.name}\t#{sub.summary}"
            end
          end
          unless @options.empty?
            lines << ""
            lines << "Options:"
            @options.each { |option| lines << "  #{option}" }
          end
          lines.join('\n')
        end
      end

      module CommandCatalog
        LEGACY_COMMANDS     = %w[help version gateway supervisor update tui setup plugin crashwrite mcp hooks accounts agents]
        PREDEFINED_COMMANDS = %w[ipc]

        @@groups = Hash(String, HelpEntry).new
        @@handlers = Hash(String, Proc(Array(String), String?, IO, IO, IO, Int32)).new

        def self.register(entry : HelpEntry) : Nil
          @@groups[entry.name] = entry
        end

        def self.register_handler(name : String, handler : Proc(Array(String), String?, IO, IO, IO, Int32)) : Nil
          @@handlers[name] = handler
        end

        def self.handler(name : String)
          @@handlers[name]?
        end

        def self.entry(name : String) : HelpEntry?
          @@groups[name]?
        end

        def self.entries : Array(HelpEntry)
          @@groups.values.sort_by!(&.name)
        end

        def self.legacy_command?(name : String) : Bool
          LEGACY_COMMANDS.includes?(name)
        end

        def self.known_command?(name : String) : Bool
          legacy_command?(name) || PREDEFINED_COMMANDS.includes?(name) || @@groups.has_key?(name) || !@@handlers[name]?.nil?
        end

        def self.all_names : Array(String)
          names = LEGACY_COMMANDS.dup
          PREDEFINED_COMMANDS.each { |name| names << name unless names.includes?(name) }
          @@groups.each_key { |name| names << name unless names.includes?(name) }
          @@handlers.each_key { |name| names << name unless names.includes?(name) }
          names.uniq
        end

        def self.top_help_lines : Array(String)
          lines = [] of String
          PREDEFINED_COMMANDS.each do |name|
            entry = @@groups[name]?
            lines << "  sebas #{name} <command> [options]                    #{entry ? entry.summary : "Send a raw IPC frame"}"
          end
          @@groups.each do |name, entry|
            next if PREDEFINED_COMMANDS.includes?(name)
            lines << "  #{entry.usage}    #{entry.summary}"
          end
          lines
        end

        def self.help_text(path : Array(String)) : String?
          return unless first = path.first?
          entry = @@groups[first]?
          return unless entry
          if path.size > 1
            tail = path[1..].join(" ")
            sub = entry.subcommands.find { |item| item.name == tail } ||
                  entry.subcommands.find { |item| item.name == path[1] } ||
                  entry.subcommands.find(&.name.starts_with?("#{tail} "))
            return (sub || entry).help_text
          end
          entry.help_text
        end

        def self.suggestions(token : String, limit : Int32 = 3) : Array(String)
          return [] of String if token.empty?
          scored = [] of {Int32, String}
          all_names.each do |candidate|
            distance = levenshtein(token, candidate)
            prefix = candidate.starts_with?(token) || token.starts_with?(candidate)
            threshold = Math.max(2, (token.size / 3.0).ceil.to_i)
            next unless distance <= threshold || prefix
            scored << {distance, candidate}
          end
          scored.sort_by! { |pair| {pair[0], pair[1].size, pair[1]} }
          scored.first(limit).map(&.last)
        end

        private def self.levenshtein(a : String, b : String) : Int32
          a_chars = a.chars
          b_chars = b.chars
          previous = (0..b_chars.size).to_a
          a_chars.each_with_index do |a_char, a_index|
            current = [a_index + 1]
            b_chars.each_with_index do |b_char, b_index|
              cost = a_char == b_char ? 0 : 1
              current << Math.min(Math.min(current[b_index] + 1, previous[b_index + 1] + 1), previous[b_index] + cost)
            end
            previous = current
          end
          previous.last
        end

        register(HelpEntry.new(
          "ipc",
          "Send a raw IPC frame through the running gateway (escape hatch).",
          "sebas ipc <command> [--input <path|->] [--param key=value ...] [options]",
          options: [
            "--input <path|->       Read JSON object body from file or stdin (-)",
            "--param key=value      Add/override a frame field (repeatable; conflicts with --input)",
            "--json | --pretty      Force JSON or human table output; --jq <filter> filters JSON",
            "--timeout <seconds>    Request timeout (default 30; supports ms/s suffix)",
            "--verbose              Trace IPC frames to stderr with sensitive fields redacted",
            "--config, -c <path>    Config file path (global --config also accepted)",
            "Exit codes             0 ok, 1 IPC error, 2 usage/jq missing, 3 connection/handshake, 4 auth, 5 registered not-found, 6 timeout",
          ]
        ))
      end
    end
  end
end
