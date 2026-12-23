require "spec"
require "file_utils"
require "../../src/sebas"

def name_lookup_env
  dir = Path[Dir.tempdir, "sebas-name-lookup-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  {store, dir}
end

def name_lookup_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
    agents:
      main:
        model: fake/chat
    channels:
      lark:
        accounts:
          - id: feishu-main
            platform: feishu.cn
            receive: ws-longconn
            display_name: 工作飞书
            credentials: { app_id: cli_spec, app_secret: super-secret-token }
    YAML
end

module Sebas
  describe "平台名称查询与 memo 缓存（M11-WP4 #930，E13）" do
    it "TTL 内命中缓存直接返回名称，不触发平台查询" do
      store, _dir = name_lookup_env
      begin
        now = ::Time.utc(2026, 12, 24, 0, 0, 0)
        ::Sebas::Channels::NameLookup.clock = -> { now }
        calls = 0
        ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, _i : String) do
          calls += 1
          "新名称"
        end
        key = "name:v1:lark:feishu-main:conversation:oc_1"
        store.memo_replace(key, {name: "项目群", fetched_at: now.to_rfc3339}.to_json)
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should eq("项目群")
        calls.should eq(0)
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        store.close
      end
    end

    it "未命中返回 nil 并后台刷新；完成后命中，缓存只含名称与取回时刻" do
      store, _dir = name_lookup_env
      begin
        started = Channel(String).new(1)
        release = Channel(Nil).new(1)
        ::Sebas::Channels::NameLookup.fetcher = ->(c : String, a : String, k : String, i : String) do
          started.send("#{c}:#{a}:#{k}:#{i}")
          release.receive
          "项目群"
        end
        result = ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
        result.should be_nil
        started.receive.should eq("lark:feishu-main:conversation:oc_1")
        store.memo_get("name:v1:lark:feishu-main:conversation:oc_1").should be_nil
        release.send(nil)
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should eq("项目群")
        cached = store.memo_get("name:v1:lark:feishu-main:conversation:oc_1") || raise "no cache entry"
        parsed = JSON.parse(cached)
        parsed.as_h.keys.sort!.should eq(["fetched_at", "name"])
        parsed["name"].as_s.should eq("项目群")
        cached.should_not contain("super-secret-token")
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        store.close
      end
    end

    it "过期回退 nil 并刷新；失败后 10 分钟退避，期间不重复查询" do
      store, _dir = name_lookup_env
      begin
        clock = [::Time.utc(2026, 12, 24, 0, 0, 0)]
        ::Sebas::Channels::NameLookup.clock = -> { clock[0] }
        calls = 0
        failing = [false]
        ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, _i : String) do
          calls += 1
          raise "lookup failed" if failing[0]
          "新名称"
        end
        key = "name:v1:lark:feishu-main:conversation:oc_1"
        store.memo_replace(key, {name: "旧名称", fetched_at: (clock[0] - 25.hours).to_rfc3339}.to_json)
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        calls.should eq(1)
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should eq("新名称")

        # 再次过期后查询失败：进入 10 分钟退避。
        failing[0] = true
        clock[0] = clock[0] + 25.hours
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        calls.should eq(2)
        clock[0] = clock[0] + 5.minutes
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        calls.should eq(2)
        clock[0] = clock[0] + 6.minutes
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        calls.should eq(3)
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        store.close
      end
    end

    it "同键并发刷新合并为一次平台查询" do
      store, _dir = name_lookup_env
      begin
        started = Channel(Nil).new(1)
        release = Channel(Nil).new(1)
        calls = 0
        ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, _i : String) do
          calls += 1
          started.send(nil)
          release.receive
          "合并名称"
        end
        3.times do
          ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
            .should be_nil
        end
        started.receive
        calls.should eq(1)
        release.send(nil)
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "conversation", "oc_1")
          .should eq("合并名称")
        calls.should eq(1)
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        store.close
      end
    end

    it "平台查询异常只写退避标记、不写名称缓存，也不泄露异常里的凭据文本" do
      store, _dir = name_lookup_env
      begin
        ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, _i : String) do
          raise "super-secret-token"
        end
        ::Sebas::Channels::NameLookup.name_for(store, "lark", "feishu-main", "user", "ou_1").should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        store.memo_get("name:v1:lark:feishu-main:user:ou_1").should be_nil
        failed = store.memo_get("name-fail:v1:lark:feishu-main:user:ou_1")
        failed.should_not be_nil
        failed.to_s.should_not contain("super-secret-token")
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        store.close
      end
    end

    it "账号展示名取 display_name，未配置回退 account_id" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        ::Sebas::Platform::Config::CURRENT.set(name_lookup_config)
        ::Sebas::Channels::NameLookup.account_name("lark", "feishu-main").should eq("工作飞书")
        ::Sebas::Channels::NameLookup.account_name("lark", "ghost").should eq("ghost")
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end
  end

  describe "sessions.list / sessions.read 名称投影接入（M11-WP4 #930）" do
    it "E13 读请求不阻塞；刷新完成后 title 与 sender.display_name 命中缓存" do
      store, _dir = name_lookup_env
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        ::Sebas::Platform::Config::CURRENT.set(name_lookup_config)
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store)
        key = "agent:main:feishu-main:lark:oc_group"
        lifecycle.touch(key, "main", "user", nil, "group")
        store.append_transcript(key, "user", "hi",
          ::Sebas::Platform::Bus::MessageSource.new("lark", "feishu-main", "oc_group", "group", "ou_alice"))

        started = Channel(Nil).new(1)
        release = Channel(Nil).new(1)
        ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, _i : String) do
          started.send(nil)
          release.receive
          "项目群"
        end
        payload = ::Sebas::Admin::Service::Sessions.list(store, {} of String => JSON::Any).payload || raise "no list payload"
        entry = payload["entries"].as_a.first
        entry["source"]["account_name"].as_s.should eq("工作飞书")
        entry["source"]["title"].raw.should be_nil
        started.receive
        release.send(nil)
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        payload2 = ::Sebas::Admin::Service::Sessions.list(store, {} of String => JSON::Any).payload || raise "no list payload"
        payload2["entries"].as_a.first["source"]["title"].as_s.should eq("项目群")

        ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, _i : String) { "爱丽丝" }
        first_read = ::Sebas::Admin::Service::Sessions.read(store, _dir, {"session_key" => JSON::Any.new(key)})
        first_entry = JSON.parse((first_read.payload || raise "no read payload")["entries"].as_a.first.as_s)
        first_entry["sender"]["display_name"].raw.should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        second_read = ::Sebas::Admin::Service::Sessions.read(store, _dir, {"session_key" => JSON::Any.new(key)})
        second_entry = JSON.parse((second_read.payload || raise "no read payload")["entries"].as_a.first.as_s)
        second_entry["sender"]["display_name"].as_s.should eq("爱丽丝")
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        ::Sebas::Platform::Config::CURRENT.set(previous)
        store.close
      end
    end

    it "归档回放的 sender.display_name 同样走名称缓存，条目保持 JSON 字符串形状" do
      store, dir = name_lookup_env
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        ::Sebas::Platform::Config::CURRENT.set(name_lookup_config)
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
        key = "agent:main:feishu-main:lark:oc_group"
        lifecycle.touch(key, "main", "user", nil, "group")
        store.append_transcript(key, "user", "hi",
          ::Sebas::Platform::Bus::MessageSource.new("lark", "feishu-main", "oc_group", "group", "ou_alice"))
        store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", key)
        lifecycle.gc_archived((dir / "archived").to_s, true).should eq(1)
        store.memo_replace("name:v1:lark:feishu-main:user:ou_alice",
          {name: "爱丽丝", fetched_at: ::Time.utc.to_rfc3339}.to_json)
        result = ::Sebas::Admin::Service::Sessions.read(store, dir, {"session_key" => JSON::Any.new(key)})
        entries = (result.payload || raise "no read payload")["entries"].as_a
        entries.first.as_s.should start_with("{")
        entry = JSON.parse(entries.first.as_s)
        entry["sender"]["display_name"].as_s.should eq("爱丽丝")
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
        store.close
      end
    end
  end
end
