# frozen_string_literal: true

require "json"
require "fileutils"
require "yaml"

module SebasAgents
  module WorktreeCache
    class Error < StandardError; end

    STATE_VERSION = 1
    LANE_PATTERN = /\A[a-z0-9][a-z0-9_-]*\z/i
    WINDOWS_RESERVED = %w[con prn aux nul com1 com2 com3 com4 com5 com6 com7 com8 com9 lpt1 lpt2 lpt3 lpt4 lpt5 lpt6 lpt7 lpt8 lpt9].freeze

    class Service
      def initialize(root:, state_root: File.expand_path("~/.sebas-worktrees"), runner: Runner.new, platform: nil, out: $stdout)
        @root = File.expand_path(root)
        @store = Store.new(root: state_root)
        @runner = runner
        @platform = platform || Platform.current(runner: runner)
        @out = out
      end

      def prepare(branch:, lane:, worktree: nil, apply: false)
        validate_lane!(lane)
        validate_branch!(branch)
        repo = repo_root
        worktree = canonical_path(worktree || default_worktree(repo, branch))
        validate_worktree_path!(repo, worktree)
        state = @store.load(lane)
        if state && state["worktree"] != worktree
          raise Error, "lane #{lane} 已绑定到 #{state['worktree']}；先 cleanup 或换 lane"
        end

        plan = {
          action: "prepare",
          apply: apply,
          repo: repo,
          branch: branch,
          lane: lane,
          worktree: worktree,
          stable_path: @platform.stable_path(lane, @store.root),
          cache_dir: cache_dir(lane),
          platform: @platform.name,
          share_lib: File.directory?(worktree) ? shareable_lib?(repo, worktree) : nil
        }
        return plan unless apply

        with_lock(lane) do
          current = @store.load(lane)
          if current && current["worktree"] != worktree
            raise Error, "lane #{lane} 已绑定到 #{current['worktree']}；先 cleanup 或换 lane"
          end
          @runner.capture!("git", "fetch", "origin", "main", chdir: repo)
          unless File.directory?(worktree)
            @runner.capture!("git", "worktree", "add", "-b", branch, worktree, "origin/main", chdir: repo)
          else
            ensure_worktree!(repo, worktree)
          end
          worktree = canonical_path(worktree)
          plan[:worktree] = worktree
          plan[:share_lib] = shareable_lib?(repo, worktree)
          FileUtils.mkdir_p(File.join(worktree, "bin"))
          FileUtils.mkdir_p(cache_dir(lane))
          lib_owned = false
          if plan[:share_lib]
            lib_path = File.join(worktree, "lib")
            if File.exist?(lib_path)
              lib_owned = @platform.lib_shared?(lib_path, File.join(repo, "lib"))
            else
              raise Error, "依赖文件在创建 lib 链接前发生变化，拒绝共享" unless dependencies_compatible?(repo, worktree)

              @platform.link_lib(File.join(repo, "lib"), lib_path)
              lib_owned = true
            end
          end
          @platform.map(worktree, plan[:stable_path])
          state = stringify(plan.merge("version" => STATE_VERSION, "lib_shared" => plan[:share_lib], "lib_owned" => lib_owned))
          @store.save(lane, state)
          state
        end
      end

      def use(worktree:, lane:, apply: false)
        validate_lane!(lane)
        worktree = canonical_path(worktree)
        state = @store.load(lane) || raise(Error, "lane #{lane} 没有状态；先执行 prepare")
        unless state["repo"] == repo_root
          raise Error, "lane #{lane} 属于 #{state['repo']}，不能在 #{repo_root} 使用"
        end
        ensure_worktree!(state["repo"], worktree)
        plan = {
          action: "use",
          apply: apply,
          lane: lane,
          worktree: worktree,
          stable_path: state["stable_path"],
          cache_dir: state["cache_dir"],
          share_lib: shareable_lib?(state["repo"], worktree)
        }
        return plan unless apply

        with_lock(lane) do
          lib_owned = false
          if plan[:share_lib]
            lib_path = File.join(worktree, "lib")
            if File.exist?(lib_path)
              lib_owned = @platform.lib_shared?(lib_path, File.join(state["repo"], "lib"))
            else
              raise Error, "依赖文件在创建 lib 链接前发生变化，拒绝共享" unless dependencies_compatible?(state["repo"], worktree)

              @platform.link_lib(File.join(state["repo"], "lib"), lib_path)
              lib_owned = true
            end
          end
          @platform.map(worktree, state["stable_path"])
          state["worktree"] = worktree
          state["lib_shared"] = plan[:share_lib] && File.exist?(File.join(worktree, "lib"))
          state["lib_owned"] = lib_owned
          @store.save(lane, state)
          state
        end
      end

      def run(lane:, command:)
        validate_lane!(lane)
        raise Error, "缺少要执行的命令" if command.empty?

        state = @store.load(lane) || raise(Error, "lane #{lane} 没有状态；先执行 prepare")
        stable_path = state.fetch("stable_path")
        ensure_mapping!(state, stable_path)
        ensure_shared_lib!(state, state["worktree"])
        if state["lib_shared"] && command.first(2) == ["shards", "install"]
          raise Error, "共享 lib 禁止通过 shards install 写入；请使用独立依赖的 lane"
        end
        with_lock(lane) do
          FileUtils.mkdir_p(File.join(stable_path, "bin"))
          with_build_env(state) do
            ok = @runner.run(*command, chdir: stable_path)
            raise Error, "命令退出码非 0：#{command.join(' ')}" unless ok
          end
        end
        { action: "run", lane: lane, command: command, worktree: state["worktree"], cache_dir: state["cache_dir"] }
      end

      # cleanup：正常路径（worktree 仍在 git worktree list）做 dirty 检查后整体
      # 移除；残留路径（目录已删/已手工 git worktree remove——git worktree list
      # 不再包含它）只释放稳定路径映射并注销 lane，不再因 ensure_worktree! 早退
      # 导致盘符与注册残留（M10 循环实测：先删目录再 cleanup 会被拒，subst 盘符
      # 全部悬空）。prune 在两条路径上都执行，清 git 侧残留注册。
      def cleanup(worktree:, lane:, force: false, apply: false)
        validate_lane!(lane)
        worktree = canonical_path(worktree)
        state = @store.load(lane) || raise(Error, "lane #{lane} 没有状态；拒绝删除未知路径")
        unless state["worktree"] == worktree
          raise Error, "lane #{lane} 绑定的是 #{state['worktree']}，不是 #{worktree}"
        end

        # 目录被手工删除后 git worktree list 仍含 prunable 条目——不能只看注册，
        # 目录不在即按残留清理（unmap + prune + 注销，跳过 dirty/remove）
        registered = File.directory?(worktree) && worktree_registered?(state["repo"], worktree)
        dirty = false
        if registered
          ensure_worktree!(state["repo"], worktree)
          status_result = @runner.capture("git", "status", "--porcelain", "--ignored", chdir: worktree)
          raise Error, "无法读取 worktree 状态：#{status_result.stderr.strip}" unless status_result.success?

          status = status_result.stdout
          dirty = status.lines.reject do |line|
            ignored_build_output?(line) || helper_owned_lib_line?(line, state)
          end.any?
          raise Error, "worktree 有未提交改动；确认要丢弃时显式传 --force" if dirty && !force
        end

        plan = {
          action: "cleanup",
          apply: apply,
          lane: lane,
          worktree: worktree,
          stable_path: state["stable_path"],
          cache_dir: state["cache_dir"],
          dirty: dirty,
          force: force,
          rescued: !registered
        }
        return plan unless apply

        with_lock(lane) do
          begin
            @platform.unmap(state["stable_path"], worktree)
          rescue Errno::ENOENT
            # Unix 残留场景：稳定路径是悬空符号链接（目标已删，realpath 抛
            # ENOENT）——链接本身指向已不存在的目录，直接移除不会误删。
            File.unlink(state["stable_path"]) if File.symlink?(state["stable_path"])
          end
          if registered
            if state["lib_owned"]
              @platform.unlink_lib(File.join(worktree, "lib"), File.join(state["repo"], "lib"))
            end
            argv = ["git", "worktree", "remove"]
            argv << "--force" if force || dirty
            argv << worktree
            @runner.capture!(*argv, chdir: state["repo"])
          end
          @runner.capture!("git", "worktree", "prune", chdir: state["repo"])
          @store.delete(lane)
        end
        plan
      end

      def status(lane: nil)
        states = lane ? [@store.load(lane)].compact : @store.states
        states.map do |state|
          stable_path = state.fetch("stable_path")
          state.merge("actual_worktree" => @platform.mapped_worktree(stable_path))
        end
      end

      private

      def repo_root
        output = @runner.capture!("git", "worktree", "list", "--porcelain", "-z", chdir: @root)
        first = output.split("\0").find { |entry| entry.start_with?("worktree ") }
        raise Error, "git worktree list 未返回主工作树" unless first

        File.expand_path(first.delete_prefix("worktree "))
      rescue Error => e
        raise Error, "无法解析仓库根：#{e.message}"
      end

      def validate_lane!(lane)
        raise Error, "lane 格式非法" unless lane.match?(LANE_PATTERN)
      end

      def validate_branch!(branch)
        result = @runner.capture("git", "check-ref-format", "--branch", branch, chdir: @root)
        raise Error, "分支名非法：#{branch}" unless result.success?
      end

      def default_worktree(repo, branch)
        File.join("#{repo}-worktrees", branch.tr("/", "-"))
      end

      def validate_worktree_path!(repo, worktree)
        repo = canonical_path(repo)
        worktree = canonical_path(worktree)
        raise Error, "worktree 不能就是主仓" if worktree == repo
        if worktree.start_with?("#{repo}#{File::SEPARATOR}")
          raise Error, "worktree 必须位于主仓之外：#{worktree}"
        end
      end

      def ensure_worktree!(repo, worktree)
        raise Error, "路径不是本仓 worktree：#{worktree}" unless worktree_registered?(repo, worktree)
      end

      # worktree 是否仍在 git worktree list（目录已删/手工 remove 后即为 false）
      def worktree_registered?(repo, worktree)
        output = @runner.capture!("git", "worktree", "list", "--porcelain", "-z", chdir: repo)
        paths = output.split("\0").grep(/^worktree /).map { |entry| File.expand_path(entry.delete_prefix("worktree ")) }
        paths.include?(canonical_path(worktree))
      end

      def canonical_path(path)
        expanded = File.expand_path(path)
        File.exist?(expanded) ? File.realpath(expanded) : expanded
      end

      def ignored_build_output?(line)
        path = line.sub(/\A!!\s*/, "").strip
        path == "bin/" || path.start_with?("bin/") || path == ".crystal/" || path.start_with?(".crystal/")
      end

      def helper_owned_lib_line?(line, state)
        return false unless state["lib_owned"]

        path = line.sub(/\A(?:!!|\?\?)\s*/, "").strip
        path == "lib" || path == "lib/"
      end

      def ensure_shared_lib!(state, worktree)
        return unless state["lib_shared"]

        unless dependencies_compatible?(state["repo"], worktree)
          raise Error, "依赖声明或 lock 已变化，拒绝继续使用共享 lib；请 cleanup 后重新 prepare"
        end
        lib_path = File.join(worktree, "lib")
        verified = if Gem.win_platform? && state["lib_owned"]
                     File.directory?(lib_path)
                   else
                     @platform.lib_shared?(lib_path, File.join(state["repo"], "lib"))
                   end
        unless verified
          raise Error, "共享 lib 链接缺失或目标不符；拒绝继续构建"
        end
      end

      def shareable_lib?(repo, worktree)
        return false unless dependencies_compatible?(repo, worktree)

        lib_path = File.join(worktree, "lib")
        return true unless File.exist?(lib_path) || File.symlink?(lib_path)

        @platform.lib_shared?(lib_path, File.join(repo, "lib"))
      end

      def dependencies_compatible?(repo, worktree)
        return false unless File.directory?(worktree)
        return false unless File.directory?(File.join(repo, "lib"))
        return false unless %w[shard.yml shard.lock].all? do |name|
          repo_file = File.join(repo, name)
          wt_file = File.join(worktree, name)
          File.file?(repo_file) && File.file?(wt_file) && File.binread(repo_file) == File.binread(wt_file)
        end

        !path_dependency?(File.join(worktree, "shard.yml"))
      end

      def path_dependency?(path)
        data = YAML.safe_load(File.read(path, encoding: "UTF-8"), aliases: true)
        contains_path_key?(data)
      rescue Psych::Exception => e
        raise Error, "无法解析 shard.yml，拒绝共享 lib：#{e.message}"
      end

      def contains_path_key?(value)
        case value
        when Hash
          value.any? { |key, child| key.to_s == "path" || contains_path_key?(child) }
        when Array
          value.any? { |child| contains_path_key?(child) }
        else
          false
        end
      end

      def cache_dir(lane)
        File.join(File.expand_path(ENV["SEBAS_CACHE_ROOT"] || "~/.sebas-cache"), lane)
      end

      def ensure_mapping!(state, stable_path, timeout_s: 2.0, interval_s: 0.05)
        # subst 等映射在进程退出后存在短暂可见性延迟（Windows CI 实测）：
        # 有界轮询直到映射可见且指向预期 worktree，超时仍 fail-closed 抛错。
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_s
        lane_name = state["lane"]
        target_path = state["worktree"]
        loop do
          actual = @platform.mapped_worktree(stable_path)
          return if actual && @platform.same_path?(actual, target_path)
          raise Error, "lane #{lane_name} 的稳定路径未指向 #{target_path}（当前 #{actual.inspect}）" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep(interval_s)
        end
      end

      def with_lock(lane)
        FileUtils.mkdir_p(@store.root)
        File.open(@store.lock_path(lane), "a") do |file|
          file.flock(File::LOCK_EX)
          yield
        end
      end

      def with_build_env(state)
        previous = {}
        env = { "CRYSTAL_CACHE_DIR" => state.fetch("cache_dir") }
        ssl_env = openssl_env
        env.merge!(ssl_env) if ssl_env
        env.merge!(msys2_env) if Gem.win_platform?
        %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES].each do |key|
          env[key] = nil
        end
        env.each do |key, value|
          previous[key] = ENV[key]
          ENV[key] = value
        end
        yield
      ensure
        previous&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      end

      def openssl_env
        prefix = ENV["SEBAS_OPENSSL_PREFIX"]
        prefix ||= ["/opt/homebrew/opt/openssl@3", "/usr/local/opt/openssl@3"].find { |path| File.directory?(path) }
        return nil unless prefix && File.directory?(prefix)

        {
          "CRYSTAL_LIBRARY_PATH" => File.join(prefix, "lib"),
          "LDFLAGS" => "-L#{File.join(prefix, 'lib')}",
          "CPPFLAGS" => "-I#{File.join(prefix, 'include')}",
          "PKG_CONFIG_PATH" => File.join(prefix, "lib", "pkgconfig")
        }
      end

      def msys2_env
        root = ENV["SEBAS_MSYS2_ROOT"] || "C:/msys64"
        return {} unless File.directory?(File.join(root, "usr", "bin"))

        bins = [File.join(root, "usr", "bin"), File.join(root, "ucrt64", "bin")]
        { "PATH" => (bins + [ENV.fetch("PATH", "")]).join(File::PATH_SEPARATOR) }
      end

      def stringify(value)
        case value
        when Hash then value.each_with_object({}) { |(key, child), result| result[key.to_s] = stringify(child) }
        when Array then value.map { |child| stringify(child) }
        when Symbol then value.to_s
        else value
        end
      end
    end
  end
end

require_relative "worktree_cache/runner"
require_relative "worktree_cache/platform"
require_relative "worktree_cache/store"
