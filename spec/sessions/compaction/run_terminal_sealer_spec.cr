require "spec"
require "file_utils"
require "../../../src/sessions/compaction/run_terminal_sealer"
require "../../../src/sessions/compaction/compactor"
require "../../../src/sessions/compaction/llm_compactor"
require "../../../src/platform/store/store"
require "../../../src/sessions/lifecycle/lifecycle"

def rts_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-rts-spec", Random::Secure.hex(5)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def rts_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

class RtsRecordingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  getter transcripts = [] of Array(String)

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @transcripts << transcript
    ::Sebas::Sessions::Compaction::CompactionResult.new("run 终态摘要 #{transcript.size} 条", 17, 0)
  end
end

class RtsFailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise ::Sebas::Sessions::Compaction::CompactionError.new("compactor down")
  end
end

# 并发另一路在压缩在途先提交封口，模拟锚点竞态（E15/E16）
class RtsRacingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def initialize(@lifecycle : ::Sebas::Sessions::Lifecycle::Store, @session_key : String, @anchor : Int64)
  end

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @lifecycle.seal_segment(@session_key, @anchor,
      ::Sebas::Platform::Store::TopicSegmentSummary.new("先到摘要", 9))
    ::Sebas::Sessions::Compaction::CompactionResult.new("后到摘要", 9, 0)
  end
end

# 压缩在途有晚到原文，提交时 store 按快照锚点封口并开下一段承接（E16）
class RtsLateWriteCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def initialize(@store : ::Sebas::Platform::Store::Store, @session_key : String)
  end

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @store.append_transcript(@session_key, "system", "late write")
    ::Sebas::Sessions::Compaction::CompactionResult.new("快照摘要", 11, 0)
  end
end

module Sebas
  describe "run 终态封口入口（M11.7-WP2 #1213，契约 §4.4）" do
    key = "agent:main:engine:orchestration"

    it "E4 小段：估算 < min_tokens 不调压缩器，按锚点直接封口且摘要为空" do
      store, lifecycle, dir = rts_env
      begin
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "system", "join report")
        open = rts_unwrap(store.open_topic_segment(key))
        anchor = rts_unwrap(store.last_transcript_id(key))
        compactor = RtsRecordingCompactor.new
        result = Sessions::Compaction::RunTerminalSealer.new(store, lifecycle)
          .seal(key, 2000, Sessions::Compaction::CompactionRunner.new, compactor)
        result.outcome.should eq("sealed_small")
        result.segment_id.should_not be_nil
        compactor.calls.should eq(0)
        sealed = store.sealed_topic_segments(key, 5)
        sealed.size.should eq(1)
        sealed.first.segment_id.should eq(open.segment_id)
        sealed.first.status.should eq("sealed")
        sealed.first.last_transcript_id.should eq(anchor)
        sealed.first.summary_text.should be_nil
        sealed.first.summary_tokens.should be_nil
        store.open_topic_segment(key).should be_nil
        lifecycle.get(key).try(&.status).should eq("dormant")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E5 大段：估算 ≥ min_tokens 调压缩器，摘要与 tokens 落段行；边界等于阈值也调" do
      store, lifecycle, dir = rts_env
      begin
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "system", "abcd")
        open = rts_unwrap(store.open_topic_segment(key))
        estimate = Sessions::Compaction::TokenEstimate.estimate(["abcd"])
        compactor = RtsRecordingCompactor.new
        result = Sessions::Compaction::RunTerminalSealer.new(store, lifecycle)
          .seal(key, estimate.to_i32, Sessions::Compaction::CompactionRunner.new, compactor)
        result.outcome.should eq("sealed")
        compactor.calls.should eq(1)
        compactor.transcripts.should eq([["abcd"]])
        sealed = store.sealed_topic_segments(key, 5)
        sealed.size.should eq(1)
        sealed.first.segment_id.should eq(open.segment_id)
        sealed.first.summary_text.should eq("run 终态摘要 1 条")
        sealed.first.summary_tokens.should eq(17)
        sealed.first.last_transcript_id.should eq(rts_unwrap(store.last_transcript_id(key)))
        store.open_topic_segment(key).should be_nil
        lifecycle.get(key).try(&.status).should eq("dormant")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E6 空段：无原文跳过封口，段保持 open、会话 active、压缩器不调" do
      store, lifecycle, dir = rts_env
      begin
        lifecycle.touch(key, "main", "user")
        open = rts_unwrap(store.open_topic_segment(key))
        compactor = RtsRecordingCompactor.new
        result = Sessions::Compaction::RunTerminalSealer.new(store, lifecycle)
          .seal(key, 1, Sessions::Compaction::CompactionRunner.new, compactor)
        result.outcome.should eq("empty_segment")
        result.segment_id.should eq(open.segment_id)
        compactor.calls.should eq(0)
        store.sealed_topic_segments(key, 5).should be_empty
        store.open_topic_segment(key).try(&.segment_id).should eq(open.segment_id)
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "无 open 段：返回 no_open_segment，无副作用" do
      store, lifecycle, dir = rts_env
      begin
        compactor = RtsRecordingCompactor.new
        result = Sessions::Compaction::RunTerminalSealer.new(store, lifecycle)
          .seal(key, 1, Sessions::Compaction::CompactionRunner.new, compactor)
        result.outcome.should eq("no_open_segment")
        result.segment_id.should be_nil
        compactor.calls.should eq(0)
        lifecycle.get(key).should be_nil
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E15 压缩器失败：异常上抛，段保持 open、无 sealed 摘要" do
      store, lifecycle, dir = rts_env
      begin
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "system", "abcdefgh")
        open = rts_unwrap(store.open_topic_segment(key))
        expect_raises(Sessions::Compaction::CompactionError, /compactor down/) do
          Sessions::Compaction::RunTerminalSealer.new(store, lifecycle)
            .seal(key, 1, Sessions::Compaction::CompactionRunner.new, RtsFailingCompactor.new)
        end
        store.sealed_topic_segments(key, 5).should be_empty
        store.open_topic_segment(key).try(&.segment_id).should eq(open.segment_id)
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E15/E16 锚点竞态：在途另一路先封口抛 SealConflict，不覆写摘要" do
      store, lifecycle, dir = rts_env
      begin
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "system", "row1")
        store.append_transcript(key, "agent", "row2")
        open = rts_unwrap(store.open_topic_segment(key))
        anchor = rts_unwrap(store.last_transcript_id(key))
        expect_raises(Sessions::Compaction::SegmentSealer::SealConflict, /封口在途期间变更/) do
          Sessions::Compaction::RunTerminalSealer.new(store, lifecycle).seal(
            key, 1, Sessions::Compaction::CompactionRunner.new,
            RtsRacingCompactor.new(lifecycle, key, anchor))
        end
        sealed = store.sealed_topic_segments(key, 5)
        sealed.size.should eq(1)
        sealed.first.segment_id.should eq(open.segment_id)
        sealed.first.summary_text.should eq("先到摘要")
        store.open_topic_segment(key).should be_nil
        lifecycle.get(key).try(&.status).should eq("dormant")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E16 晚到回写：提交按快照锚点封口，快照后原文进新 open 段" do
      store, lifecycle, dir = rts_env
      begin
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "system", "row1")
        store.append_transcript(key, "agent", "row2")
        anchor = rts_unwrap(store.last_transcript_id(key))
        result = Sessions::Compaction::RunTerminalSealer.new(store, lifecycle).seal(
          key, 1, Sessions::Compaction::CompactionRunner.new,
          RtsLateWriteCompactor.new(store, key))
        result.outcome.should eq("sealed")
        sealed = store.sealed_topic_segments(key, 5)
        sealed.size.should eq(1)
        sealed.first.last_transcript_id.should eq(anchor)
        sealed.first.summary_text.should eq("快照摘要")
        next_open = rts_unwrap(store.open_topic_segment(key))
        next_open.first_transcript_id.should eq(anchor + 1)
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
