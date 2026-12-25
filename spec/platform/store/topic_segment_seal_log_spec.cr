require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"

# M12.8-WP1 #1160：Store#seal_topic_segment 成功分支统一 info 日志（E1）。
def seal_log_env : {::Sebas::Platform::Store::Store, Path}
  dir = Path[Dir.tempdir, "sebas-seal-log-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  {store, dir}
end

def seal_log_insert_session(store : ::Sebas::Platform::Store::Store, key : String) : Nil
  now = ::Time.utc.to_rfc3339(fraction_digits: 9)
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', 'user', NULL, 'active', ?, ?)", key, now, now)
end

def seal_log_capture(&block : ->)
  backend = ::Log::MemoryBackend.new
  ::Log.builder.bind("sebas.platform.store.topic_segment", :info, backend)
  begin
    block.call
  ensure
    ::Log.builder.unbind("sebas.platform.store.topic_segment", :info, backend)
  end
  backend.entries.dup
end

def seal_log_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

module Sebas
  module Platform
    module Store
      describe "话题段封口统一日志（M12.8-WP1 #1160 E1）" do
        it "成功分支打一条 info：含字段闭集与可选 summary_tokens/event_id，不写摘要正文" do
          store, dir = seal_log_env
          begin
            key = "agent:main:acc:email:seal-log@example.com"
            seal_log_insert_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            store.append_transcript(key, "user", "first line")
            store.append_transcript(key, "assistant", "second line")
            anchor = seal_log_unwrap(store.last_transcript_id(key))

            outcome = nil
            entries = seal_log_capture do
              outcome = store.seal_topic_segment(key, anchor,
                TopicSegmentSummary.new("SENSITIVE_SUMMARY_BODY_MARKER", 17),
                source: "idle", event_id: "evt-seal-log-1")
            end
            sealed = seal_log_unwrap(outcome).sealed
            entries.size.should eq(1)
            entry = entries.first
            entry.severity.should eq(::Log::Severity::Info)
            msg = entry.message
            msg.should contain("session_key=#{key}")
            msg.should contain("segment_id=#{sealed.segment_id}")
            msg.should contain("seq=1")
            msg.should contain("anchor=#{anchor}")
            msg.should contain("summary_tokens=17")
            msg.should contain("sealed_at=#{sealed.sealed_at}")
            msg.should contain("source=idle")
            msg.should contain("event_id=evt-seal-log-1")
            msg.should_not contain("SENSITIVE_SUMMARY_BODY_MARKER")
            msg.should_not contain("first line")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "无摘要/无上下文时省略 summary_tokens 与 event_id，source 缺省 unknown" do
          store, dir = seal_log_env
          begin
            key = "agent:main:acc:email:seal-log-default@example.com"
            seal_log_insert_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            entries = seal_log_capture do
              store.seal_topic_segment(key, 0_i64)
            end
            entries.size.should eq(1)
            msg = entries.first.message
            msg.should contain("session_key=#{key}")
            msg.should contain("anchor=0")
            msg.should contain("source=unknown")
            msg.should_not contain("summary_tokens=")
            msg.should_not contain("event_id=")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "无 open 段返回 nil 与锚点越界抛错时不误报成功日志" do
          store, dir = seal_log_env
          begin
            key = "agent:main:acc:email:seal-log-fail@example.com"
            seal_log_insert_session(store, key)

            entries = seal_log_capture do
              store.seal_topic_segment(key, 0_i64).should be_nil
            end
            entries.should be_empty

            store.ensure_open_topic_segment(key).should_not be_nil
            store.append_transcript(key, "user", "one line")
            entries = seal_log_capture do
              expect_raises(StoreError, /晚于转写尾/) do
                store.seal_topic_segment(key, 99_i64, source: "idle", event_id: "evt-bad")
              end
            end
            entries.should be_empty
            store.open_topic_segment(key).should_not be_nil
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end
      end
    end
  end
end
