require "spec"
require "file_utils"
require "db"
require "sqlite3"
require "../../../src/platform/store/store"
require "../../../src/sessions/lifecycle/lifecycle"

module Sebas
  module Platform
    module Store
      describe "sessions.conversation_type 迁移 v22（M11-WP3 #929）" do
        it "存量库前推 v22：旧 sessions 行 conversation_type 投影 unknown，不推断不回填" do
          dir = Path[Dir.tempdir, "sebas-conversation-type-spec", Random::Secure.hex(4)]
          FileUtils.mkdir_p(dir)
          path = dir / "sebas.db"
          db = ::DB.open("sqlite3:#{path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1")
          begin
            SchemaMigrator.migrate(db, MIGRATIONS[0, 21])
            SchemaMigrator.current_version(db).should eq(21)
            key = "agent:main:work:lark:ou_legacy_sender"
            db.exec(
              "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
              "VALUES (?, 'main', 'user', 'active', '2026-12-19T00:00:00Z', '2026-12-19T00:00:00Z')", key)
            SchemaMigrator.migrate(db).should eq([22, 23, 24, 25, 26])
            SchemaMigrator.current_version(db).should eq(26)
            db.scalar("SELECT conversation_type FROM sessions WHERE session_key = ?", key).should eq("unknown")
          ensure
            db.close
          end

          store = Store.new(path)
          begin
            store.session_query_row("agent:main:work:lark:ou_legacy_sender").try(&.conversation_type).should eq("unknown")
            # 新会话首次 touch 显式落值；后续 touch 不覆盖。
            lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store)
            fresh = "agent:main:work:lark:oc_new"
            lifecycle.touch(fresh, "main", "user", nil, "group")
            store.session_query_row(fresh).try(&.conversation_type).should eq("group")
            lifecycle.touch(fresh, "main", "user", nil, "p2p")
            store.session_query_row(fresh).try(&.conversation_type).should eq("group")
          ensure
            store.close
          end
        end
      end
    end
  end
end
