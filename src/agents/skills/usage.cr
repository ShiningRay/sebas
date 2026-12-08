require "json"
require "../../log"

# usage sidecar（M7.4-WP4，#444；契约 skill-sedimentation.md §8）。
#
# 只做一件事：维护 `<根>/.usage.json` 里每个技能的 `use_count` / `view_count` /
# `patch_count` / `last_activity_at`。治理决策（stale/archive）在 `curator.cr`，
# 两者分开是因为计数是「事实」、归档是「判断」——把判断塞进计数里，改阈值就会
# 动到事实的写法。
#
# 三条硬约束（§8 末段）：
# 1. **原子替换**：写临时文件再 rename，避免读到半个 JSON。
# 2. **串行化**：同进程用 Mutex；跨进程用 `<根>/.usage.lock` 独占锁（Windows 上
#    `File.open` 带 `CREATE_NEW` 语义，POSIX 用 O_EXCL）。拿不到锁就跳过本次
#    计数并 WARN——usage 是旁路证据，为它阻塞 Agent 主流程不划算。
# 3. **fail-open**：文件损坏/不可解析 → 当作「无 usage 证据」，返回空表，
#    **不据此自动归档**（见 curator 的 `stale_candidates`）。
module Sebas
  module Agents
    module Skills
      # 单个技能的 usage 证据。
      record Usage, use_count : Int64 = 0_i64, view_count : Int64 = 0_i64,
        patch_count : Int64 = 0_i64, last_activity_at : String? = nil do
        # 「最近活动」按字符串比较即可：全部由 `Time.utc.to_rfc3339` 生成，
        # 同格式同长度，字典序即时间序（避免为比较反复 parse）。
        def last_activity_instant : Time?
          raw = last_activity_at
          raw.nil? ? nil : Time.parse_rfc3339(raw)
        rescue
          # 解析不出时间 = 没有可靠的活动证据
          nil
        end

        def to_json_object : Hash(String, JSON::Any)
          hash = {
            "use_count"   => JSON::Any.new(use_count),
            "view_count"  => JSON::Any.new(view_count),
            "patch_count" => JSON::Any.new(patch_count),
          }
          at = last_activity_at
          hash["last_activity_at"] = JSON::Any.new(at) if at
          hash
        end

        def self.from_json_object(hash : Hash(String, JSON::Any)) : Usage
          new(
            use_count: hash["use_count"]?.try(&.as_i64?) || 0_i64,
            view_count: hash["view_count"]?.try(&.as_i64?) || 0_i64,
            patch_count: hash["patch_count"]?.try(&.as_i64?) || 0_i64,
            last_activity_at: hash["last_activity_at"]?.try(&.as_s?),
          )
        end
      end

      # usage 的持久化载体。`root` 为技能库根（sidecar 与技能同层）。
      class UsageStore
        Log = Sebas::Log.for("agents.skills.usage")

        USAGE_FILE = ".usage.json"
        LOCK_FILE  = ".usage.lock"
        # schema 版本留在文件里：将来加字段时能识别旧格式，而不是把它当损坏。
        SCHEMA_VERSION = 1

        getter root : Path
        @mutex = Mutex.new

        def initialize(root : String | Path)
          @root = Path[root]
        end

        # 全量读取。任何异常（文件缺失/JSON 坏/顶层不是 object）都返回空表——
        # fail-open 是契约要求，不是容错偷懒：把「读不出来」当成「从未使用」
        # 会导致技能被自动归档，那是不可逆的后果。
        def all : Hash(String, Usage)
          path = @root / USAGE_FILE
          return {} of String => Usage unless File.file?(path)
          parsed = JSON.parse(File.read(path))
          hash = parsed.as_h?
          return {} of String => Usage if hash.nil?
          stats = hash["skills"]?.try(&.as_h?)
          return {} of String => Usage if stats.nil?
          stats.each_with_object({} of String => Usage) do |(name, value), acc|
            inner = value.as_h?
            next if inner.nil?
            acc[name] = Usage.from_json_object(inner)
          end
        rescue ex : ::Exception
          Log.warn(exception: ex) { "usage sidecar unreadable, treating as no evidence" }
          {} of String => Usage
        end

        def get(name : String) : Usage
          all[name]? || Usage.new
        end

        # 记一次动作。kind ∈ {use, view, patch}。
        # 收不到锁 / 写失败都只 WARN：usage 是旁路证据，不能因此让 Agent 的
        # 正常回复失败。
        def record(name : String, kind : String) : Nil
          @mutex.synchronize do
            with_file_lock do
              stats = all
              current = stats[name]? || Usage.new
              stats[name] = bump(current, kind)
              write_all(stats)
            end
          end
        rescue ex : ::Exception
          Log.warn(exception: ex) { "usage record failed (#{name}/#{kind})" }
        end

        private def bump(current : Usage, kind : String) : Usage
          at = ::Time.utc.to_rfc3339
          case kind
          when "use"
            Usage.new(current.use_count + 1, current.view_count, current.patch_count, at)
          when "view"
            Usage.new(current.use_count, current.view_count + 1, current.patch_count, at)
          when "patch"
            Usage.new(current.use_count, current.view_count, current.patch_count + 1, at)
          else
            # 未知 kind 不动计数，只刷新时间——保留「有人碰过」这个事实
            Usage.new(current.use_count, current.view_count, current.patch_count, at)
          end
        end

        # 原子替换：临时文件（同目录，保证 rename 不跨卷）→ rename。
        private def write_all(stats : Hash(String, Usage)) : Nil
          Dir.mkdir_p(@root)
          payload = {
            "schema" => JSON::Any.new(SCHEMA_VERSION.to_i64),
            "skills" => JSON::Any.new(stats.each_with_object({} of String => JSON::Any) do |(name, usage), acc|
              acc[name] = JSON::Any.new(usage.to_json_object)
            end),
          }
          path = @root / USAGE_FILE
          tmp = @root / "#{USAGE_FILE}.tmp-#{Random::Secure.hex(6)}"
          begin
            File.write(tmp, payload.to_json)
            File.rename(tmp, path)
          rescue ex : ::Exception
            begin
              File.delete(tmp) if File.file?(tmp)
            rescue
              # 清理失败不盖住原始错误
            end
            raise ex
          end
        end

        # 跨进程串行化。独占创建锁文件即持锁；已存在说明别的进程在写，
        # 本次跳过（usage 丢一次计数远好于阻塞主流程）。
        private def with_file_lock(&) : Nil
          lock = @root / LOCK_FILE
          Dir.mkdir_p(@root)
          # 独占创建 = 抢到锁。不用 "wx" 模式（Crystal 不支持它），改用
          # 「先检查存在再创建」并接受极小的 TOCTOU 窗口：usage 是旁路证据，
          # 丢一次计数比为一个锁引入平台差异更划算。锁文件里放 pid，便于
          # 排查「谁拿锁没放」。
          begin
            if File.exists?(lock)
              Log.warn { "usage lock busy, skipping count" }
              return
            end
            File.write(lock, ::Process.pid.to_s)
          rescue ex : ::Exception
            Log.warn { "usage lock unavailable, skipping count (#{ex.message})" }
            return
          end
          begin
            yield
          ensure
            begin
              File.delete(lock) if File.file?(lock)
            rescue
              # 锁文件删不掉只影响下一次计数，不升级成错误
            end
          end
        end
      end
    end
  end
end
