require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"

# slack_events 幂等与恢复（M8.1-WP5 #141）：迁移 v18 建表、event_id 主键去重、
# pending 扫描只返回未投递行、dispatched 标记幂等。
module Sebas
  describe "Platform::Store slack_events" do
    it "迁移 v18 建表并支持落库/扫描/置位" do
      dir = File.join(Dir.tempdir, "sebas-slack-store-#{Random::Secure.hex(4)}")
      Dir.mkdir_p(dir)
      store = Platform::Store::Store.new(File.join(dir, "gateway.db"))
      begin
        store.persist_slack_event("Ev1", "acc", "T1", "C1", "1.0", "U1", "hello", "{}").should be_true
        # 主键冲突 → 不覆盖、返回 false（幂等）
        store.persist_slack_event("Ev1", "acc", "T1", "C1", "1.0", "U1", "hello", "{}").should be_false
        store.slack_event_dispatched?("Ev1").should be_false
        pending = store.pending_slack_events(account_id: "acc")
        pending.size.should eq(1)
        pending.first.channel.should eq("C1")
        store.mark_slack_event_dispatched("Ev1")
        store.slack_event_dispatched?("Ev1").should be_true
        store.pending_slack_events(account_id: "acc").should be_empty
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
