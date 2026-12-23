require "spec"
require "file_utils"
require "../../src/sebas"

def sessions_source_env
  dir = Path[Dir.tempdir, "sebas-sessions-source-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store)
  {store, lifecycle, dir}
end

def sessions_source_list(store : ::Sebas::Platform::Store::Store) : Hash(String, JSON::Any)
  result = ::Sebas::Admin::Service::Sessions.list(store, {} of String => JSON::Any)
  result.status.should eq(200)
  result.payload || raise "sessions.list has no payload"
end

def sessions_source_entry(payload : Hash(String, JSON::Any), key : String) : JSON::Any
  entries = payload["entries"].as_a
  entries.find { |entry| entry["session_key"].as_s == key } ||
    raise "session #{key} not in sessions.list payload"
end

module Sebas
  describe "sessions.list 来源与最近消息投影（M11-WP3 #929）" do
    it "E11 外部会话 source 字段完整，非外部会话 source/last_message 为 null" do
      store, lifecycle, _dir = sessions_source_env
      begin
        key = "agent:main:work:lark:oc_project_group"
        lifecycle.touch(key, "main", "user", nil, "group")
        store.append_transcript(key, "user", "文件已上传",
          ::Sebas::Platform::Bus::MessageSource.new("lark", "work", "oc_project_group", "group",
            "ou_alice", "th-1"))
        fork_key = "agent:main:internal:fork:fork:abc:1"
        lifecycle.touch(fork_key, "main", "fork_child", "fork:abc")
        hook_key = "agent:main:hooks:webhook:deploy"
        lifecycle.touch(hook_key, "main", "user")
        tui_key = "agent:main:local:tui:peer-1"
        lifecycle.touch(tui_key, "main", "user", nil, "local")

        payload = sessions_source_list(store)
        entry = sessions_source_entry(payload, key)
        source = entry["source"]
        source["channel_type"].as_s.should eq("lark")
        source["account_id"].as_s.should eq("work")
        source["account_name"].as_s.should eq("work")
        source["conversation_type"].as_s.should eq("group")
        source["conversation_id"].as_s.should eq("oc_project_group")
        source["thread_id"].as_s.should eq("th-1")
        source["title"].raw.should be_nil
        last = entry["last_message"]
        last["preview"].as_s.should eq("文件已上传")
        last["sender_id"].as_s.should eq("ou_alice")
        last["at"].as_s.should_not be_empty

        [fork_key, hook_key].each do |internal_key|
          internal = sessions_source_entry(payload, internal_key)
          internal.as_h.has_key?("source").should be_true
          internal["source"].raw.should be_nil
          internal["last_message"].raw.should be_nil
        end

        tui = sessions_source_entry(payload, tui_key)
        tui["source"]["channel_type"].as_s.should eq("tui")
        tui["source"]["account_id"].as_s.should eq("local")
        tui["source"]["conversation_type"].as_s.should eq("local")
        tui["source"]["conversation_id"].as_s.should eq("peer-1")
      ensure
        store.close
      end
    end

    it "E15 历史行投影 unknown；显式 NULL 行按 peer 形态分类器回退" do
      store, _lifecycle, _dir = sessions_source_env
      begin
        legacy = "agent:main:work:lark:ou_legacy_sender"
        # 迁移 v22 前写入的 sessions 行没有 conversation_type：默认 'unknown'。
        store.db.exec(
          "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
          "VALUES (?, 'main', 'user', 'active', '2026-12-19T00:00:00Z', '2026-12-19T00:00:00Z')", legacy)
        # 只有转录、没有 sessions 行的历史会话也投影 unknown。
        transcript_only = "agent:main:work:lark:ou_only_transcript"
        store.append_transcript(transcript_only, "user", "old")
        # 显式 NULL（新行未带对话目标事实）才回退分类器。
        slack_group = "agent:main:acct:slack:C123"
        store.db.exec(
          "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at, conversation_type) " \
          "VALUES (?, 'main', 'user', 'active', '2026-12-19T00:00:00Z', '2026-12-19T00:00:00Z', NULL)", slack_group)

        payload = sessions_source_list(store)
        sessions_source_entry(payload, legacy)["source"]["conversation_type"].as_s.should eq("unknown")
        sessions_source_entry(payload, transcript_only)["source"]["conversation_type"].as_s.should eq("unknown")
        sessions_source_entry(payload, slack_group)["source"]["conversation_type"].as_s.should eq("group")
      ensure
        store.close
      end
    end

    it "last_message 预览截断到 120 字符；无转录会话为 null" do
      store, lifecycle, _dir = sessions_source_env
      begin
        key = "agent:main:acc:email:alice@example.com"
        lifecycle.touch(key, "main", "user", nil, "p2p")
        long = "x" * 130
        store.append_transcript(key, "user", long)
        empty_key = "agent:main:acc:email:bob@example.com"
        lifecycle.touch(empty_key, "main", "user", nil, "p2p")

        payload = sessions_source_list(store)
        last = sessions_source_entry(payload, key)["last_message"]
        last["preview"].as_s.size.should eq(120)
        last["preview"].as_s.should eq(long[0, 120])
        last["sender_id"].raw.should be_nil
        sessions_source_entry(payload, empty_key)["last_message"].raw.should be_nil
      ensure
        store.close
      end
    end

    it "会话级 conversation_type 只在首次 touch 写入，后续更新不覆盖" do
      store, lifecycle, _dir = sessions_source_env
      begin
        key = "agent:main:work:lark:oc_persisted"
        lifecycle.touch(key, "main", "user", nil, "group")
        store.session_query_row(key).try(&.conversation_type).should eq("group")
        lifecycle.touch(key, "main", "user", nil, "p2p")
        store.session_query_row(key).try(&.conversation_type).should eq("group")
        internal = "agent:main:internal:subagent:sub-1"
        lifecycle.touch(internal, "main", "subagent")
        store.session_query_row(internal).try(&.conversation_type).should be_nil
      ensure
        store.close
      end
    end

    it "首次 touch 未显式传形态时取最近一次入站 ConversationTarget，无入站事件回退分类器" do
      store, lifecycle, _dir = sessions_source_env
      begin
        # WeCom AIBot 群聊：peer 无固定前缀，分类器无法判定，必须取入站事件里的
        # ConversationTarget（source.conversation_type=group）。
        key = "agent:main:acct:wecom:chatid-1"
        event = ::Sebas::Platform::Bus::InboundMessage.new(
          "evt-1", "wecom", "acct", "chatid-1", "hi",
          source: ::Sebas::Platform::Bus::SourceContext.new(conversation_type: "group", sender_id: "u1"))
        store.db.exec(
          "INSERT INTO session_inputs (event_id, session_key, source, sender, received_seq, received_at, payload, policy_snapshot, status) " \
          "VALUES ('evt-1', ?, 'wecom', 'chatid-1', 1, '2026-12-19T00:00:00Z', ?, '{}', 'batched')",
          key, event.to_json)
        lifecycle.touch(key, "main", "user")
        store.session_query_row(key).try(&.conversation_type).should eq("group")

        # 无入站事件（sessions.ensure 预登记 / 测试直调）回退 peer 形态分类器。
        lark = "agent:main:work:lark:oc_classified"
        lifecycle.touch(lark, "main", "user")
        store.session_query_row(lark).try(&.conversation_type).should eq("group")
      ensure
        store.close
      end
    end
  end

  describe "sessions.read sender 投影（M11-WP3 #929）" do
    it "E12 行带来源时投影 sender {id, display_name}；无来源行保持旧形状" do
      store, _lifecycle, dir = sessions_source_env
      begin
        key = "agent:main:work:lark:oc_group"
        store.append_transcript(key, "user", "hello",
          ::Sebas::Platform::Bus::MessageSource.new("lark", "work", "oc_group", "group", "ou_9"))
        store.append_transcript(key, "agent", "reply")

        result = ::Sebas::Admin::Service::Sessions.read(store, dir,
          {"session_key" => JSON::Any.new(key)})
        result.status.should eq(200)
        entries = (result.payload || raise "no read payload")["entries"].as_a
        first = JSON.parse(entries[0].as_s)
        first["source"]["sender_id"].as_s.should eq("ou_9")
        first["sender"]["id"].as_s.should eq("ou_9")
        first["sender"]["display_name"].raw.should be_nil
        second = JSON.parse(entries[1].as_s)
        second.as_h.has_key?("sender").should be_false
        second.as_h.has_key?("source").should be_false
      ensure
        store.close
      end
    end

    it "归档回放同口径：带来源的归档条目补 sender，旧键名 sender 读兼容" do
      dir = Path[Dir.tempdir, "sebas-sessions-source-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      archive = dir / "archived.json"
      File.write(archive, <<-JSON)
        [
          {"created_at": "2026-12-19T00:00:00Z", "role": "user", "content": "from lark",
           "source": {"channel": "lark", "account": "work", "peer": "oc_1", "conversation_type": "group", "sender_id": "ou_9"}},
          {"created_at": "2026-12-19T00:00:01Z", "role": "user", "content": "legacy",
           "source": {"channel": "lark", "account": "work", "peer": "ou_1", "chat_type": "group", "sender": "u-old"}},
          {"created_at": "2026-12-19T00:00:02Z", "role": "agent", "content": "reply"}
        ]
        JSON
      entries = ::Sebas::Admin::IPC::SessionArchive.replay(archive.to_s, dir)
      first = JSON.parse(entries[0].as_s)
      first["sender"]["id"].as_s.should eq("ou_9")
      first["sender"]["display_name"].raw.should be_nil
      second = JSON.parse(entries[1].as_s)
      second["sender"]["id"].as_s.should eq("u-old")
      third = JSON.parse(entries[2].as_s)
      third.as_h.has_key?("sender").should be_false
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  end
end
