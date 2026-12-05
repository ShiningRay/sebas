require "spec"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/sessions/compaction/compactor"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def topic_lifecycle_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-topic-lifecycle-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

# 断言非 nil 并收窄类型：`x.should_not be_nil` 返回 self，静态类型仍含 Nil，取字段需再收窄
def topic_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def topic_lifecycle_status(lifecycle : ::Sebas::Sessions::Lifecycle::Store, key : String) : String
  lifecycle.get(key).as(::Sebas::Sessions::Lifecycle::SessionRow).status
end

# 计数压缩桩：只记调用次数——验证「段已全部 sealed 时归档不重复压缩」；
# on_compact 在压缩进行中被调用，用于注入并发事件（归档竞态用例）
class TopicSealCountingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  property on_compact : Proc(Nil)? = nil

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @on_compact.try(&.call)
    ::Sebas::Sessions::Compaction::CompactionResult.new("summary of #{transcript.size} entries", 10, transcript.size)
  end
end

module Sebas
  describe "会话生命周期 × 话题段（M4x-TopicSeg-WP1 #539，契约 topic-segment-compaction.md §4）" do
    it "touch 开段：首次 touch 建首段，重复 touch 沿用同一 open 段" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:open@example.com"
        lifecycle.touch(key, "main", "user")
        first = topic_unwrap(store.open_topic_segment(key))
        first.seq.should eq(1)
        first.status.should eq("open")
        first.first_transcript_id.should eq(1)
        topic_lifecycle_status(lifecycle, key).should eq("active")

        store.append_transcript(key, "user", "hello")
        lifecycle.touch(key, "main", "user")
        store.open_topic_segment(key).try(&.segment_id).should eq(first.segment_id)
        lifecycle.list.size.should eq(1)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "dormant → active：mark_dormant 后新消息 touch 翻回 active（废止不可逆口径）" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:wake@example.com"
        lifecycle.touch(key, "main", "user")
        lifecycle.mark_dormant(older_than_days: 0).should eq([key])
        topic_lifecycle_status(lifecycle, key).should eq("dormant")

        lifecycle.touch(key, "main", "user")
        topic_lifecycle_status(lifecycle, key).should eq("active")
        # 唤醒不另起段：mark_dormant 未封口，仍是原来的 open 段
        store.open_topic_segment(key).try(&.seq).should eq(1)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "封口置 dormant，再唤醒开新段且首尾相接（first = 上段尾 + 1）" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:seal@example.com"
        lifecycle.touch(key, "main", "user")
        3.times { |i| store.append_transcript(key, "user", "line #{i}") }
        anchor = topic_unwrap(store.last_transcript_id(key))

        outcome = topic_unwrap(lifecycle.seal_segment(key, anchor,
          ::Sebas::Platform::Store::TopicSegmentSummary.new("三行对话", 5, "闲聊")))
        outcome.sealed.status.should eq("sealed")
        outcome.sealed.last_transcript_id.should eq(anchor)
        outcome.sealed.summary_text.should eq("三行对话")
        outcome.next_open.should be_nil
        store.open_topic_segment(key).should be_nil
        topic_lifecycle_status(lifecycle, key).should eq("dormant")

        lifecycle.touch(key, "main", "user")
        topic_lifecycle_status(lifecycle, key).should eq("active")
        next_open = topic_unwrap(store.open_topic_segment(key))
        next_open.seq.should eq(2)
        next_open.first_transcript_id.should eq(anchor + 1)
        store.sealed_topic_segments(key, 3).map(&.seq).should eq([1])
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "封口期间来新消息：锚点后的原文由下一段承接，会话保持 active（§10 封口原子性）" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:race@example.com"
        lifecycle.touch(key, "main", "user")
        %w[before-1 before-2].each { |text| store.append_transcript(key, "user", text) }
        anchor = topic_unwrap(store.last_transcript_id(key))
        store.append_transcript(key, "user", "arrived during compaction")

        outcome = topic_unwrap(lifecycle.seal_segment(key, anchor))
        topic_unwrap(outcome.next_open).first_transcript_id.should eq(anchor + 1)
        topic_lifecycle_status(lifecycle, key).should eq("active")
        # 新段只含锚点之后的那条
        new_rows = store.transcripts(key).select { |row| row.id > anchor }
        new_rows.map(&.content).should eq(["arrived during compaction"])
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "分身跳过（§4.3）：fork_child 不建段，封口返回 nil" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:parent:internal:fork:f1"
        lifecycle.touch(key, "main", "fork_child", "fork-1")
        store.open_topic_segment(key).should be_nil
        lifecycle.seal_segment(key, 0).should be_nil
        lifecycle.seal_segment(key, 0, ::Sebas::Platform::Store::TopicSegmentSummary.new("x")).should be_nil
        topic_lifecycle_status(lifecycle, key).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "archived 只读：归档把 open 段封口（不带摘要），归档后 touch 不开段、不回 active" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:archived@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "to be archived")
        anchor = topic_unwrap(store.last_transcript_id(key))

        lifecycle.archive(key).should be_true
        sealed = store.sealed_topic_segments(key, 1)
        sealed.size.should eq(1)
        sealed.first.last_transcript_id.should eq(anchor)
        sealed.first.summary_text.should be_nil
        store.open_topic_segment(key).should be_nil

        # 写路径调用方本应先拦；即便 touch 直达也不为只读会话开段
        lifecycle.touch(key, "main", "user")
        topic_lifecycle_status(lifecycle, key).should eq("archived")
        store.open_topic_segment(key).should be_nil
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "归档：有 open 段时归档压缩照常触发一次，compaction 转写落在段范围之外" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        compactor = TopicSealCountingCompactor.new
        lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
        lifecycle.session_compactor = compactor
        key = "agent:main:acc:email:compact@example.com"
        lifecycle.touch(key, "main", "user")
        %w[first second].each { |text| store.append_transcript(key, "user", text) }
        anchor = topic_unwrap(store.last_transcript_id(key))

        lifecycle.archive(key).should be_true
        compactor.calls.should eq(1)
        sealed = store.sealed_topic_segments(key, 1).first
        sealed.last_transcript_id.should eq(anchor)
        # role=compaction 转写只在归档路径写（会话此后只读），且不进任何段
        compaction_rows = store.transcripts(key).select(&.role.==("compaction"))
        compaction_rows.size.should eq(1)
        compaction_rows.first.id.should be > anchor
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "归档期间来新消息：压缩中 touch 开的下一段随归档一并封口，归档会话不留 open 段" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        key = "agent:main:acc:email:archive-race@example.com"
        compactor = TopicSealCountingCompactor.new
        # 归档压缩进行中来了新消息：原文落库 + admission touch（经唤醒开下一段）
        compactor.on_compact = -> do
          store.append_transcript(key, "user", "arrived during archive compaction")
          lifecycle.touch(key, "main", "user")
        end
        lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
        lifecycle.session_compactor = compactor
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "before archive")
        anchor = topic_unwrap(store.last_transcript_id(key))

        lifecycle.archive(key).should be_true
        compactor.calls.should eq(1)
        topic_lifecycle_status(lifecycle, key).should eq("archived")
        store.open_topic_segment(key).should be_nil
        # 归档前封口的第一段不动；压缩期间新消息开的第二段首尾相接，随归档封口（不带摘要）
        sealed = store.sealed_topic_segments(key, 5)
        sealed.map(&.seq).should eq([2, 1])
        sealed.last.last_transcript_id.should eq(anchor)
        second = sealed.first
        second.status.should eq("sealed")
        second.first_transcript_id.should eq(anchor + 1)
        second.summary_text.should be_nil
        late = store.transcripts(key).select(&.content.==("arrived during archive compaction"))
        late.size.should eq(1)
        late.first.id.should be >= second.first_transcript_id
        late.first.id.should be <= second.last_transcript_id
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "归档：段已全部 sealed 时不重复压缩（不调 compactor、不再落 compaction 转写）" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        compactor = TopicSealCountingCompactor.new
        lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
        lifecycle.session_compactor = compactor
        key = "agent:main:acc:email:already@example.com"
        lifecycle.touch(key, "main", "user")
        %w[first second].each { |text| store.append_transcript(key, "user", text) }
        # 封口作业（WP2）先行封口：摘要已落段
        lifecycle.seal_segment(key, topic_unwrap(store.last_transcript_id(key)),
          ::Sebas::Platform::Store::TopicSegmentSummary.new("摘要已落段"))
        before = store.transcripts(key)

        lifecycle.archive(key).should be_true
        compactor.calls.should eq(0)
        store.transcripts(key).map(&.id).should eq(before.map(&.id))
        store.transcripts(key).any?(&.role.==("compaction")).should be_false
        topic_lifecycle_status(lifecycle, key).should eq("archived")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "归档：存储层封口失败时拒绝归档（fail-closed），会话保持原状、不留半截状态" do
      store, lifecycle, dir = topic_lifecycle_env
      begin
        compactor = TopicSealCountingCompactor.new
        lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
        lifecycle.session_compactor = compactor
        key = "agent:main:acc:email:archive-refused@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "content")
        open = topic_unwrap(store.open_topic_segment(key))
        # 制造存储层失败：段首挪到转写尾够不到的位置（锚点校验抛 StoreError）
        store.db.exec("UPDATE session_topic_segments SET first_transcript_id = ? WHERE segment_id = ?",
          1_000_000, open.segment_id)

        lifecycle.archive(key).should be_false
        topic_lifecycle_status(lifecycle, key).should eq("active")
        store.open_topic_segment(key).try(&.segment_id).should eq(open.segment_id)
        store.sealed_topic_segments(key, 5).should be_empty
        # 压缩（observe 隔离）照常先执行；拒绝只发生在最终事务
        compactor.calls.should eq(1)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
