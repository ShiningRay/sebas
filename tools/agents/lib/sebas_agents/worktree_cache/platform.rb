# frozen_string_literal: true

require "fileutils"
require_relative "windows_native" if Gem.win_platform?

module SebasAgents
  module WorktreeCache
    # 平台差异只有“稳定路径映射”和“lib 链接”两类，业务规则不认识 subst/junction。
    class Platform
      class << self
        def current(runner:)
          Gem.win_platform? ? Windows.new(runner: runner) : Posix.new(runner: runner)
        end
      end

      Posix = Class.new do
        def initialize(runner:)
          @runner = runner
        end

        def name
          "posix"
        end

        def same_path?(left, right)
          File.realpath(left) == File.realpath(right)
        end

        def stable_path(lane, state_root)
          File.join(File.expand_path(ENV["SEBAS_LANE_ROOT"] || "~/.sebas-lanes"), lane)
        end

        def map(worktree, stable_path)
          if File.exist?(stable_path) && !File.symlink?(stable_path)
            raise Error, "稳定路径已存在且不是符号链接，拒绝覆盖：#{stable_path}"
          end

          FileUtils.mkdir_p(File.dirname(stable_path))
          File.unlink(stable_path) if File.symlink?(stable_path)
          File.symlink(worktree, stable_path)
        end

        def mapped_worktree(stable_path)
          return nil unless File.symlink?(stable_path)

          File.realpath(stable_path)
        rescue Errno::ENOENT
          nil
        end

        def unmap(stable_path, expected_worktree)
          return false unless File.symlink?(stable_path)
          raise Error, "稳定路径指向其他 worktree，拒绝解除：#{stable_path}" unless same_path?(stable_path, expected_worktree)

          File.unlink(stable_path)
          true
        end

        def link_lib(target, path)
          raise Error, "lib 路径已存在，拒绝覆盖：#{path}" if File.exist?(path) || File.symlink?(path)

          File.symlink(target, path)
        end

        def lib_shared?(path, target)
          return false unless File.symlink?(path)

          File.realpath(path) == File.realpath(target)
        rescue Errno::ENOENT
          false
        end

        def unlink_lib(path, target)
          return false unless File.exist?(path) || File.symlink?(path)
          raise Error, "lib 链接目标不符，拒绝删除：#{path}" unless lib_shared?(path, target)

          File.unlink(path)
          true
        end
      end

      Windows = Class.new do
        def initialize(runner:)
          @runner = runner
        end

        def name
          "windows"
        end

        def same_path?(left, right)
          normalize(left) == normalize(right)
        end

        def stable_path(lane, _state_root)
          raise Error, "Windows lane 必须是单个字母：#{lane.inspect}" unless lane.match?(/\A[a-z]\z/i)

          "#{lane.upcase}:"
        end

        def map(worktree, stable_path)
          validate_local_path!(worktree)
          worktree = windows_path(worktree)
          drive = stable_path.delete_suffix(":")
          existing = WindowsNative.query_dos_device(drive)
          if existing && normalize(existing) != normalize(worktree)
            raise Error, "#{drive} 已映射到 #{existing}，拒绝切换到 #{worktree}"
          end
          return false if existing

          @runner.capture!(WindowsNative.system_exe("subst"), drive, worktree)
          true
        end

        def mapped_worktree(stable_path)
          drive = stable_path.delete_suffix(":")
          WindowsNative.query_dos_device(drive)
        end

        def unmap(stable_path, expected_worktree)
          current = mapped_worktree(stable_path)
          return false unless current
          raise Error, "盘符映射指向其他 worktree，拒绝解除：#{stable_path}" unless same_path?(current, expected_worktree)

          @runner.capture!(WindowsNative.system_exe("subst"), stable_path.delete_suffix(":"), "/D")
          true
        end

        def link_lib(target, path)
          validate_local_path!(target)
          validate_local_path!(path)
          target = windows_path(target)
          path = windows_path(path)
          raise Error, "lib 路径已存在，拒绝覆盖：#{path}" if File.exist?(path)

          env = {
            "SEBAS_WORKTREE_LIB" => %Q{"#{path}"},
            "SEBAS_MAIN_LIB" => %Q{"#{target}"}
          }
          @runner.capture!(
            WindowsNative.system_exe("cmd"),
            "/d", "/v:off", "/e:on", "/s", "/c",
            "mklink", "/J", "%SEBAS_WORKTREE_LIB%", "%SEBAS_MAIN_LIB%",
            env: env
          )
        end

        def lib_shared?(path, target)
          return false unless File.exist?(path)

          current = WindowsNative.junction_target(path)
          current && normalize(current) == normalize(target)
        end

        def unlink_lib(path, target)
          return false unless File.exist?(path)
          raise Error, "lib junction 目标不符，拒绝删除：#{path}" unless lib_shared?(path, target)

          WindowsNative.remove_junction(path, expected_target: target)
          true
        end

        private

        def validate_local_path!(path)
          raise Error, "Windows 只接受本地绝对路径：#{path.inspect}" unless path.match?(/\A[A-Za-z]:[\\\/]/)
          raise Error, "Windows 路径不能是驱动器根：#{path}" if path.match?(/\A[A-Za-z]:[\\\/]?\z/)
          raise Error, "Windows 路径含非法字符：#{path.inspect}" if path.match?(/[\x00-\x1f"]/)
        end

        def windows_path(path)
          File.expand_path(path).tr("/", "\\")
        end

        def normalize(path)
          WindowsNative.normalize(path)
        end
      end
    end
  end
end
