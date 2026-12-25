require "atomic"
require "file_watcher"
require "./loader"
require "./schema"
require "./env"
require "../../log"

# 配置热更新四正交件（M1-WP8，design.md §11）：
# ① 触发（file_watcher 目录 watch 主路 + mtime 轮询兜底 + IPC reload 命令；POSIX SIGHUP 留 POSIX 平台）
# ② 先验后换（纯函数校验器复用，失败保旧）
# ③ 换引用（Atomic(Config) 整根替换——EX-W1-03 冒烟已消 §15.1.8）
# ④ 每 turn 快照纪律（消费方从 CURRENT.get 取快照，turn 内语义一致）
#
# .env 联动（#223）：watch 目标扩为 config.yaml + .env 两个文件；重载顺序是
# 「解析候选 .env → 用候选层校验 config」→ 全部通过才换 ENV overlay 与
# CURRENT。任一步失败整体保旧（ENV 与配置都不动）。
module Sebas
  module Platform
    module Config
      # 进程级配置引用（整根替换宿主；EX-W1-03：reference type 全方法可用）
      CURRENT = Atomic(Config).new(Config.new)

      record ApplyOutcome, restart_required : Array(String), degraded : Array(String)
      record ReloadResult, accepted : Bool, errors : Array(String),
        restart_required : Array(String), degraded : Array(String)

      class ReloadManager
        Log = Sebas::Log.for("config.reload")

        DEBOUNCE = 300.milliseconds

        @watcher : ::FileWatcher::Watcher?
        # 轮询协程的存活开关（#630）：关闭后协程退出，不再留一个永远 sleeping
        # 的 fiber 占着事件循环——退出期清理与它撞车是 Windows 收尾崩溃的
        # 首要怀疑面（见 #630 研判）。
        @watching = Atomic(Bool).new(false)
        @debouncing = Atomic(Bool).new(false)
        # reload 串行化（#846 复盘）：watcher 去抖、2s 轮询、IPC config.reload 与
        # 各写命令 commit 在不同 fiber 并发进入，apply_config 含让出 fiber 的 IO
        # （MCP prepare/drain 等），不加锁会让旧候选覆盖新 CURRENT/组件装配。
        # 调用方（on_apply = apply_config）不得在本 fiber 同步重入 reload。
        @reload_mutex = Mutex.new
        @env_path : Path?
        @env_mtime : Time?
        # agents.d 目录指纹（M11.2-WP2 #937）：目录不存在、文件增删改都能触发
        # 轮询兜底；文件 watch 是主路，目录新建后的内部事件依赖这里兜底。
        @agents_d_fingerprint : String

        getter config_path : String

        # env_file：`.env` 路径（nil = 不读，兼容无路径上下文的既有测试与
        # 嵌入式用途）；env_overlay 与 CLI 启动路径共用同一实例，保证
        # 「启动注入过的键」在重载时能被正确撤销。
        def initialize(@config_path : String | Path,
                       @env_file : String | Path? = nil,
                       @env_overlay : Env::Overlay? = nil,
                       &@on_apply : Config -> ApplyOutcome)
          @path = Path[@config_path].expand
          @env_path = @env_file.try { |candidate| Path[candidate].expand }
          @mtime = File.exists?(@path) ? File.info(@path).modification_time : nil
          @env_mtime = env_file_mtime
          @agents_d_fingerprint = agents_d_fingerprint
        end

        # 读盘 → expand_env → YAML → validate → Atomic 换引用 → 组件重应用。
        # 校验失败保旧不崩溃（先验后换），返回 ReloadResult。
        # 相对资源（persona_file）校验基准 = 同一配置文件目录（sebas-home.md §3）；
        # SEBAS_HOME/数据路径是启动资源，热更新不重读不改换。
        def reload_from_content(raw : String) : ReloadResult
          @reload_mutex.synchronize { reload(raw) }
        end

        # 候选 .env 层：解析失败（坏行）直接抛 ConfigError，与坏 YAML 同口径。
        # 文件被删除 = 空层（删除是合法变更，撤掉上一轮注入的键）。
        private def candidate_env_entries : Hash(String, String)
          path = @env_path
          return @env_overlay.try(&.snapshot) || {} of String => String unless path
          result = Env.parse_file(path)
          return {} of String => String unless result
          unless result.problems.empty?
            raise ConfigError.new("invalid .env #{path}: #{result.problems.join("; ")}")
          end
          result.entries
        end

        private def reload(raw : String) : ReloadResult
          # 候选 .env 层在 rescue 内解析：坏行与坏 YAML 同口径返回 accepted=false，
          # 而不是把异常抛给调用方（自动重载路径必须保旧不崩）。
          reload(raw, candidate_env_entries)
        rescue ex : ConfigError | ValidationError
          errors = ex.is_a?(ValidationError) ? ex.errors : [ex.message.to_s]
          Log.warn { "config reload rejected, keeping old config: #{errors.join("; ")}" }
          ReloadResult.new(false, errors, [] of String, [] of String)
        rescue ex : ::Exception
          Log.error { "config reload rejected: #{ex.message}" }
          ReloadResult.new(false, ["config reload failed: #{ex.message}"], [] of String, [] of String)
        end

        # mtime / env_mtime / agents.d 指纹基线在进本方法时取定（早于 apply_config）：
        # 若取在 apply_config 之后，apply 期间落盘的新文件 mtime 会被收尾覆盖进 @mtime，
        # 导致后续 reload_if_mtime_changed 误判无变化、永久停在旧 CURRENT。
        private def reload(raw : String, env_entries : Hash(String, String),
                           mtime : Time? = current_file_mtime, env_mtime : Time? = env_file_mtime,
                           fingerprint : String = agents_d_fingerprint) : ReloadResult
          previous = CURRENT.get
          overlay = @env_overlay
          # 校验期用「真实 ENV > 候选 .env」，不提前改进程环境——校验失败时
          # 进程内连 ENV 都不该变动。
          lookup = overlay.try(&.lookup(env_entries))
          config = Loader.from_content(raw, config_dir: @path.parent, env_lookup: lookup) # 失败 raise ConfigError/ValidationError
          # 校验通过：先换 ENV 层，再换配置引用。overlay 变更本身无失败路径。
          previous_env = overlay.try(&.snapshot)
          begin
            overlay.try(&.swap(env_entries))
            CURRENT.set(config)
            applied = @on_apply.call(config)
          rescue ex
            # 组件装配失败：ENV 层与配置引用一起回滚（先验后换的完整口径）
            if overlay && previous_env
              begin
                overlay.swap(previous_env)
              rescue ex
                Log.error { "env overlay rollback failed: #{ex.message}" }
              end
            end
            raise ex
          end
          @mtime = mtime
          @env_mtime = env_mtime
          @agents_d_fingerprint = fingerprint
          Log.info { "config reloaded (path=#{@path})" }
          ReloadResult.new(true, [] of String, applied.restart_required, applied.degraded)
        rescue ex : ConfigError | ValidationError
          errors = ex.is_a?(ValidationError) ? ex.errors : [ex.message.to_s]
          Log.warn { "config reload rejected, keeping old config: #{errors.join("; ")}" }
          ReloadResult.new(false, errors, [] of String, [] of String)
        rescue ex : ::Exception
          # 组件装配失败（含备用 provider 密钥缺失）不得冒充实收；调用方保留旧
          # Gateway @config，下轮修复配置后可重试。vault 迁移只写 secret，不含运行态。
          CURRENT.set(previous) if previous
          Log.error { "config apply rejected: #{ex.message}" }
          ReloadResult.new(false, ["config apply failed: #{ex.message}"], [] of String, [] of String)
        end

        def reload_from_file : ReloadResult
          @reload_mutex.synchronize { reload_file }
        end

        # 调用方须已持 @reload_mutex（勿在锁内调公开的 reload_from_file / reload_from_content）。
        # mtime 基线先于 File.read 取定：宁可是略旧的 mtime 触发一次幂等复查，也不能掩盖并发写。
        private def reload_file : ReloadResult
          mtime = current_file_mtime
          env_mtime = env_file_mtime
          fingerprint = agents_d_fingerprint
          reload(File.read(@path), candidate_env_entries, mtime, env_mtime, fingerprint)
        rescue ex : ConfigError | ValidationError
          errors = ex.is_a?(ValidationError) ? ex.errors : [ex.message.to_s]
          Log.warn { "config reload rejected, keeping old config: #{errors.join("; ")}" }
          ReloadResult.new(false, errors, [] of String, [] of String)
        end

        private def current_file_mtime : Time?
          File.exists?(@path) ? File.info(@path).modification_time : nil
        end

        # ① 触发主路：watch 配置文件与 .env 所在目录（EX-W1-03：单文件 watch
        # 无事件）。两文件可能不同目录：同目录合并为一次 watch；不同目录
        # 各 watch 一个父目录（同一 watcher 实例）。
        # 按目标路径过滤 + 去抖合并（编辑器原子替换 = Created+Deleted+Renamed
        # 三连，Deleted 不等于配置被删）；mtime 轮询兜底保留（§15.1.7 已消项口径）。
        # 幂等：重复调用只保留一套 watch + 轮询协程（#630）。
        def start_watching(poll_interval : Time::Span = 2.seconds) : Nil
          return if @watching.get
          watched_paths = [@path] of Path
          if env_path = @env_path
            watched_paths << env_path
          end
          parents = watched_paths.map(&.parent).uniq!
          agents_d = @path.parent / "agents.d"
          watcher = FileWatcher.watcher
          watch_targets = parents.map(&.to_s)
          watch_targets << agents_d.to_s if Dir.exists?(agents_d)
          watcher.watch(watch_targets, recursive: false) do |event|
            path = Path[event.path].expand
            target_hit = watched_paths.any? { |target| path.to_s.downcase == target.to_s.downcase }
            agents_d_hit = agents_d_event?(path, agents_d)
            next unless target_hit || agents_d_hit
            next unless {"Created", "Modified", "Renamed", "Deleted"}.includes?(event.kind.to_s)
            schedule_debounced_reload
          end
          @watcher = watcher
          @watching.set(true)

          spawn(name: "sebas-config-poll") do
            while @watching.get
              sleep poll_interval
              break unless @watching.get
              reload_if_mtime_changed
            end
          end
          Log.info { "config watch started on #{parents.join(", ")} (targets=#{watched_paths.map(&.basename).join(",")})" }
        end

        # 可重复调用：先停轮询协程，再关 watcher（#630）。
        def stop_watching : Nil
          @watching.set(false)
          @watcher.try(&.close)
          @watcher = nil
        end

        # 供测试与状态行使用；不代表 watcher 句柄仍然有效。
        def watching? : Bool
          @watching.get
        end

        private def schedule_debounced_reload : Nil
          return if @debouncing.swap(true)
          spawn do
            sleep DEBOUNCE
            @debouncing.set(false)
            reload_if_mtime_changed
          end
        end

        private def env_file_mtime : Time?
          path = @env_path
          return unless path
          File.exists?(path) ? File.info(path).modification_time : nil
        end

        private def reload_if_mtime_changed : Nil
          @reload_mutex.synchronize do
            config_changed = File.exists?(@path) && File.info(@path).modification_time != @mtime
            env_changed = env_file_mtime != @env_mtime
            agents_d_changed = agents_d_fingerprint != @agents_d_fingerprint
            next unless config_changed || env_changed || agents_d_changed
            reload_file
          end
        rescue ex : ::Exception
          # 轮询兜底自身不得死亡（半写瞬态读文件等）；下轮重试
          Log.warn { "config poll error: #{ex.message}" }
        end

        private def agents_d_event?(path : Path, agents_d : Path) : Bool
          candidate = path.expand.to_s.downcase
          dir = agents_d.expand.to_s.downcase
          return true if candidate == dir
          ext = File.extname(candidate)
          return false unless ext == ".yml" || ext == ".yaml"
          parent = Path[candidate].parent.to_s.downcase
          parent == dir
        end

        private def agents_d_fingerprint : String
          dir = @path.parent / "agents.d"
          return "absent" unless Dir.exists?(dir)
          entries = Dir.children(dir).select do |name|
            ext = File.extname(name).downcase
            (ext == ".yml" || ext == ".yaml") && File.file?(dir / name)
          end.sort!
          entries.map do |name|
            info = File.info(dir / name)
            "#{name}:#{info.size}:#{info.modification_time.to_unix_ms}"
          end.join("|")
        rescue ex : File::Error
          "error:#{ex.message}"
        end
      end
    end
  end
end
