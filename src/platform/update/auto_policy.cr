require "../config/update_config"
require "./version"

module Sebas
  module Platform
    module Update
      # 自动应用策略评估（self-update.md §9，M13-WP4 #1144）：纯函数、无 IO。
      # 仅 auto_apply=true 时评估，且须同时满足：stable 渠道（配置与清单）、
      # 非 major（除非显式 allow_major）、非 prerelease（除非显式 allow_prerelease）、
      # 空闲、维护窗口（若配置）。拒绝路径返回可读 reason。
      module AutoPolicy
        extend self

        record Decision, allowed : Bool, reason : String?

        private def reject(reason : String) : Decision
          Decision.new(false, reason)
        end

        def evaluate(update_cfg : ::Sebas::Platform::Config::UpdateConfig?, current_version : String,
                     latest_version : String, manifest_channel : String, idle : Bool,
                     now : Time = Time.local) : Decision
          cfg = update_cfg || return reject("auto_apply_disabled")
          return reject("auto_apply_disabled") unless cfg.auto_apply?
          return reject("channel_not_stable") unless cfg.channel == "stable" && manifest_channel == "stable"
          if reason = version_gate(cfg, current_version, latest_version)
            return reject(reason)
          end
          return reject("busy") unless idle
          if window = cfg.maintenance_window
            return reject("outside_maintenance_window") unless window_open?(window, now)
          end
          Decision.new(true, nil)
        end

        # 版本闸：可解析、确为新版、prerelease 与 major 需显式开关；返回拒绝原因或 nil。
        private def version_gate(cfg : ::Sebas::Platform::Config::UpdateConfig,
                                 current_version : String, latest_version : String) : String?
          latest = begin
            SemVer.parse(latest_version)
          rescue SemVer::BadVersionError
            return "bad_version"
          end
          current = begin
            SemVer.parse(current_version)
          rescue SemVer::BadVersionError
            return "bad_version"
          end
          return "not_newer" unless latest.cmp(current) > 0
          return "prerelease_not_allowed" if latest.prerelease? && !cfg.allow_prerelease?
          return "major_not_allowed" if latest.major_upgrade_of?(current) && !cfg.allow_major?
          nil
        end

        # HH:MM 本地墙钟时间（调用方传本地时间；AutoUpdater 默认时钟 Time.local）：
        # start > end 表示跨午夜；start == end 视为全天开放。
        def window_open?(window : ::Sebas::Platform::Config::UpdateMaintenanceWindow, now : Time) : Bool
          start_min = minutes(window.start)
          end_min = minutes(window.ends_at)
          now_min = now.hour * 60 + now.minute
          return true if start_min == end_min
          if start_min < end_min
            now_min >= start_min && now_min < end_min
          else
            now_min >= start_min || now_min < end_min
          end
        end

        private def minutes(hhmm : String) : Int32
          parts = hhmm.split(":")
          parts[0].to_i * 60 + parts[1].to_i
        end
      end
    end
  end
end
