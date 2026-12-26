# frozen_string_literal: true

require "./cli_p0_model"
require "./cli_p0_runner"
require "./cli_p0_events"

# M12.5-WP2 #1056：契约 §4.1 P0 命令树目录（仅既有 IPC 命令，不升格 12-02 后新增管理命令）。
# 命令定义与 flag→payload 映射是唯一处；help 与候选同源注册到 CommandCatalog。
module Sebas
  module Platform
    module CLI
      module P0Catalog
        extend self

        GROUP_SPECS = [
          {"agents", "List configured agents (IPC: agents.list)", "sebas agents list [options]"},
          {"templates", "Template library list/clone (IPC: templates.list/clone)", "sebas templates <list|clone> [options]"},
          {"sessions", "Sessions read/steer/lifecycle/archive/gc/queue (IPC: sessions.*)", "sebas sessions <list|read|steer|lifecycle|dormant|archive|gc|queue> [options]"},
          {"runs", "Workflow runs view (IPC: runs.list/get)", "sebas runs <list|get> [options]"},
          {"approvals", "Approval queue decisions (IPC: approvals.pending/approve/deny)", "sebas approvals <list|approve|deny> [options]"},
          {"commitments", "Commitments management (IPC: commitments.*)", "sebas commitments <list|get|create|update|pause|snooze|complete|cancel> [options]"},
          {"today", "Today view and day-end ops (IPC: today.view/dayend)", "sebas today <view|dayend> [options]"},
          {"checkpoints", "Commitment checkpoints (IPC: checkpoints.list)", "sebas checkpoints list [commitment_id] [options]"},
          {"deliveries", "Reminder deliveries (IPC: deliveries.list)", "sebas deliveries list [commitment_id] [options]"},
          {"health", "Gateway health snapshot (IPC: system.health)", "sebas health [options]"},
          {"config", "Config status/reload/scheduling (IPC: config.*)", "sebas config <status|reload|scheduling> [options]"},
          {"metrics", "Scheduling metrics (IPC: metrics.scheduling)", "sebas metrics scheduling [options]"},
          {"events", "Bounded event stream (IPC: events.subscribe)", "sebas events subscribe [--limit <n>] [--duration <secs>] [options]"},
        ]

        COMMON_OPTION_LINES = [
          "--json | --pretty      Force JSON or human table output; --jq <filter> filters JSON",
          "--timeout <seconds>    Request timeout (default 30; supports ms/s suffix)",
          "--input <path|->       Read JSON object body from file or stdin (-)",
          "--verbose              Trace IPC frames to stderr with sensitive fields redacted",
          "--config, -c <path>    Config file path (global --config also accepted)",
          "Exit codes             0 ok, 1 IPC error, 2 usage/jq missing, 3 connection/handshake, 4 auth, 5 registered not-found, 6 timeout",
        ]

        @@registered = false

        def self.flag(name : String, key : String? = nil, kind : Symbol = :string,
                      repeatable : Bool = false, value_name : String = "VALUE",
                      description : String = "") : P0Flag
          P0Flag.new(name, key, kind, repeatable, value_name, description)
        end

        def self.pos(key : String, name : String? = nil, required : Bool = true) : P0Positional
          P0Positional.new(key, name, required)
        end

        def self.cmd(group : String, words : Array(String), ipc : String, summary : String,
                     positionals : Array(P0Positional) = [] of P0Positional,
                     flags : Array(P0Flag) = [] of P0Flag,
                     required : Array(String)? = nil, usage : String? = nil) : P0Command
          P0Command.new(group, words, ipc, summary, usage, positionals, flags, required)
        end

        private def self.session_key_flag : P0Flag
          flag("--session-key", "session_key", value_name: "<key>", description: "Session key (alternative to positional)")
        end

        private def self.id_flag : P0Flag
          flag("--id", "id", description: "Target id (alternative to positional)")
        end

        def self.build_commands : Array(P0Command)
          commands = [] of P0Command

          # agents
          commands << cmd("agents", %w[list], "agents.list", "List configured agents")

          # templates
          commands << cmd("templates", %w[list], "templates.list", "List template library entries")
          commands << cmd("templates", %w[clone], "templates.clone", "Clone a template agent",
            positionals: [pos("template", "<template>"), pos("new_id", "<new_id>")],
            flags: [flag("--persona-patch", "persona_patch", value_name: "<text>", description: "Append persona patch text")],
            required: ["template", "new_id"],
            usage: "sebas templates clone <template> <new_id> [--persona-patch <text>] [options]")

          # sessions
          commands << cmd("sessions", %w[list], "sessions.list", "List sessions",
            flags: [
              flag("--status", "status", description: "Status filter"),
              flag("--kind", "kind", description: "Kind filter"),
              flag("--agent-id", "agent_id", value_name: "<id>", description: "Agent id filter"),
            ])
          commands << cmd("sessions", %w[read], "sessions.read", "Read session transcript",
            positionals: [pos("session_key", "<session_key>")],
            flags: [
              session_key_flag,
              flag("--after-cursor", "after_cursor", :int, value_name: "<n>", description: "Return entries after cursor"),
              flag("--limit", "limit", :int, value_name: "<n>", description: "Maximum entries (1..1000)"),
            ],
            required: ["session_key"],
            usage: "sebas sessions read <session_key> [--after-cursor <n>] [--limit <n>] [options]")
          commands << cmd("sessions", %w[steer], "sessions.steer", "Submit a steer correction",
            positionals: [pos("session_key", "<session_key>")],
            flags: [
              session_key_flag,
              flag("--payload", "payload", value_name: "<text>", description: "Correction text"),
              flag("--turn-id", "target_turn_id", value_name: "<id>", description: "Target turn id"),
              flag("--generation", "target_generation", :int, value_name: "<n>", description: "Target generation"),
            ],
            required: ["session_key", "payload"],
            usage: "sebas sessions steer <session_key> --payload <text> [--turn-id <id>] [--generation <n>] [options]")
          commands << cmd("sessions", %w[steer get], "sessions.steer.get", "Read steer history",
            positionals: [pos("session_key", "<session_key>")],
            flags: [session_key_flag],
            required: ["session_key"],
            usage: "sebas sessions steer get <session_key> [options]")
          commands << cmd("sessions", %w[lifecycle], "sessions.lifecycle", "List session lifecycle rows",
            flags: [flag("--status", "status", description: "Lifecycle status filter")],
            usage: "sebas sessions lifecycle [--status <status>] [options]")
          commands << cmd("sessions", %w[dormant], "sessions.dormant", "Mark inactive sessions dormant",
            flags: [flag("--older-than-days", "older_than_days", :int, value_name: "<n>", description: "Inactivity days")],
            usage: "sebas sessions dormant [--older-than-days <n>] [options]")
          commands << cmd("sessions", %w[archive], "sessions.archive", "Archive a session",
            positionals: [pos("session_key", "<session_key>")],
            flags: [session_key_flag],
            required: ["session_key"],
            usage: "sebas sessions archive <session_key> [options]")
          commands << cmd("sessions", %w[gc], "sessions.gc", "Collect archived session transcripts",
            flags: [
              flag("--archive-dir", "archive_dir", value_name: "<dir>", description: "Archive output directory"),
              flag("--confirm", "confirm", :flag, description: "Required confirmation for GC"),
            ],
            required: ["confirm"],
            usage: "sebas sessions gc [--archive-dir <dir>] --confirm [options]")
          commands << cmd("sessions", %w[queue get], "sessions.queue.get", "Inspect session scheduling queue",
            positionals: [pos("session_key", "<session_key>")],
            flags: [session_key_flag],
            required: ["session_key"],
            usage: "sebas sessions queue get <session_key> [options]")
          commands << cmd("sessions", %w[queue flush], "sessions.queue.flush", "Flush session scheduling bucket",
            positionals: [pos("session_key", "<session_key>")],
            flags: [session_key_flag],
            required: ["session_key"],
            usage: "sebas sessions queue flush <session_key> [options]")

          # runs
          commands << cmd("runs", %w[list], "runs.list", "List workflow runs",
            flags: [flag("--state", "state", value_name: "<unfinished|terminal|all>", description: "Run state filter")],
            usage: "sebas runs list [--state <unfinished|terminal|all>] [options]")
          commands << cmd("runs", %w[get], "runs.get", "Show one workflow run",
            positionals: [pos("run_id", "<run_id>")],
            flags: [flag("--run-id", "run_id", value_name: "<run_id>", description: "Run id (alternative to positional)")],
            required: ["run_id"],
            usage: "sebas runs get <run_id> [options]")

          # approvals
          commands << cmd("approvals", %w[list], "approvals.pending", "List pending approvals")
          commands << cmd("approvals", %w[approve], "approvals.approve", "Approve a pending request",
            positionals: [pos("id", "<id>")],
            flags: [id_flag, flag("--by", "by", value_name: "<name>", description: "Approver name")],
            required: ["id"],
            usage: "sebas approvals approve <id> [--by <name>] [options]")
          commands << cmd("approvals", %w[deny], "approvals.deny", "Deny a pending request",
            positionals: [pos("id", "<id>")],
            flags: [id_flag, flag("--by", "by", value_name: "<name>", description: "Approver name")],
            required: ["id"],
            usage: "sebas approvals deny <id> [--by <name>] [options]")

          # commitments
          commands << cmd("commitments", %w[list], "commitments.list", "List commitments",
            flags: [flag("--state", "state", description: "Commitment state filter")])
          commands << cmd("commitments", %w[get], "commitments.get", "Show one commitment",
            positionals: [pos("id", "<id>")],
            flags: [id_flag],
            required: ["id"],
            usage: "sebas commitments get <id> [options]")
          commands << cmd("commitments", %w[create], "commitments.create", "Create a commitment",
            positionals: [pos("outcome", "[outcome]", required: false)],
            flags: [
              flag("--outcome", "outcome", value_name: "<text>", description: "Commitment outcome"),
              flag("--state", "state", value_name: "<state>", description: "Initial state (default dormant)"),
              flag("--source", "source", description: "Source label"),
              flag("--owner", "owner", description: "Owner (default user)"),
              flag("--due-at", "due_at", value_name: "<time>", description: "Due instant"),
              flag("--prepare-window", "prepare_window", description: "Prepare window"),
              flag("--completion-condition", "completion_condition", description: "Completion condition"),
              flag("--followup-policy", "followup_policy", description: "Followup policy JSON/text"),
              flag("--clarify-by", "clarify_by", value_name: "<time>", description: "Clarification deadline"),
              flag("--next-wake-at", "next_wake_at", value_name: "<time>", description: "Next wake instant"),
              flag("--missing-fields", "missing_fields", :strings, repeatable: true, value_name: "<field>", description: "Missing field (repeatable)"),
            ],
            required: ["outcome"],
            usage: "sebas commitments create --outcome <text> [options]")
          commands << cmd("commitments", %w[update], "commitments.update", "Update commitment fields",
            positionals: [pos("id", "<id>")],
            flags: [
              id_flag,
              flag("--outcome", "outcome", description: "Commitment outcome"),
              flag("--source", "source", description: "Source label"),
              flag("--prepare-window", "prepare_window", description: "Prepare window"),
              flag("--completion-condition", "completion_condition", description: "Completion condition"),
              flag("--followup-policy", "followup_policy", description: "Followup policy"),
              flag("--remind-policy", "remind_policy", description: "Remind policy"),
              flag("--paused", "paused", :bool_value, value_name: "true|false", description: "Paused flag"),
            ],
            required: ["id"],
            usage: "sebas commitments update <id> [--outcome <text>] [--paused true|false] [options]")
          commands << cmd("commitments", %w[pause], "commitments.pause", "Pause a commitment",
            positionals: [pos("id", "<id>")], flags: [id_flag], required: ["id"],
            usage: "sebas commitments pause <id> [options]")
          commands << cmd("commitments", %w[snooze], "commitments.snooze", "Snooze a commitment",
            positionals: [pos("id", "<id>")],
            flags: [
              id_flag,
              flag("--next-wake-at", "next_wake_at", value_name: "<time>", description: "Future wake instant"),
              flag("--condition", "condition", description: "Wake condition"),
            ],
            required: ["id"],
            usage: "sebas commitments snooze <id> [--next-wake-at <time>] [--condition <text>] [options]")
          commands << cmd("commitments", %w[complete], "commitments.complete", "Complete a commitment",
            positionals: [pos("id", "<id>")], flags: [id_flag], required: ["id"],
            usage: "sebas commitments complete <id> [options]")
          commands << cmd("commitments", %w[cancel], "commitments.cancel", "Cancel a commitment",
            positionals: [pos("id", "<id>")], flags: [id_flag], required: ["id"],
            usage: "sebas commitments cancel <id> [options]")

          # today
          commands << cmd("today", %w[view], "today.view", "Show today view",
            flags: [
              flag("--owner", "owner", description: "Owner (default user)"),
              flag("--capacity", "capacity", :int, value_name: "<n>", description: "Daily capacity"),
            ],
            usage: "sebas today view [--owner <name>] [--capacity <n>] [options]")
          commands << cmd("today", %w[dayend], "today.dayend", "Apply a day-end operation",
            positionals: [pos("id", "[id]", required: false)],
            flags: [
              flag("--id", "id", value_name: "<id>", description: "Commitment id (alternative to positional)"),
              flag("--op", "op", value_name: "<op>", description: "complete|reschedule|narrow|to_inbox"),
              flag("--new-planned-at", "new_planned_at", value_name: "<time>", description: "New planned time"),
              flag("--reason", "reason", description: "Operation reason"),
              flag("--completion-condition", "completion_condition", description: "Narrow condition"),
            ],
            required: ["id", "op"],
            usage: "sebas today dayend --id <commitment_id> --op <complete|reschedule|narrow|to_inbox> [options]")

          # checkpoints / deliveries
          commands << cmd("checkpoints", %w[list], "checkpoints.list", "List commitment checkpoints",
            positionals: [pos("commitment_id", "[commitment_id]", required: false)],
            flags: [flag("--commitment-id", "commitment_id", value_name: "<id>", description: "Commitment id")],
            required: [] of String,
            usage: "sebas checkpoints list [commitment_id] [options]")
          commands << cmd("deliveries", %w[list], "deliveries.list", "List reminder deliveries",
            positionals: [pos("commitment_id", "[commitment_id]", required: false)],
            flags: [flag("--commitment-id", "commitment_id", value_name: "<id>", description: "Commitment id")],
            required: [] of String,
            usage: "sebas deliveries list [commitment_id] [options]")

          # health
          commands << cmd("health", [] of String, "system.health", "Show gateway health",
            usage: "sebas health [options]")

          # config
          commands << cmd("config", %w[status], "config.status", "Show config reload status",
            usage: "sebas config status [options]")
          commands << cmd("config", %w[reload], "config.reload", "Trigger config reload",
            usage: "sebas config reload [options]")
          commands << cmd("config", %w[scheduling get], "config.scheduling.get", "Show effective scheduling policy",
            usage: "sebas config scheduling get [options]")
          commands << cmd("config", %w[scheduling validate], "config.scheduling.validate", "Validate scheduling overlay YAML",
            flags: [
              flag("--scope", "scope", value_name: "<scope>", description: "gateway or agent:<name>"),
              flag("--yaml", "yaml", value_name: "<yaml>", description: "Overlay YAML patch"),
            ],
            required: ["yaml"],
            usage: "sebas config scheduling validate [--scope <scope>] --yaml <yaml> [options]")
          commands << cmd("config", %w[scheduling update], "config.scheduling.update", "Apply scheduling overlay YAML",
            flags: [
              flag("--scope", "scope", value_name: "<scope>", description: "gateway or agent:<name>"),
              flag("--yaml", "yaml", value_name: "<yaml>", description: "Overlay YAML patch"),
              flag("--operator", "operator", description: "Operator label"),
              flag("--expected-revision", "expected_revision", :int, value_name: "<n>", description: "Expected revision"),
              flag("--flush-on-policy-change", "flush_on_policy_change", :flag, description: "Flush collecting queues"),
            ],
            required: ["yaml"],
            usage: "sebas config scheduling update [--scope <scope>] --yaml <yaml> [options]")
          commands << cmd("config", %w[scheduling reset], "config.scheduling.reset", "Reset scheduling overlay",
            flags: [
              flag("--scope", "scope", value_name: "<scope>", description: "gateway or agent:<name>"),
              flag("--expected-revision", "expected_revision", :int, value_name: "<n>", description: "Expected revision"),
            ],
            usage: "sebas config scheduling reset [--scope <scope>] [options]")

          # metrics
          commands << cmd("metrics", %w[scheduling], "metrics.scheduling", "Show scheduling metrics",
            usage: "sebas metrics scheduling [options]")

          # events（由 P0Events 专用执行器处理；此处仅供 help/目录登记）
          commands << cmd("events", %w[subscribe], "events.subscribe", "Subscribe to the bounded event stream",
            flags: [
              flag("--limit", "limit", :int, value_name: "<n>", description: "Stop after N events"),
              flag("--duration", "duration", value_name: "<secs>", description: "Stop after S seconds (default 30)"),
            ],
            usage: "sebas events subscribe [--limit <n>] [--duration <secs>] [options]")
          commands
        end

        @@commands : Array(P0Command)? = nil

        def self.commands : Array(P0Command)
          @@commands ||= build_commands
        end

        def self.commands_for(group : String) : Array(P0Command)
          commands.select { |command| command.group == group }
        end

        def self.help_for(group : String) : HelpEntry?
          entry = CommandCatalog.entry(group)
          entry
        end

        private def self.flag_help_lines(command : P0Command) : Array(String)
          lines = command.flags.map do |flag|
            value = flag.takes_value? ? " <#{flag.value_name}>" : ""
            repeat = flag.repeatable? ? " (repeatable)" : ""
            "#{flag.name}#{value}#{repeat}  #{flag.description}"
          end
          lines + COMMON_OPTION_LINES
        end

        private def self.register_group(group : String, summary : String, usage : String) : Nil
          group_commands = commands_for(group)
          subcommands = group_commands.map do |command|
            HelpEntry.new(
              command.words.join(" "),
              "#{command.summary} — usage: #{command.usage} (IPC: #{command.ipc})",
              command.usage,
              options: flag_help_lines(command),
            )
          end
          subcommands.reject!(&.name.empty?)
          CommandCatalog.register(HelpEntry.new(group, summary, usage, subcommands: subcommands, options: COMMON_OPTION_LINES))
        end

        private def self.handler_for(group : String) : Proc(Array(String), String?, IO, IO, IO, Int32)
          if group == "events"
            ->(args : Array(String), global_config : String?, stdin : IO, stdout : IO, stderr : IO) : Int32 do
              P0Events.run(args, global_config, stdin, stdout, stderr)
            end
          else
            group_commands = commands_for(group)
            ->(args : Array(String), global_config : String?, stdin : IO, stdout : IO, stderr : IO) : Int32 do
              P0Runner.run_group(group, group_commands, args, global_config, stdin, stdout, stderr)
            end
          end
        end

        def self.register! : Nil
          return if @@registered
          @@registered = true
          GROUP_SPECS.each do |group, summary, usage|
            register_group(group, summary, usage)
            CommandCatalog.register_handler(group, handler_for(group))
          end
        end
      end
    end
  end
end

Sebas::Platform::CLI::P0Catalog.register!
