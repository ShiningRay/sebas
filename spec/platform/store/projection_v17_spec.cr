require "spec"
require "db"
require "file_utils"
require "../../../src/platform/store/store"

# v17 迁移用例（#647）：真机 412/404/delete 的结局原本落不进成员 result 的
# CHECK 白名单，被写端口的宽 rescue 掩成 unknown。这里验证「老库升级后行不丢、
# 新结局能落库」——只碰投影两表，其余表由迁移器按 user_version 跳过。
PROJECTION_V17_DIR = Path[Dir.tempdir, "sebas-projection-v17-spec"]

def projection_v16_database(name : String) : String
  FileUtils.rm_rf(PROJECTION_V17_DIR)
  Dir.mkdir_p(PROJECTION_V17_DIR)
  path = PROJECTION_V17_DIR / "#{name}.db"
  db = DB.open("sqlite3:#{path}")
  # 真实 v16 老库走过全量迁移链，occurrences（v3）已存在——合成库须补齐 wake
  # 两表，否则后续版本（如 M10-WP2 的 v19 重建 occurrences）在 Store 打开时
  # 找不到表。只建到 v16 形态，v17+ 仍由迁移器按 user_version 前推。
  (::Sebas::Platform::Store::WAKE_SCHEMA_V3 +
    ::Sebas::Platform::Store::PROJECTION_SCHEMA_V15 +
    ::Sebas::Platform::Store::PROJECTION_SCHEMA_V16).each do |sql|
    db.exec(sql)
  end
  db.exec(
    "INSERT INTO projection_batches (batch_id, provider, account_id, collection_id, source_type, " \
    "source_id, decided_at, approved_by, status, created_at, updated_at) VALUES " \
    "('batch-old', 'caldav', 'acct-1', 'sebas-calendar', 'commitment', 'cmt-1', " \
    "'2026-12-07T00:00:00Z', 'operator', 'committed', '2026-12-07T00:00:00Z', '2026-12-07T00:00:00Z')"
  )
  db.exec(
    "INSERT INTO projection_members (member_id, batch_id, member_index, operation, subject_type, " \
    "subject_id, idempotency_key, payload_digest, payload, remote_ref, remote_etag, attempt, result, " \
    "created_at, updated_at) VALUES " \
    "('member-old', 'batch-old', 0, 'create', 'work_session', 'ws-old', 'key-old', 'digest-old', " \
    "'{}', 'remote-ws-old', 'etag-old', 1, 'created', '2026-12-07T00:00:00Z', '2026-12-07T00:00:00Z')"
  )
  db.exec("PRAGMA user_version = 16")
  db.close
  path.to_s
end

describe "投影成员 v17 迁移（#647）" do
  it "老库升级后行仍在，且同步态保留默认值" do
    store = ::Sebas::Platform::Store::Store.new(projection_v16_database("upgrade"))

    batch = store.projection_batch("batch-old") || raise "老批次行丢失"
    batch.status.should eq "committed"

    members = store.projection_members("batch-old")
    members.size.should eq 1
    members[0].member_id.should eq "member-old"
    members[0].result.should eq "created"
    members[0].sync_state.should eq "current"
    members[0].remote_etag.should eq "etag-old"
    store.close
  end

  it "升级后能落 conflicted/absent/deleted 三种结局" do
    store = ::Sebas::Platform::Store::Store.new(projection_v16_database("outcomes"))

    store.update_projection_member_result!("member-old", "conflicted", "remote-ws-old", "etag-new", "conflicted")
    store.projection_members("batch-old")[0].result.should eq "conflicted"

    store.update_projection_member_result!("member-old", "absent", nil, nil, "absent")
    store.projection_members("batch-old")[0].error_code.should eq "absent"

    store.update_projection_member_result!("member-old", "deleted", "remote-ws-old", nil, nil)
    members = store.projection_members("batch-old")
    members[0].result.should eq "deleted"
    members[0].error_code.should be_nil
    store.close
  end

  it "旧白名单之外的值仍被拒绝" do
    store = ::Sebas::Platform::Store::Store.new(projection_v16_database("reject"))
    expect_raises(Exception) do
      store.update_projection_member_result!("member-old", "not-a-result", nil, nil, nil)
    end
    store.close
  end
end
