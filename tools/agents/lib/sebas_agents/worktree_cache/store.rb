# frozen_string_literal: true

require "json"
require "fileutils"

module SebasAgents
  module WorktreeCache
    class Store
      attr_reader :root

      def initialize(root: File.expand_path("~/.sebas-worktrees"))
        @root = root
      end

      def path(lane)
        validate_lane!(lane)
        File.join(@root, "#{lane}.json")
      end

      def lock_path(lane)
        File.join(@root, "#{lane}.lock")
      end

      def load(lane)
        path = path(lane)
        raise Error, "lane 状态目录不能是符号链接：#{@root}" if File.symlink?(@root)
        raise Error, "lane 状态文件不能是符号链接：#{path}" if File.symlink?(path)
        return nil unless File.file?(path)

        data = JSON.parse(File.read(path, encoding: "UTF-8"))
        unless data.is_a?(Hash) && data["version"] == STATE_VERSION && data["lane"] == lane
          raise Error, "lane 状态文件损坏或版本不兼容：#{path}"
        end

        data
      rescue JSON::ParserError => e
        raise Error, "lane 状态文件不是合法 JSON：#{path}（#{e.message}）"
      end

      def save(lane, state)
        raise Error, "lane 状态目录不能是符号链接：#{@root}" if File.symlink?(@root)

        FileUtils.mkdir_p(@root)
        path = path(lane)
        temp = "#{path}.#{Process.pid}.tmp"
        File.write(temp, JSON.pretty_generate(state), encoding: "UTF-8", perm: 0o600)
        File.rename(temp, path)
      rescue SystemCallError
        FileUtils.rm_f(temp)
        raise
      end

      def delete(lane)
        FileUtils.rm_f(path(lane))
      end

      def states
        return [] unless File.directory?(@root)

        Dir.glob(File.join(@root, "*.json")).sort.map do |path|
          lane = File.basename(path, ".json")
          load(lane)
        end
      end

      private

      def validate_lane!(lane)
        raise Error, "lane 只能包含字母、数字、下划线和连字符，且必须以字母或数字开头" unless lane.match?(LANE_PATTERN)
        raise Error, "lane 不能使用 Windows 保留名：#{lane}" if WINDOWS_RESERVED.include?(lane.downcase)
      end
    end
  end
end
