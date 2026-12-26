require "spec"
require "file_utils"
require "../../../src/sessions/compaction/idle_sealer"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/platform/config/loader"

# spec 助手（顶层，命名 is_ 前缀）
def idl_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-idle-sealer-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def idl_config(yaml : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

def idl_backdate(store : ::Sebas::Platform::Store::Store, key : String, idle : ::Time::Span) : Nil
  at = (::Time.utc - idle).to_rfc3339(fraction_digits: 9)
  store.db.exec("UPDATE sessions SET last_active_at = ? WHERE session_key = ?", at, key)
end

# 固定摘要桩：验证「压缩器结果被写进段行」与调用次数
class IsFixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    ::Sebas::Sessions::Compaction::CompactionResult.new("占位摘要 #{transcript.size} 条", 42, 0)
  end
end

# 模拟「transcript 快照读出后、封口前」来了新消息：压缩期间追加一行（不改 Store 子类，
# 避免 Store 虚拟类型触发 Crystal 1.22 codegen 缺陷；语义与原竞态用例一致）
class IsLateAppendCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def initialize(@store : ::Sebas::Platform::Store::Store)
    @late_done = false
  end

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    unless @late_done
      @late_done = true
      @store.append_transcript(session_key, "user", "late message arriving during seal")
    end
    ::Sebas::Sessions::Compaction::CompactionResult.new("占位摘要 #{transcript.size} 条", 42, 0)
  end
end

# 失败压缩器：压缩失败 → 段保持 open、不阻塞（§10）
class IsFailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise "compactor down"
  end
end

module Sebas
  describe "闲置封口作业（M4x-TopicSeg-WP2 #540，契约 §2.2/§7.1/§10）" do
    it "闲置超阈值且段原文超 min_tokens：调压缩器按锚点封口，摘要落段、会话转 dormant" do
      store, lifecycle, dir = idl_env
      begin
        compactor = IsFixedCompactor.new
        config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        key = "agent:main:acc:email:idle@example.com"
        lifecycle.touch(key, "main", "user")
        2.times { |i| store.append_transcript(key, "user", "line #{i}") }
        idl_backdate(store, key, 40.minutes)

        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        sealer.scan_once.should eq(1)
        compactor.calls.should eq(1)

        sealed = store.sealed_topic_segments(key, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("占位摘要 2 条")
        sealed.first.summary_tokens.should eq(42)
        store.open_topic_segment(key).should be_nil
        lifecycle.get(key).try(&.status).should eq("dormant")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "未超阈值 / 未闲置 / 短段低于 min_tokens 均不封口；enabled=false 跳过" do
      store, lifecycle, dir = idl_env
      begin
        compactor = IsFixedCompactor.new
        key = "agent:main:acc:email:quiet@example.com"
        lifecycle.touch(key, "main", "user")
        2.times { |i| store.append_transcript(key, "user", "line #{i}") }

        # 未闲置（刚 touch）
        config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        sealer.scan_once.should eq(0)

        # 闲置但 min_tokens 高（默认 2000）
        idl_backdate(store, key, 40.minutes)
        high_config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
          YAML
        high_sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { high_config })
        high_sealer.scan_once.should eq(0)

        # 闲置且超阈值，但 enabled=false（agent 定向关闭）
        disabled = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {enabled: false, min_tokens: 1}
          YAML
        disabled_sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { disabled })
        disabled_sealer.scan_once.should eq(0)
        compactor.calls.should eq(0)
        store.open_topic_segment(key).should_not be_nil
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "fork_child 与 archived 不扫描" do
      store, lifecycle, dir = idl_env
      begin
        compactor = IsFixedCompactor.new
        config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        fork_key = "agent:main:acc:email:parent:internal:fork:f1"
        lifecycle.touch(fork_key, "main", "fork_child", "f1")
        idl_backdate(store, fork_key, 40.minutes)

        archived_key = "agent:main:acc:email:archived@example.com"
        lifecycle.touch(archived_key, "main", "user")
        store.append_transcript(archived_key, "user", "old line")
        store.db.exec("UPDATE sessions SET status = 'archived', last_active_at = ? WHERE session_key = ?",
          (::Time.utc - 40.minutes).to_rfc3339(fraction_digits: 9), archived_key)

        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        sealer.scan_once.should eq(0)
        compactor.calls.should eq(0)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "压缩失败：段保持 open、会话不转 dormant、不阻塞后续扫描（§10 失败隔离）" do
      store, lifecycle, dir = idl_env
      begin
        config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        key = "agent:main:acc:email:failing@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "content")
        idl_backdate(store, key, 40.minutes)

        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, IsFailingCompactor.new,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        sealer.scan_once.should eq(0)
        store.open_topic_segment(key).should_not be_nil
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "热更新生效：配置在两次扫描之间切换 enabled，新周期即用新值" do
      store, lifecycle, dir = idl_env
      begin
        compactor = IsFixedCompactor.new
        enabled = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        disabled = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {enabled: false, min_tokens: 1}
          YAML
        key = "agent:main:acc:email:hot@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "content")
        idl_backdate(store, key, 40.minutes)

        current = disabled
        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { current })
        sealer.scan_once.should eq(0) # 关闭态不封口
        current = enabled             # 模拟热更新换引用
        sealer.scan_once.should eq(1) # 新周期即生效
        compactor.calls.should eq(1)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "token 启发式：CJK 按 1、其余按 4 字符 ≈ 1" do
      Sessions::Compaction::IdleSealer.estimate_tokens(["中文四字"]).should eq(4)
      Sessions::Compaction::IdleSealer.estimate_tokens(["abcd"]).should eq(1)
      Sessions::Compaction::IdleSealer.estimate_tokens(["abcde"]).should eq(2)
    end

    it "封口竞态（#554 m1）：快照后到达的消息不被划入未摘要的已封段，落入下一 open 段" do
      dir = Path[Dir.tempdir, "sebas-idle-sealer-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = Sessions::Lifecycle::Store.new(store, dir)
      begin
        config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        key = "agent:main:acc:email:race@example.com"
        lifecycle.touch(key, "main", "user")
        2.times { |i| store.append_transcript(key, "user", "line #{i}") }
        idl_backdate(store, key, 40.minutes)

        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, IsLateAppendCompactor.new(store),
          clock: -> { ::Time.utc }, config_provider: -> { config })
        sealer.scan_once.should eq(1)
        sealed = store.sealed_topic_segments(key, 5).first
        sealed.last_transcript_id.should eq(2) # 摘要只覆盖已读快照 id 1..2
        open = store.open_topic_segment(key)
        open.should_not be_nil # 晚到消息（id 3）留在下一 open 段
        open.try(&.first_transcript_id).should eq(3)
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "阈值边界（#554 a5）：恰好 idle_after / 恰好 min_tokens 封口，差一不封口" do
      store, lifecycle, dir = idl_env
      begin
        compactor = IsFixedCompactor.new
        config = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 1}
          YAML
        key = "agent:main:acc:email:boundary@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "abcd") # 恰 1 token
        sealer = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { config })

        idl_backdate(store, key, 30.minutes - 1.second)
        sealer.scan_once.should eq(0) # 差一秒未闲置
        idl_backdate(store, key, 30.minutes)
        sealer.scan_once.should eq(1) # 恰好 30m 且恰 1 token（min_tokens=1）

        high = idl_config(<<-YAML)
          agents:
            main:
              model: fake/chat
              compaction:
                idle: {min_tokens: 2}
          YAML
        # 新会话：1 token < min_tokens=2 → 不封口
        key2 = "agent:main:acc:email:boundary2@example.com"
        lifecycle.touch(key2, "main", "user")
        store.append_transcript(key2, "user", "abcd")
        idl_backdate(store, key2, 40.minutes)
        tuned = Sessions::Compaction::IdleSealer.new(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { high })
        tuned.scan_once.should eq(0) # 1 token 差一
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
