# frozen_string_literal: true

require "./cli_p0_catalog"

# M12.5-WP3 #1057：P1 agents 命令（agents.get / agents.create CLI）注册。
# P0Catalog.commands 保持 §4.1 P0 闭集不变；P1 仅在 agents 组扩展子命令，
# 复用同一 P0Runner 参数/输出/退出码并沿用服务端命令单源/认证。
module Sebas
  module Platform
    module CLI
      module P1Catalog
        extend self

        def self.agent_commands : Array(P0Command)
          [
            P0Catalog.cmd("agents", %w[get], "agents.get", "Get one configured agent",
              positionals: [P0Catalog.pos("agent_id", "<id>", required: false)],
              flags: [
                P0Catalog.flag("--agent-id", "agent_id", value_name: "<id>",
                  description: "Agent id (alternative to positional)"),
              ],
              required: ["agent_id"],
              usage: "sebas agents get <id> [options]"),
            P0Catalog.cmd("agents", %w[create], "agents.create", "Create an agent with M10.5 transaction/rollback",
              positionals: [P0Catalog.pos("agent_id", "<id>", required: false)],
              flags: [
                P0Catalog.flag("--agent-id", "agent_id", value_name: "<id>",
                  description: "Agent id (alternative to positional)"),
                P0Catalog.flag("--template", "template", value_name: "<template>",
                  description: "Clone template agent directory (omit for a fresh agent)"),
                P0Catalog.flag("--display-name", "display_name", value_name: "<name>",
                  description: "Display name (max 80 chars)"),
                P0Catalog.flag("--model", "model", value_name: "<model>",
                  description: "Model id (defaults to template/main inheritance)"),
                P0Catalog.flag("--tags", "tags", :csv_strings, repeatable: true, value_name: "<tag>",
                  description: "Agent tag (repeatable or comma-separated)"),
                P0Catalog.flag("--persona-patch", "persona_patch", value_name: "<text>",
                  description: "Persona patch appended to SOUL.md"),
                P0Catalog.flag("--avatar", "avatar", value_name: "<emoji|url>",
                  description: "Emoji or absolute http(s) avatar URL"),
                P0Catalog.flag("--provider", "provider", value_name: "<name>",
                  description: "Provider name override"),
                P0Catalog.flag("--memory-window", "memory_window", :int, value_name: "<n>",
                  description: "Memory window override"),
                P0Catalog.flag("--tools-allow", "tools_allow", :csv_strings, repeatable: true, value_name: "<tool>",
                  description: "Allowed tool name (repeatable or comma-separated)"),
                P0Catalog.flag("--category", "category", value_name: "<name>",
                  description: "Agent category (max 64 chars)"),
              ],
              required: ["agent_id"],
              usage: "sebas agents create <id> [--template <template>] [--display-name <name>] [--model <model>] [--tags <tag>...] [--persona-patch <text>] [--avatar <emoji|url>] [--provider <name>] [--memory-window <n>] [--tools-allow <tool>...] [--category <name>] [options]"),
          ]
        end

        def self.agent_group_commands : Array(P0Command)
          P0Catalog.commands_for("agents") + agent_commands
        end

        # M12.5-WP4 #1058：messages.send CLI（异步 ACK，不等待 turn 完成）。
        def self.message_commands : Array(P0Command)
          [
            P0Catalog.cmd("message", %w[send], "messages.send", "Send an async user message to an agent",
              positionals: [P0Catalog.pos("agent_id", "<id>", required: false)],
              flags: [
                P0Catalog.flag("--agent-id", "agent_id", value_name: "<id>",
                  description: "Agent id (alternative to positional)"),
                P0Catalog.flag("--text", "text", value_name: "<text>",
                  description: "Message text (UTF-8, max 32768 bytes, sent as-is)"),
                P0Catalog.flag("--session-key", "session_key", value_name: "<key>",
                  description: "Explicit five-segment session key (second segment must equal agent_id)"),
                P0Catalog.flag("--idempotency-key", "idempotency_key", value_name: "<key>",
                  description: "Optional idempotency key (max 128 bytes, short-window dedup)"),
              ],
              required: ["agent_id", "text"],
              usage: "sebas message send <agent_id> --text <text> [--session-key <key>] [--idempotency-key <key>] [options]"),
          ]
        end

        def self.register! : Nil
          return if @@registered
          @@registered = true
          commands = agent_group_commands
          subcommands = commands.map do |command|
            HelpEntry.new(
              command.words.join(" "),
              "#{command.summary} — usage: #{command.usage} (IPC: #{command.ipc})",
              command.usage,
              options: P0Catalog.flag_help_lines(command),
            )
          end
          subcommands.reject!(&.name.empty?)
          CommandCatalog.register(HelpEntry.new(
            "agents",
            "List/get/create/import configured agents (IPC: agents.list/get/create)",
            "sebas agents list [options]",
            subcommands: subcommands,
            options: P0Catalog::COMMON_OPTION_LINES,
          ))
          CommandCatalog.register_handler(
            "agents",
            ->(args : Array(String), global_config : String?, stdin : IO, stdout : IO, stderr : IO) : Int32 do
              P0Runner.run_group("agents", commands, args, global_config, stdin, stdout, stderr)
            end,
          )
          register_message_group
        end

        # message 组（M12.5-WP4 #1058）：P1 新组，复用 P0Runner 参数/输出/退出码。
        private def self.register_message_group : Nil
          commands = message_commands
          subcommands = commands.map do |command|
            HelpEntry.new(
              command.words.join(" "),
              "#{command.summary} — usage: #{command.usage} (IPC: #{command.ipc})",
              command.usage,
              options: P0Catalog.flag_help_lines(command),
            )
          end
          CommandCatalog.register(HelpEntry.new(
            "message",
            "Send async user messages to agents (IPC: messages.send)",
            "sebas message send <agent_id> --text <text> [options]",
            subcommands: subcommands,
            options: P0Catalog::COMMON_OPTION_LINES,
          ))
          CommandCatalog.register_handler(
            "message",
            ->(args : Array(String), global_config : String?, stdin : IO, stdout : IO, stderr : IO) : Int32 do
              P0Runner.run_group("message", commands, args, global_config, stdin, stdout, stderr)
            end,
          )
        end

        @@registered = false
      end
    end
  end
end

Sebas::Platform::CLI::P1Catalog.register!
