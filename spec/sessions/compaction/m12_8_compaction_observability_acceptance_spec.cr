# frozen_string_literal: true

# spec-external-ok: M12.8-WP3 独立验收，仅临时目录与临时 SQLite；不访问外部网络。
require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"
require "../../../src/platform/config/loader"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/sessions/compaction/idle_sealer"
require "../../../src/sessions/compaction/llm_compactor"

def m128_obs_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-m128-obs-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def m128_obs_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(
    "agents:\n  main:\n    model: fake/chat\n    compaction:\n      idle: { min_tokens: 1 }\n"
  )
end

def m128_backdate(store : ::Sebas::Platform::Store::Store, key : String, idle : ::Time::Span) : Nil
  at = (::Time.utc - idle).to_rfc3339(fraction_digits: 9)
  store.db.exec("UPDATE sessions SET last_active_at = ? WHERE session_key = ?", at, key)
end

def m128_mark_archived(store : ::Sebas::Platform::Store::Store, key : String) : Nil
  store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", key)
end

def m128_capture(sources : Array({String, ::Log::Severity}), &)
  backend = ::Log::MemoryBackend.new
  begin
    sources.each { |source, level| ::Log.builder.bind(source, level, backend) }
    yield
  ensure
    sources.each { |source, level| ::Log.builder.unbind(source, level, backend) }
  end
  backend.entries.dup
end

def m128_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

class M128AcceptProvider < ::Sebas::Providers::Provider
  getter calls = 0
  property error_message : String? = nil

  def initialize(@script : Array(String), model : String = "m128/model")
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

class M128FixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    ::Sebas::Sessions::Compaction::CompactionResult.new("M128_SUMMARY_SECRET_MARKER", 37, 0)
  end
end

class M128FailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise "M128_COMPACTOR_FAIL_SECRET"
  end
end

module Sebas
  describe "M12.8-WP3 compaction 日志验收：E1–E4、E7（#1162）" do
    it "E1/E7 Store 成功封口统一 info 字段闭集；失败不误报，日志不含正文/摘要/凭据" do
      store, lifecycle, dir = m128_obs_env
      begin
        key = "agent:main:acc:email:m128-store-log@example.com"
        lifecycle.touch(key, "main", "user")
        store.ensure_open_topic_segment(key).should_not be_nil
        store.append_transcript(key, "user", "M128_BODY_SECRET_MARKER first line")
        store.append_transcript(key, "assistant", "M128_CREDENTIAL_ENV_MARKER second line")
        anchor = m128_unwrap(store.last_transcript_id(key))
        summary = ::Sebas::Platform::Store::TopicSegmentSummary.new("M128_SUMMARY_SECRET_MARKER", 23)
        outcome = nil
        entries = m128_capture([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          outcome = store.seal_topic_segment(key, anchor, summary, source: "idle", event_id: "evt-m128-1")
        end
        sealed = m128_unwrap(outcome).sealed
        entries.size.should eq(1)
        entry = entries.first
        entry.source.should eq("sebas.platform.store.topic_segment")
        entry.severity.should eq(::Log::Severity::Info)
        msg = entry.message
        msg.should start_with("topic segment sealed: ")
        msg.should contain("session_key=#{key}")
        msg.should contain("segment_id=#{sealed.segment_id}")
        msg.should contain("seq=1")
        msg.should contain("anchor=#{anchor}")
        msg.should contain("summary_tokens=23")
        msg.should contain("sealed_at=#{sealed.sealed_at}")
        msg.should contain("source=idle")
        msg.should contain("event_id=evt-m128-1")
        msg.should_not contain("M128_BODY_SECRET_MARKER")
        msg.should_not contain("M128_CREDENTIAL_ENV_MARKER")
        msg.should_not contain("M128_SUMMARY_SECRET_MARKER")
        msg.should_not contain("summary=")

        # 可选字段缺省：无 summary_tokens/event_id，source 缺省 unknown。
        key2 = "agent:main:acc:email:m128-store-default@example.com"
        lifecycle.touch(key2, "main", "user")
        store.ensure_open_topic_segment(key2).should_not be_nil
        store.append_transcript(key2, "user", "M128_BODY_SECRET_MARKER optional body")
        anchor2 = m128_unwrap(store.last_transcript_id(key2))
        outcome2 = nil
        entries2 = m128_capture([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          outcome2 = store.seal_topic_segment(key2, anchor2)
        end
        sealed2 = m128_unwrap(outcome2).sealed
        entries2.size.should eq(1)
        msg2 = entries2.first.message
        msg2.should contain("session_key=#{key2}")
        msg2.should contain("anchor=#{anchor2}")
        msg2.should contain("sealed_at=#{sealed2.sealed_at}")
        msg2.should contain("source=unknown")
        msg2.should_not contain("summary_tokens=")
        msg2.should_not contain("event_id=")
        msg2.should_not contain("M128_BODY_SECRET_MARKER")

        # 无 open 段与锚点越界（事务回滚）均不打成功日志。
        entries3 = m128_capture([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          store.seal_topic_segment(key2, anchor2, source: "idle").should be_nil
        end
        entries3.should be_empty

        bad_key = "agent:main:acc:email:m128-store-bad-anchor@example.com"
        lifecycle.touch(bad_key, "main", "user")
        store.ensure_open_topic_segment(bad_key).should_not be_nil
        store.append_transcript(bad_key, "user", "M128_BODY_SECRET_MARKER bad anchor")
        entries4 = m128_capture([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          expect_raises(::Sebas::Platform::Store::StoreError, /晚于转写尾/) do
            store.seal_topic_segment(bad_key, 99_i64, source: "idle", event_id: "evt-m128-bad")
          end
        end
        entries4.should be_empty
        store.open_topic_segment(bad_key).should_not be_nil
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E3/E7 LLMCompactor 成功 info 与截断 info 保留；失败/空摘要/空输入不打成功日志" do
      provider = M128AcceptProvider.new(["M128_SUMMARY_SECRET_MARKER 关键事实"])
      compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        provider.as(::Sebas::Providers::Provider)
      })
      result = nil
      entries = m128_capture([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        result = compactor.compact("agent:ops:local:tui:operator", ["abc", "defgh"])
      end
      res = m128_unwrap(result)
      entries.size.should eq(1)
      entries.first.severity.should eq(::Log::Severity::Info)
      msg = entries.first.message
      msg.should contain("compaction summary complete:")
      msg.should contain("model=m128/model")
      msg.should contain("input_entries=2")
      msg.should contain("input_chars=8")
      msg.should contain("summary_tokens=#{res.summary_tokens}")
      msg.should_not contain("M128_SUMMARY_SECRET_MARKER")
      msg.should_not contain("abc")

      failed = M128AcceptProvider.new(["unused"])
      failed.error_message = "M128_PROVIDER_FAIL"
      failed_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        failed.as(::Sebas::Providers::Provider)
      })
      failed_entries = m128_capture([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        expect_raises(::Sebas::Sessions::Compaction::CompactionError, /provider failed/) do
          failed_compactor.compact("agent:main:local:tui:op", ["M128_BODY_SECRET_MARKER"])
        end
      end
      failed_entries.should be_empty

      blank = M128AcceptProvider.new([""])
      blank_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        blank.as(::Sebas::Providers::Provider)
      })
      blank_entries = m128_capture([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        expect_raises(::Sebas::Sessions::Compaction::CompactionError, /empty summary/) do
          blank_compactor.compact("agent:main:local:tui:op", ["hello"])
        end
      end
      blank_entries.should be_empty

      untouched = M128AcceptProvider.new(["never"])
      untouched_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        untouched.as(::Sebas::Providers::Provider)
      })
      untouched_entries = m128_capture([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        untouched_compactor.compact("agent:main:local:tui:op", [] of String)
      end
      untouched_entries.should be_empty
      untouched.calls.should eq(0)

      long_provider = M128AcceptProvider.new(["截断后摘要"])
      long_compactor = ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_agent_id : String) {
        long_provider.as(::Sebas::Providers::Provider)
      }, input_limit: 20)
      long_transcript = ["M128_BODY_SECRET_MARKER" + "a" * 5, "b" * 15, "c" * 15]
      long_chars = long_transcript.sum(&.size)
      long_result = nil
      entries = m128_capture([{"sebas.sessions.compaction.llm", ::Log::Severity::Info}]) do
        long_result = long_compactor.compact("agent:main:local:tui:op", long_transcript)
      end
      entries.size.should eq(2)
      msgs = entries.map(&.message)
      msgs.any?(&.includes?("compaction input truncated: #{long_chars} chars")).should be_true
      success = msgs.find!(&.includes?("compaction summary complete:"))
      success.should contain("input_entries=3")
      success.should contain("input_chars=#{long_chars}")
      success.should contain("summary_tokens=#{m128_unwrap(long_result).summary_tokens}")
      msgs.join("\n").should_not contain("M128_BODY_SECRET_MARKER")
    end

    it "E2/E4/E7 idle 每轮 scan debug（scanned/sealed）与统一 info；解析/压缩失败不误报" do
      store, lifecycle, dir = m128_obs_env
      begin
        hit = "agent:main:acc:email:m128-idle-hit@example.com"
        quiet = "agent:main:acc:email:m128-idle-quiet@example.com"
        archived = "agent:main:acc:email:m128-idle-arch@example.com"
        fork = "agent:main:acc:email:m128-idle-fork@example.com"
        lifecycle.touch(hit, "main", "user")
        store.ensure_open_topic_segment(hit).should_not be_nil
        2.times { store.append_transcript(hit, "user", "M128_BODY_SECRET_MARKER idle line") }
        m128_backdate(store, hit, 40.minutes)

        lifecycle.touch(quiet, "main", "user")
        store.append_transcript(quiet, "user", "quiet line")

        lifecycle.touch(archived, "main", "user")
        store.append_transcript(archived, "user", "archived line")
        m128_mark_archived(store, archived)
        m128_backdate(store, archived, 40.minutes)

        lifecycle.touch(fork, "main", "fork_child", "f1")
        m128_backdate(store, fork, 40.minutes)

        config = m128_obs_config
        sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(store, lifecycle,
          ::Sebas::Sessions::Compaction::CompactionRunner.new, M128FixedCompactor.new,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        entries = m128_capture([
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
        seal_msg.should contain("summary_tokens=37")
        seal_msg.should_not contain("M128_BODY_SECRET_MARKER")
        seal_msg.should_not contain("M128_SUMMARY_SECRET_MARKER")
        idle_entries.size.should eq(1)
        idle_entries.first.severity.should eq(::Log::Severity::Debug)
        idle_entries.first.message.should contain("scanned=2 sealed=1")

        # 第二轮扫描同样打 debug（sealed=0），不重复成功封口日志。
        entries2 = m128_capture([
          {"sebas.platform.store.topic_segment", ::Log::Severity::Info},
          {"sebas.sessions.compaction.idle", ::Log::Severity::Debug},
        ]) do
          sealer.scan_once.should eq(0)
        end
        entries2.select(&.source.==("sebas.platform.store.topic_segment")).should be_empty
        idle2 = entries2.select(&.source.==("sebas.sessions.compaction.idle"))
        idle2.size.should eq(1)
        idle2.first.message.should contain("scanned=2 sealed=0")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E2/E7 idle 解析失败与单会话压缩失败保留 warn/debug，无成功封口日志且段保持 open" do
      store, lifecycle, dir = m128_obs_env
      begin
        bad_time = "agent:main:acc:email:m128-idle-badtime@example.com"
        lifecycle.touch(bad_time, "main", "user")
        store.append_transcript(bad_time, "user", "M128_BODY_SECRET_MARKER bad time")
        store.db.exec("UPDATE sessions SET last_active_at = 'not-a-time' WHERE session_key = ?", bad_time)

        failing = "agent:main:acc:email:m128-idle-fail@example.com"
        lifecycle.touch(failing, "main", "user")
        store.append_transcript(failing, "user", "M128_BODY_SECRET_MARKER failing")
        m128_backdate(store, failing, 40.minutes)

        config = m128_obs_config
        sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(store, lifecycle,
          ::Sebas::Sessions::Compaction::CompactionRunner.new, M128FailingCompactor.new,
          clock: -> { ::Time.utc }, config_provider: -> { config })
        entries = m128_capture([
          {"sebas.platform.store.topic_segment", ::Log::Severity::Info},
          {"sebas.sessions.compaction.idle", ::Log::Severity::Debug},
        ]) do
          sealer.scan_once.should eq(0)
        end
        entries.select(&.source.==("sebas.platform.store.topic_segment")).should be_empty
        idle_msgs = entries.select(&.source.==("sebas.sessions.compaction.idle")).map(&.message)
        idle_msgs.any?(&.includes?("idle scan skipped: unparsable last_active_at")).should be_true
        idle_msgs.any?(&.includes?("idle seal skipped (session=#{failing})")).should be_true
        idle_msgs.any?(&.includes?("scanned=2 sealed=0")).should be_true
        idle_msgs.join("\n").should_not contain("M128_BODY_SECRET_MARKER")
        idle_msgs.join("\n").should_not contain("M128_SUMMARY_SECRET_MARKER")
        store.open_topic_segment(failing).should_not be_nil
        store.open_topic_segment(bad_time).should_not be_nil
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E4/E7 IdleSealer 启动 info 与扫描崩溃 error 保留；每轮 debug 仍打且不写异常/正文" do
      store, lifecycle, dir = m128_obs_env
      begin
        config = m128_obs_config
        calls = 0
        provider = -> {
          calls += 1
          raise "M128_CRASH_SECRET" if calls == 1
          config
        }
        sealer = ::Sebas::Sessions::Compaction::IdleSealer.new(store, lifecycle,
          ::Sebas::Sessions::Compaction::CompactionRunner.new, M128FixedCompactor.new,
          scan_interval: 5.milliseconds, config_provider: provider)
        entries = m128_capture([
          {"sebas.platform.store.topic_segment", ::Log::Severity::Info},
          {"sebas.sessions.compaction.idle", ::Log::Severity::Debug},
        ]) do
          sealer.start
          deadline = ::Time.instant + 2.seconds
          while calls < 2 && ::Time.instant < deadline
            sleep 5.milliseconds
          end
          calls.should be >= 2
        ensure
          sealer.stop
          sleep 15.milliseconds
        end
        entries.select(&.source.==("sebas.platform.store.topic_segment")).should be_empty
        idle_entries = entries.select(&.source.==("sebas.sessions.compaction.idle"))
        msgs = idle_entries.map(&.message)
        msgs.any?(&.includes?("idle sealing supervisor started")).should be_true
        msgs.any?(&.includes?("idle sealing scan crashed; next tick retries")).should be_true
        msgs.any?(&.includes?("scanned=0 sealed=0")).should be_true
        msgs.join("\n").should_not contain("M128_CRASH_SECRET")
        msgs.join("\n").should_not contain("M128_BODY_SECRET_MARKER")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E2/E7 归档与 Lifecycle#seal_segment 统一 info：source=archive/new、event_id 透传、脱敏" do
      store, lifecycle, dir = m128_obs_env
      begin
        key = "agent:main:acc:email:m128-archive-log@example.com"
        lifecycle.touch(key, "main", "user")
        store.ensure_open_topic_segment(key).should_not be_nil
        store.append_transcript(key, "user", "M128_BODY_SECRET_MARKER first")
        store.append_transcript(key, "assistant", "M128_CREDENTIAL_ENV_MARKER second")
        entries = m128_capture([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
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
        msg.should_not contain("M128_BODY_SECRET_MARKER")
        msg.should_not contain("M128_CREDENTIAL_ENV_MARKER")
        lifecycle.get(key).try(&.status).should eq("archived")

        key2 = "agent:main:acc:email:m128-lifecycle-log@example.com"
        lifecycle.touch(key2, "main", "user")
        store.ensure_open_topic_segment(key2).should_not be_nil
        store.append_transcript(key2, "user", "M128_BODY_SECRET_MARKER lifecycle")
        anchor2 = m128_unwrap(store.last_transcript_id(key2))
        summary = ::Sebas::Platform::Store::TopicSegmentSummary.new("M128_SUMMARY_SECRET_MARKER", 9)
        entries2 = m128_capture([{"sebas.platform.store.topic_segment", ::Log::Severity::Info}]) do
          lifecycle.seal_segment(key2, anchor2, summary, source: "new", event_id: "evt-m128-lifecycle")
            .should_not be_nil
        end
        entries2.size.should eq(1)
        msg2 = entries2.first.message
        msg2.should contain("source=new")
        msg2.should contain("event_id=evt-m128-lifecycle")
        msg2.should contain("summary_tokens=9")
        msg2.should_not contain("M128_BODY_SECRET_MARKER")
        msg2.should_not contain("M128_SUMMARY_SECRET_MARKER")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
