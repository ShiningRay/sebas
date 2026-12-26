require "spec"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/platform/store/session_query_store"
require "../../../src/sessions/lifecycle/lifecycle"

module Sebas
  describe "SessionKey notice 词表与会话隔离（M12.6-WP2 #1066 E5）" do
    it "kind_for / source_parts / sessions 查询按 kind=notice 识别并区分主会话与协作会话" do
      key = "agent:work:internal:notice:system"
      Platform::Store::SessionKey.kind_for(key).should eq("notice")
      Platform::Store::SessionKey.source_parts(key).should be_nil
      Platform::Store::SessionKey.kind_for("agent:work:internal:collaboration:main").should eq("collaboration")
      Platform::Store::SessionKey.kind_for("agent:work:test-acc:email:peer@example.com").should eq("user")

      dir = Path[Dir.tempdir, "sebas-notice-kind-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = Sessions::Lifecycle::Store.new(store, dir)
      begin
        lifecycle.touch(key, "work", "notice")
        lifecycle.touch("agent:work:internal:collaboration:main", "work", "collaboration")
        lifecycle.touch("agent:work:test-acc:email:peer@example.com", "work", "user")
        lifecycle.get(key).try(&.kind).should eq("notice")
        store.session_query_rows(kinds: %w[notice]).map(&.session_key).should eq([key])
        store.session_query_rows(excluded_kinds: %w[notice]).map(&.session_key).should_not contain(key)
        store.session_query_rows(kinds: %w[collaboration]).map(&.session_key).should eq(
          ["agent:work:internal:collaboration:main"]
        )
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
