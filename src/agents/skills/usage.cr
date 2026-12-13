require "json"
require "file_utils"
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
      # sidecar 结构不合约（不是 object / 缺 skills 映射 / 条目不是 object）。
      class MalformedUsage < ::Exception
      end

      # usage 的持久化载体。`root` 为技能库根（sidecar 与技能同层）。
      class UsageStore
        Log = Sebas::Log.for("agents.skills.usage")

        USAGE_FILE = ".usage.json"
        LOCK_DIR   = ".usage.lock"
        # 残留锁接管阈值：正常持锁只覆盖一次读改写，超过这个量级必然是
        # 持有者已死。不接管会让一次崩溃永久关掉 usage 计数。
        STALE_LOCK_SECONDS = 120
        # 抢锁等待上限：单次写入是毫秒级，等 5 秒已远超任何正常争用。
        LOCK_WAIT_SECONDS       = 5
        LOCK_RETRY_MILLISECONDS = 5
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
          all_with_status[0]
        end

        # 同 `all`，但把「读失败 fail-open」这一事实一并交出去（M9.3-WP3 #716）。
        # 管理面要把「读不出来」显示成 `usage_available: false`，而不是让它看起来
        # 像「所有技能都没用过」——后者会让操作者误判并批量归档。
        def all_with_status : Tuple(Hash(String, Usage), Bool)
          path = @root / USAGE_FILE
          return {({} of String => Usage), true} unless File.file?(path)
          parsed = JSON.parse(File.read(path))
          hash = parsed.as_h?
          return {({} of String => Usage), false} if hash.nil?
          stats = hash["skills"]?.try(&.as_h?)
          return {({} of String => Usage), false} if stats.nil?
          entries = {} of String => Usage
          stats.each do |name, value|
            inner = value.as_h?
            next if inner.nil?
            entries[name] = Usage.from_json_object(inner)
          end
          {entries, true}
        rescue ex : ::Exception
          Log.warn(exception: ex) { "usage sidecar unreadable, treating as no evidence" }
          {({} of String => Usage), false}
        end

        def get(name : String) : Usage
          all[name]? || Usage.new
        end

        # 记一次动作。kind ∈ {use, view, patch}。
        # 收不到锁 / 写失败都只 WARN：usage 是旁路证据，不能因此让 Agent 的
        # 正常回复失败。
        # 记一次动作。kind ∈ {use, view, patch}。
        #
        # **读失败必须放弃写，不能拿空表回写**：`all` 是 fail-open 的（损坏时
        # 返回空表），如果直接把空表 + 本次计数写回去，一次临时读失败就会把
        # 整张表覆盖成只剩一条——终验实测 {a:3,b:1,c:1} 被写成 {a:1}，属于
        # 静默的整表数据丢失。所以这里改用 `load_for_update`：它区分「文件
        # 不存在」（可安全新建）与「文件存在但读不出来」（放弃本次写入）。
        def record(name : String, kind : String) : Nil
          @mutex.synchronize do
            with_file_lock do
              stats = load_for_update
              if stats.nil?
                Log.warn { "usage sidecar present but unreadable; skipping update (#{name}/#{kind})" }
                return
              end
              current = stats[name]? || Usage.new
              stats[name] = bump(current, kind)
              write_all(stats)
            end
          end
        rescue ex : ::Exception
          Log.warn(exception: ex) { "usage record failed (#{name}/#{kind})" }
        end

        # 供读改写用的加载：文件不存在 → 空表（首次写入）；存在但解析失败
        # → nil（放弃写入，保住已有数据）。这个区分是上面那条约束的实现点。
        private def load_for_update : Hash(String, Usage)?
          path = @root / USAGE_FILE
          return {} of String => Usage unless File.exists?(path)
          # 不能复用 `all`：它是 fail-open 的（把坏文件当成空表），那样就区分
          # 不出「没有文件」与「文件坏了」，回写会整表覆盖。这里严格解析：
          # 任何一处不合约就上抛，由下面的 rescue 统一变成「放弃本次写入」。
          hash = JSON.parse(File.read(path)).as_h? || raise MalformedUsage.new("sidecar is not an object")
          stats = hash["skills"]?.try(&.as_h?) || raise MalformedUsage.new("sidecar has no skills map")
          parsed = {} of String => Usage
          stats.each do |name, value|
            inner = value.as_h? || raise MalformedUsage.new("entry '#{name}' is not an object")
            parsed[name] = Usage.from_json_object(inner)
          end
          parsed
        rescue MalformedUsage | JSON::ParseException
          # 坏文件 ≠ 没有 usage：返回 nil 让调用方放弃写入，保住已有数据
          nil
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
            # Windows 上 `rename` 到已存在的目标会 AccessDenied，必须先删。
            # 这中间有个极小的「无文件」窗口，但读侧是 fail-open 的、且写侧
            # 全程持锁，代价可接受；POSIX 上 rename 本就是替换语义。
            File.delete(path) if File.exists?(path)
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

        # 跨进程串行化：用 `Dir.mkdir` 抢锁（M7.4-WP4 #444 整改）。
        #
        # 首版用「`File.exists?` 再 `File.write`」——那不是独占创建，同序的多个
        # 进程会同时认为自己持锁。实测 8 进程 × 20 次 `record` 期望 160、只记到
        # 54，且并发 rename 在 Windows 上会互相 AccessDenied 丢更新。**契约 §8
        # 明确要求 sidecar 写入串行化**，所以这不是「丢一点计数无所谓」的问题，
        # 而是硬约束没兑现。
        #
        # 改成 `Dir.mkdir`：目录创建在 POSIX 与 Windows 上都是原子的，失败即
        # `File::AlreadyExistsError`——这是仓库里已有的做法（`vault.cr` 的
        # master.key 锁同款）。锁目录里放 pid，便于排查「谁持锁没放」。
        #
        # 拿不到锁就**跳过本次计数**而不是等待：usage 是旁路证据，为它阻塞
        # Agent 主流程不划算。但剩余风险要认——跳过的计数就是丢了。
        private def with_file_lock(&) : Nil
          lock = @root / LOCK_DIR
          Dir.mkdir_p(@root)
          unless acquire(lock)
            Log.warn { "usage lock busy, skipping count" }
            return
          end
          begin
            File.write(lock / "pid", ::Process.pid.to_s)
          rescue
            # pid 只用于排查，写不进去不影响持锁
          end
          begin
            yield
          ensure
            begin
              FileUtils.rm_rf(lock)
            rescue
              # 锁删不掉只影响下一次计数，不升级成错误
            end
          end
        end

        # 抢锁：`Dir.mkdir` 是原子的（POSIX/Windows 皆然），失败即已有持有者。
        # 必须**重试等待**而不是立刻放弃——首版跳过会让并发计数大面积丢失
        # （8 进程 × 20 次实测只记到 35/160）。usage 写一次只需毫秒级，
        # 等一小会儿换准确的计数是值得的；超过截止时间才放弃并 WARN。
        private def acquire(lock : Path) : Bool
          deadline = ::Time.utc + LOCK_WAIT_SECONDS.seconds
          loop do
            outcome = try_mkdir(lock)
            return true if outcome == :acquired
            return false if outcome == :error
            # 已有持有者：先看是不是残留锁，再决定接着等还是放弃
            if stale_lock?(lock)
              Log.warn { "usage lock stale, taking over" }
              # 必须用 rm_rf 而不是 Dir.delete：我们的锁目录里放了 pid 文件，
              # `Dir.delete` 在**非空目录**上必然失败（实测 "目录不是空的"），
              # 那样清理永远不成功。首版这里 rescue 掉失败后 `next`，
              # 而 `next` 又跳过了 deadline 检查——于是锁一旦残留就让
              # `skills.view` 无限自旋挂死。这是终验判 blocker 的成因。
              begin
                FileUtils.rm_rf(lock)
              rescue
                # 别人先清掉了也一样，继续走下面的等待/放弃判定
              end
            end
            # 无论是否走过接管分支，都必须检查截止时间（`next` 曾经绕过它）
            return false if ::Time.utc >= deadline
            sleep LOCK_RETRY_MILLISECONDS.milliseconds
          end
        end

        # 一次抢锁尝试的三态：拿到 / 别人占着 / 意外错误。
        #
        # 注意 Windows 上并发 `mkdir` 竞态并不总是抛 `AlreadyExistsError`——
        # 实测会遇到 `拒绝访问`（目录正在被创建/删除的瞬间）。把它也归为
        # 「占着」并重试，否则并发下会有零星计数被当成意外错误丢弃
        # （8 进程 × 20 次实测 159/160）。
        private def try_mkdir(lock : Path) : Symbol
          Dir.mkdir(lock)
          :acquired
        rescue File::AlreadyExistsError
          :busy
        rescue ex : ::Exception
          # 判据是**事实**而不是错误文案：目录此刻存在就说明是争用，重试即可。
          # 首版用中英文错误消息子串匹配（"拒绝访问" / "already exists"…），
          # 随系统语言、Crystal 版本、平台文案变化而失效——那类判据本质上
          # 不可靠。改为回看目录是否存在，语言无关。
          return :busy if Dir.exists?(lock)
          Log.warn { "usage lock unavailable (#{ex.message})" }
          :error
        end

        # 锁目录的 mtime 早于阈值即认为残留。阈值取「远超任何一次正常写入」
        # 的量级——正常持锁只覆盖一次读改写。
        private def stale_lock?(lock : Path) : Bool
          info = File.info(lock)
          ::Time.utc - info.modification_time > STALE_LOCK_SECONDS.seconds
        rescue
          false # 读不到就当新鲜，宁可跳过也不误删别人正在用的锁
        end
      end
    end
  end
end
