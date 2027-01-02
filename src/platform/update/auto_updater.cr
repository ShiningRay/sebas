require "../../log"
require "./codes"
require "./state_store"
require "./auto_policy"
require "./checker"

module Sebas
  module Platform
    module Update
      # 自动检查与自动应用执行器（self-update.md §9，M13-WP4 #1144）：gateway 自动
      # 检查 fiber 按 check_interval_minutes 调用 check_once；检查结果写
      # updates/last_check.json 只读投影；仅 auto_apply=true 且各闸全过才调
      # apply_proc（gateway 注入：复用 WP2 Stager 暂存 + WP3 排空路径）。
      class AutoUpdater
        Log = ::Sebas::Log.for("update.auto")

        enum Result
          Noop
          UpToDate
          Skipped
          Applied
          Failed
        end

        def initialize(@root : Path?,
                       @update_cfg : ::Sebas::Platform::Config::UpdateConfig?,
                       @checker : Checker = Checker.new,
                       @idle_probe : Proc(Bool) = -> { true },
                       @apply_proc : Proc(Bool, Bool, Nil) = ->(_major : Bool, _pre : Bool) { nil },
                       @now : Proc(Time) = -> { Time.local })
        end

        def check_once : Result
          root = @root || return Result::Noop
          cfg = @update_cfg || return Result::Noop
          current = StateStore.read_current(root)
          return Result::Noop unless current
          outcome = @checker.check(current.version, cfg.channel)
          write_last_check(root, current.version, outcome, cfg.channel)
          return Result::UpToDate unless outcome.available
          decision = AutoPolicy.evaluate(cfg, current.version, outcome.latest_version,
            outcome.channel, @idle_probe.call, @now.call)
          unless decision.allowed
            Log.info { "auto update skipped: #{decision.reason} (current=#{current.version} latest=#{outcome.latest_version})" }
            return Result::Skipped
          end
          @apply_proc.call(cfg.allow_major?, cfg.allow_prerelease?)
          Result::Applied
        rescue ex : UpdateError
          Log.warn { "auto update check failed: #{ex.message}" }
          Result::Failed
        rescue ex
          Log.warn(exception: ex) { "auto update check failed" }
          Result::Failed
        end

        private def write_last_check(root : Path, current_version : String,
                                     outcome : Checker::Outcome, channel : String) : Nil
          StateStore.write_last_check(root, StateStore::LastCheck.new(
            StateStore::STATE_SCHEMA_VERSION, @now.call.to_rfc3339, current_version,
            outcome.latest_version, channel, outcome.available))
        rescue ex
          Log.warn(exception: ex) { "last_check write failed" }
        end
      end
    end
  end
end
