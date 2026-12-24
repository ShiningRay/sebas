require "spec"
require "json"
require "file_utils"
require "../../../src/sessions/compaction/segment_sealer"
require "../../../src/sessions/compaction/compactor"
require "../../../src/sessions/compaction/llm_compactor"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/platform/store/store"
require "../../../src/plugins/hook_bus"
require "../../../src/plugins/hook_dispatcher"
require "../../../src/plugins/manifest"

def ss_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-segment-sealer-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def ss_wait_hooks(rec : Sebas::SsRecordingHookDispatch, count : Int32, timeout : ::Time::Span = 2.seconds) : Nil
  deadline = ::Time.instant + timeout
  until rec.hooks_seen.size >= count
    break if ::Time.instant >= deadline
    sleep 10.milliseconds
  end
end

def ss_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

class SsFixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  getter transcripts = [] of Array(String)

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @transcripts << transcript
    ::Sebas::Sessions::Compaction::CompactionResult.new("共用封口摘要 #{transcript.size} 条", 21, 0)
  end
end

class SsFailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise ::Sebas::Sessions::Compaction::CompactionError.new("compactor down")
  end
end

# 模拟「闲置压缩在途时另一路先提交封口」：compact 期间封口并开新段
class SsConflictCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0

  def initialize(@lifecycle : ::Sebas::Sessions::Lifecycle::Store,
                 @session_key : String, @other_anchor : Int64)
  end

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @lifecycle.seal_segment(@session_key, @other_anchor,
      ::Sebas::Platform::Store::TopicSegmentSummary.new("先到摘要", 9))
    ::Sebas::Sessions::Compaction::CompactionResult.new("后到摘要", 9, 0)
  end
end

module Sebas
  # 观察型桩：记录派发的 hook（与 compaction_archive_spec 同型，类名独立）
  class SsRecordingHookDispatch < ::Sebas::Plugins::Dispatch
    getter hooks_seen = [] of String

    def initialize
      super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub"]))
    end

    def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                             payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
      hooks_seen << hook
      ::Sebas::Plugins::CallOutcome.success(nil, 0)
    end
  end

  describe "共用封口过程（M11.6-WP2 #981，契约 §4.3/§4.5）" do
    it "runner → compactor → commit seal_segment：摘要落段行、按锚点封口" do
      store, lifecycle, dir = ss_env
      begin
        key = "agent:main:test-acc:email:ss1@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "row1")
        store.append_transcript(key, "agent", "row2")
        open = ss_unwrap(store.open_topic_segment(key))
        compactor = SsFixedCompactor.new
        anchor = ss_unwrap(store.last_transcript_id(key))

        outcome = Sessions::Compaction::SegmentSealer.seal(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor, key, open, anchor, ["row1", "row2"])
        outcome.should_not be_nil
        compactor.calls.should eq(1)
        compactor.transcripts.should eq([["row1", "row2"]])
        sealed = store.sealed_topic_segments(key, 5).first
        sealed.summary_text.should eq("共用封口摘要 2 条")
        sealed.summary_tokens.should eq(21)
        sealed.last_transcript_id.should eq(2)
        store.open_topic_segment(key).should be_nil
        lifecycle.get(key).try(&.status).should eq("dormant")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "空转写或无 runner/compactor：不调压缩器，只封段（/new 既有口径）" do
      store, lifecycle, dir = ss_env
      begin
        key = "agent:main:test-acc:email:ss2@example.com"
        lifecycle.touch(key, "main", "user")
        open = ss_unwrap(store.open_topic_segment(key))
        compactor = SsFixedCompactor.new

        outcome = Sessions::Compaction::SegmentSealer.seal(store, lifecycle,
          Sessions::Compaction::CompactionRunner.new, compactor, key, open,
          open.first_transcript_id - 1, [] of String)
        outcome.should_not be_nil
        compactor.calls.should eq(0)
        store.sealed_topic_segments(key, 5).first.summary_text.should be_nil

        key2 = "agent:main:test-acc:email:ss3@example.com"
        lifecycle.touch(key2, "main", "user")
        store.append_transcript(key2, "user", "hello")
        open2 = ss_unwrap(store.open_topic_segment(key2))
        anchor2 = ss_unwrap(store.last_transcript_id(key2))
        outcome2 = Sessions::Compaction::SegmentSealer.seal(store, lifecycle,
          nil, nil, key2, open2, anchor2, ["hello"])
        outcome2.should_not be_nil
        store.sealed_topic_segments(key2, 5).size.should eq(1)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "压缩器失败：段保持 open、异常上抛、不触发 compact.after" do
      store, lifecycle, dir = ss_env
      begin
        key = "agent:main:test-acc:email:ss4@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "row1")
        open = ss_unwrap(store.open_topic_segment(key))
        anchor = ss_unwrap(store.last_transcript_id(key))

        rec = SsRecordingHookDispatch.new
        dispatcher = ::Sebas::Plugins::HookDispatcher.new
        dispatcher.dispatch = rec
        manifest = ::Sebas::Plugins::Manifest.parse(%({"schema_version":1,"id":"ss-hooks","version":"1.0.0","api_version":"1","hooks":["session.compact.before","session.compact.after"],"capabilities":["hooks.sensitive"]}))
        dispatcher.subscribe("session.compact.before", manifest, "ss-hooks")
        dispatcher.subscribe("session.compact.after", manifest, "ss-hooks")
        runner = Sessions::Compaction::CompactionRunner.new(::Sebas::Plugins::HookBus.new(dispatcher))

        expect_raises(Sessions::Compaction::CompactionError, /compactor down/) do
          Sessions::Compaction::SegmentSealer.seal(store, lifecycle,
            runner, SsFailingCompactor.new, key, open, anchor, ["row1"])
        end
        ss_wait_hooks(rec, 1)
        sleep 50.milliseconds
        rec.hooks_seen.should eq(["session.compact.before"])
        store.sealed_topic_segments(key, 5).should be_empty
        store.open_topic_segment(key).should_not be_nil
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "竞态兜底（E6）：压缩在途期间另一路已封口并开新段 → SealConflict，不落第二条摘要、无 compact.after" do
      store, lifecycle, dir = ss_env
      begin
        key = "agent:main:test-acc:email:ss5@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "row1")
        store.append_transcript(key, "agent", "row2")
        store.append_transcript(key, "user", "trigger") # 新消息（触发 token 路径）
        open = ss_unwrap(store.open_topic_segment(key))
        # 闲置快照：rows 1..2，锚点 2；另一路（token）在途时按锚点 2 先封口并开新段承接 row3
        compactor = SsConflictCompactor.new(lifecycle, key, 2_i64)

        rec = SsRecordingHookDispatch.new
        dispatcher = ::Sebas::Plugins::HookDispatcher.new
        dispatcher.dispatch = rec
        manifest = ::Sebas::Plugins::Manifest.parse(%({"schema_version":1,"id":"ss-race","version":"1.0.0","api_version":"1","hooks":["session.compact.before","session.compact.after"],"capabilities":["hooks.sensitive"]}))
        dispatcher.subscribe("session.compact.before", manifest, "ss-race")
        dispatcher.subscribe("session.compact.after", manifest, "ss-race")
        runner = Sessions::Compaction::CompactionRunner.new(::Sebas::Plugins::HookBus.new(dispatcher))

        expect_raises(Sessions::Compaction::SegmentSealer::SealConflict, /封口在途期间变更/) do
          Sessions::Compaction::SegmentSealer.seal(store, lifecycle,
            runner, compactor, key, open, 2_i64, ["row1", "row2"])
        end
        ss_wait_hooks(rec, 1)
        sleep 50.milliseconds
        rec.hooks_seen.should eq(["session.compact.before"])
        sealed = store.sealed_topic_segments(key, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("先到摘要")
        sealed.first.last_transcript_id.should eq(2)
        open_after = ss_unwrap(store.open_topic_segment(key))
        open_after.first_transcript_id.should eq(3)
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
