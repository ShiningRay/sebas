require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"
require "../../../src/platform/config/loader"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/sessions/compaction/idle_sealer"
require "../../../src/sessions/compaction/llm_compactor"

# M12.8-WP1 #1160：LLMCompactor / IdleSealer 日志与三路径封口上下文（E1–E4）。
def obs_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-compaction-obs-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def obs_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
    agents:
      main:
        model: fake/chat
        compaction:
          idle: { min_tokens: 1 }
    YAML
end

def obs_backdate(store : ::Sebas::Platform::Store::Store, key : String, idle : ::Time::Span) : Nil
  at = (::Time.utc - idle).to_rfc3339(fraction_digits: 9)
  store.db.exec("UPDATE sessions SET last_active_at = ? WHERE session_key = ?", at, key)
end

def obs_mark_archived(store : ::Sebas::Platform::Store::Store, key : String) : Nil
  store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", key)
end

def obs_capture_logs(sources : Array({String, ::Log::Severity}), &)
  backend = ::Log::MemoryBackend.new
  begin
    sources.each { |source, level| ::Log.builder.bind(source, level, backend) }
    yield
  ensure
    sources.each { |source, level| ::Log.builder.unbind(source, level, backend) }
  end
  backend.entries.dup
end

def obs_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

class ObsProbeProvider < ::Sebas::Providers::Provider
  getter calls = 0
  property error_message : String? = nil

  def initialize(@script : Array(String), model : String = "obs/model")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls += 1
    if message = @error_message
      return ::Sebas::Providers::Completion.error(message)
    end
    text = @script[@calls - 1]? || ""
    ::Sebas::Providers::Completion.new(text, nil)
  end
end

class ObsFixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    ::Sebas::Sessions::Compaction::CompactionResult.new("摘要正文BODY_MARKER", 42, 0)
  end
end

class ObsFailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise "obs compactor down"
  end
end

module Sebas
  describe "compaction 可观测性日志（M12.8-WP1 #1160 E1–E4）" do
    it "E3 LLMCompactor 成功 info 含 model/input_entries/input_chars/summary_tokens，不写摘要正文" do
      provider = ObsProbeProvider.new(["关键事实：无\n决策：无\n待办：无\n未决问题：无"])
      compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        provider.as(::Sebas::Providers::Provider)
      })
      result = nil
      entries = obs_capture_logs([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        result = compactor.compact("agent:ops:local:tui:operator", ["abc", "defgh"])
      end
      res = obs_unwrap(result)
      entries.size.should eq(1)
      entries.first.severity.should eq(::Log::Severity::Info)
      msg = entries.first.message
      msg.should contain("compaction summary complete:")
      msg.should contain("model=obs/model")
      msg.should contain("input_entries=2")
      msg.should contain("input_chars=8")
      msg.should contain("summary_tokens=#{res.summary_tokens}")
      msg.should_not contain("关键事实")
    end

    it "E3 失败/空摘要/空输入不打成功日志；截断 info 保留且成功日志 input_chars 记原输入总量" do
      failed = ObsProbeProvider.new(["unused"])
      failed.error_message = "upstream down"
      failed_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        failed.as(::Sebas::Providers::Provider)
      })
      entries = obs_capture_logs([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        expect_raises(::Sebas::Sessions::Compaction::CompactionError, /provider failed/) do
          failed_compactor.compact("agent:main:local:tui:op", ["hello"])
        end
      end
      entries.should be_empty

      blank = ObsProbeProvider.new([""])
      blank_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        blank.as(::Sebas::Providers::Provider)
      })
      entries = obs_capture_logs([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        expect_raises(::Sebas::Sessions::Compaction::CompactionError, /empty summary/) do
          blank_compactor.compact("agent:main:local:tui:op", ["hello"])
        end
      end
      entries.should be_empty

      untouched = ObsProbeProvider.new(["never"])
      untouched_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        untouched.as(::Sebas::Providers::Provider)
      })
      entries = obs_capture_logs([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        untouched_compactor.compact("agent:main:local:tui:op", [] of String)
      end
      entries.should be_empty
      untouched.calls.should eq(0)

      long_provider = ObsProbeProvider.new(["截断后摘要"])
      long_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        long_provider.as(::Sebas::Providers::Provider)
      }, input_limit: 20)
      long_result = nil
      entries = obs_capture_logs([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        long_result = long_compactor.compact("agent:main:local:tui:op",
          ["a" * 15, "b" * 15, "c" * 15])
      end
      entries.size.should eq(2)
      msgs = entries.map(&.message)
      msgs.any?(&.includes?("compaction input truncated: 45 chars")).should be_true
      success = msgs.find!(&.includes?("compaction summary complete:"))
      success.should contain("input_entries=3")
      success.should contain("input_chars=45")
      success.should contain("summary_tokens=#{obs_unwrap(long_result).summary_tokens}")
    end

    it "E2/E4 idle 路径：扫描 debug scanned=2 sealed=1，封口统一 info 一条且 source=idle" do
      store, lifecycle, dir = obs_env
      begin
        hit = "agent:main:acc:email:idle-log-hit@example.com"
        quiet = "agent:main:acc:email:idle-log-quiet@example.com"
        archived = "agent:main:acc:email:idle-log-arch@example.com"
        fork = "agent:main:acc:email:idle-log-fork@example.com"
        lifecycle.touch(hit, "main", "user")
        2.times { |i| store.append_transcript(hit, "user", "line #{i}") }
        obs_backdate(store, hit, 40.minutes)

        lifecycle.touch(quiet, "main", "user")
        store.append_transcript(quiet, "user", "quiet line")

        lifecycle.touch(archived, "main", "user")
        store.append_transcript(archived, "user", "archived line")
        obs_mark_archived(store, archived)
        obs_backdate(store, archived, 40.minutes)

        lifecycle.touch(fork, "main", "fork_child", "f1")
        obs_backdate(store, fork, 40.minutes)

        config = obs_config
        sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(store, lifecycle,
          ::Sebas::Sessions::Compaction::CompactionRunner.new, ObsFixedCompactor.new,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        entries = obs_capture_logs([
          {"sebas.platform.store.topic_segment", ::Log::Severity::Info},
          {"sebas.sessions.compaction.idle", ::Log::Severity::Debug},
        ]) do
          sealer.scan_once.should eq(1)
        end
        seal_entries = entries.select(&.source.==("sebas.platform.store.topic_segment"))
        idle_entries = entries.select(&.source.==("sebas.sessions.compaction.idle"))
        seal_entries.size.should eq(1)
        seal_msg = seal_entries.first.message
        seal_msg.should contain("session_key=#{hit}")
        seal_msg.should contain("source=idle")
        seal_msg.should contain("summary_tokens=42")
        seal_msg.should_not contain("摘要正文BODY_MARKER")

        idle_entries.size.should eq(1)
        idle_entries.first.severity.should eq(::Log::Severity::Debug)
        idle_entries.first.message.should contain("scanned=2 sealed=1")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E4 解析失败与单会话失败保留既有 warn/debug 且不打封口成功日志" do
      store, lifecycle, dir = obs_env
      begin
        bad_time = "agent:main:acc:email:idle-log-badtime@example.com"
        lifecycle.touch(bad_time, "main", "user")
        store.append_transcript(bad_time, "user", "content")
        store.db.exec("UPDATE sessions SET last_active_at = 'not-a-time' WHERE session_key = ?", bad_time)

        config = obs_config
        sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(store, lifecycle,
          ::Sebas::Sessions::Compaction::CompactionRunner.new, ObsFixedCompactor.new,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        entries = obs_capture_logs([
          {"sebas.platform.store.topic_segment", ::Log::Severity::Info},
          {"sebas.sessions.compaction.idle", ::Log::Severity::Debug},
        ]) do
          sealer.scan_once.should eq(0)
        end
        entries.select(&.source.==("sebas.platform.store.topic_segment")).should be_empty
        idle_msgs = entries.select(&.source.==("sebas.sessions.compaction.idle")).map(&.message)
        idle_msgs.any?(&.includes?("idle scan skipped: unparsable last_active_at")).should be_true
        idle_msgs.any?(&.includes?("scanned=1 sealed=0")).should be_true

        failing = "agent:main:acc:email:idle-log-fail@example.com"
        lifecycle.touch(failing, "main", "user")
        store.append_transcript(failing, "user", "content")
        obs_backdate(store, failing, 40.minutes)
        failing_sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(store, lifecycle,
          ::Sebas::Sessions::Compaction::CompactionRunner.new, ObsFailingCompactor.new,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        entries = obs_capture_logs([
          {"sebas.platform.store.topic_segment", ::Log::Severity::Info},
          {"sebas.sessions.compaction.idle", ::Log::Severity::Debug},
        ]) do
          failing_sealer.scan_once.should eq(0)
        end
        entries.select(&.source.==("sebas.platform.store.topic_segment")).should be_empty
        idle_msgs = entries.select(&.source.==("sebas.sessions.compaction.idle")).map(&.message)
        idle_msgs.any?(&.includes?("idle seal skipped (session=#{failing})")).should be_true
        idle_msgs.any?(&.includes?("scanned=2 sealed=0")).should be_true
        store.open_topic_segment(failing).should_not be_nil
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E2 归档路径恰好一条统一 info 且 source=archive、无 summary_tokens/event_id" do
      store, lifecycle, dir = obs_env
      begin
        key = "agent:main:acc:email:archive-log@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "first")
        store.append_transcript(key, "assistant", "second")
        entries = obs_capture_logs([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          lifecycle.archive(key).should be_true
        end
        entries.size.should eq(1)
        sealed = store.sealed_topic_segments(key, 1).first
        msg = entries.first.message
        msg.should contain("session_key=#{key}")
        msg.should contain("segment_id=#{sealed.segment_id}")
        msg.should contain("seq=1")
        msg.should contain("anchor=2")
        msg.should contain("sealed_at=#{sealed.sealed_at}")
        msg.should contain("source=archive")
        msg.should_not contain("summary_tokens=")
        msg.should_not contain("event_id=")
        lifecycle.get(key).try(&.status).should eq("archived")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "Lifecycle#seal_segment 透传 source/event_id 到统一日志" do
      store, lifecycle, dir = obs_env
      begin
        key = "agent:main:acc:email:lifecycle-log@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "hello")
        entries = obs_capture_logs([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          lifecycle.seal_segment(key, 1_i64, source: "new", event_id: "evt-lifecycle-log").should_not be_nil
        end
        entries.size.should eq(1)
        msg = entries.first.message
        msg.should contain("source=new")
        msg.should contain("event_id=evt-lifecycle-log")
        msg.should_not contain("summary_tokens=")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
