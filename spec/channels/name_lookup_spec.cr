require "spec"
require "file_utils"
require "http/server"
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

    it "queryable?：仅支持且凭据齐备的账号才触发查询；weixin / aibot / 缺凭据为 false" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(<<-YAML))
          agents:
            main:
              model: fake/chat
          channels:
            lark:
              accounts:
                - id: feishu-main
                  platform: feishu.cn
                  receive: ws-longconn
                  credentials: { app_id: cli_spec, app_secret: super-secret-token }
            wecom:
              accounts:
                - id: wecom-aibot
                  mode: aibot-longconn
                  allow_missing_credentials: true
                  credentials: { bot_id: b1, aibot_secret: s1 }
                - id: wecom-app
                  mode: app-callback
                  callback_path: /wecom/callback
                  credentials: { corpid: c1, agentid: "1000002", token: t1, aes_key: k1, secret: sec1 }
                - id: wecom-app-nocred
                  mode: app-callback
                  callback_path: /wecom/callback2
                  allow_missing_credentials: true
                  credentials: { corpid: c2 }
            weixin:
              accounts:
                - id: wx-main
                  bot_id: wx-bot
                  credential_refs: { bot_token: "keyring:weixin/wx-main/bot_token" }
          YAML
        fetcher = ::Sebas::Channels::PlatformFetcher
        fetcher.queryable?("lark", "feishu-main").should be_true
        fetcher.queryable?("lark", "ghost").should be_false
        fetcher.queryable?("wecom", "wecom-aibot").should be_false
        fetcher.queryable?("wecom", "wecom-app").should be_true
        fetcher.queryable?("wecom", "wecom-app-nocred").should be_false
        fetcher.queryable?("weixin", "wx-main").should be_false
        fetcher.queryable?("dingtalk", "ghost").should be_false
        # weixin 未命中不触发后台查询：reset 后无 fetcher 时失败标记也不会被写入
        store, _dir = name_lookup_env
        begin
          ::Sebas::Channels::NameLookup.reset_for_spec
          ::Sebas::Channels::NameLookup.name_for(store, "weixin", "wx-main", "user", "wxid_1").should be_nil
          ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
          store.memo_get("name-fail:v1:weixin:wx-main:user:wxid_1").should be_nil
        ensure
          store.close
        end
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
        ::Sebas::Channels::NameLookup.reset_for_spec
      end
    end

    it "企业微信应用回调：经 gettoken + user/get 查成员名并写入缓存，凭据不落缓存" do
      paths = [] of String
      server = HTTP::Server.new do |context|
        path = context.request.path
        paths << path
        context.response.content_type = "application/json"
        query = context.request.query_params
        case path
        when "/cgi-bin/gettoken"
          if query["corpid"]? == "corp1" && query["corpsecret"]? == "corp-secret"
            context.response.print(%({"errcode":0,"access_token":"wx-token"}))
          else
            context.response.print(%({"errcode":40013,"errmsg":"invalid corpid"}))
          end
        when "/cgi-bin/user/get"
          if query["access_token"]? == "wx-token" && query["userid"]? == "zhangsan"
            context.response.print(%({"errcode":0,"name":"张三"}))
          else
            context.response.print(%({"errcode":40003,"errmsg":"invalid userid"}))
          end
        else
          context.response.status_code = 404
        end
      end
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      while !server.listening?
        Fiber.yield
      end
      store, _dir = name_lookup_env
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(<<-YAML))
          agents:
            main:
              model: fake/chat
          channels:
            wecom:
              accounts:
                - id: wecom-app
                  mode: app-callback
                  callback_path: /wecom/callback
                  api_base_url: http://127.0.0.1:#{address.port}
                  credentials: { corpid: corp1, agentid: "1000002", token: t1, aes_key: k1, secret: corp-secret }
          YAML
        ::Sebas::Channels::NameLookup.reset_for_spec
        ::Sebas::Channels::NameLookup.name_for(store, "wecom", "wecom-app", "user", "zhangsan").should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(3.seconds).should be_true
        ::Sebas::Channels::NameLookup.name_for(store, "wecom", "wecom-app", "user", "zhangsan").should eq("张三")
        paths.should eq(["/cgi-bin/gettoken", "/cgi-bin/user/get"])
        cached = store.memo_get("name:v1:wecom:wecom-app:user:zhangsan") || raise "no cache"
        cached.should contain("张三")
        cached.should_not contain("corp-secret")
        cached.should_not contain("wx-token")
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
        ::Sebas::Channels::NameLookup.reset_for_spec
        server.close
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
