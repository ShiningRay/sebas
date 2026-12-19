# frozen_string_literal: true

require "open3"

module SebasAgents
  module WorktreeCache
    # 命令执行集中在这里，测试可注入 fake；生产路径一律走 argv，不经 shell 拼接。
    class Runner
      Result = Struct.new(:stdout, :stderr, :status, keyword_init: true) do
        def success?
          status&.success? || false
        end
      end

      def capture(*argv, env: {}, chdir: nil)
        options = {}
        options[:chdir] = chdir if chdir
        stdout, stderr, status = Open3.capture3(env, *argv, **options)
        Result.new(stdout: stdout, stderr: stderr, status: status)
      rescue Errno::ENOENT => e
        raise Error, "命令不存在：#{argv.first}（#{e.message}）"
      end

      def capture!(*argv, env: {}, chdir: nil)
        result = capture(*argv, env: env, chdir: chdir)
        return result.stdout if result.success?

        raise Error, "命令失败（exit #{result.status&.exitstatus}）：#{argv.join(' ')}\nstdout: #{result.stdout.strip}\nstderr: #{result.stderr.strip}"
      end

      # 长任务保持输出直通，同时由调用方持有 lane 锁。
      def run(*argv, env: {}, chdir: nil)
        options = {}
        options[:chdir] = chdir if chdir
        system(env, *argv, **options)
      end
    end
  end
end
