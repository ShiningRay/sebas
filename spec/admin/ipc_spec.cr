require "spec"
require "file_utils"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/platform/store/store"
require "../../src/platform/config/schema"
require "../../src/platform/config/loader" # agents.list 用 Loader.from_content 构造当前配置
require "../../src/sessions/scheduling/steer"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/agents/agents"
require "../../src/orchestration/approvals/approvals"

def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

def ipc_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  describe "NDJSON IPC + TUI client (M0-WP7)" do
    it "handshakes, serves sessions.read and health via discovery" do
      store = ipc_store
      store.append_transcript("agent:main:acc1:email:p1", "user", "hello there")
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        ack = client.handshake.should_not be_nil
        ack["caps"].as_a.size.should be > 0
        client.protocol_ok?.should be_true

        health = client.request("system.health").should_not be_nil
        health["ok"].as_bool.should be_true

        sessions = client.request("sessions.list").should_not be_nil
        # M6.7-WP2 起数据源改为 sessions 表 + 只有转录的键按 active/user 隐式补入：
        # 本用例只写过转录、没 touch 过会话，故仍应命中这一条。
        sessions["payload"]["sessions"].as_a.size.should eq(1)
        sessions["payload"]["sessions"].as_a[0].as_s.should eq("agent:main:acc1:email:p1")

        read = client.request("sessions.read", {"session_key" => JSON::Any.new("agent:main:acc1:email:p1")}).should_not be_nil
        entries = read["payload"]["entries"].as_a
        entries.size.should eq(1)
        JSON.parse(entries[0].as_s)["content"].as_s.should eq("hello there")
        JSON.parse(entries[0].as_s).as_h.has_key?("source").should be_false # 无来源的条目不带该键

        # 未握手客户端被拒绝
        raw = TCPSocket.new("127.0.0.1", server.port)
        raw.sync = true
        raw.read_timeout = 3.seconds
        raw.puts("garbage")
        reply = raw.gets.should_not be_nil
        JSON.parse(reply)["error"].as_s.should contain("handshake")
        raw.close
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "sessions.read 条目带出 source（来源元数据）" do
      store = ipc_store
      key = "agent:main:acc1:lark:p1"
      store.append_transcript(key, "user", "from lark",
        source: ::Sebas::Platform::Bus::MessageSource.new("lark", "acc1", "p1", "group", "u9"))
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil
        read = client.request("sessions.read", {"session_key" => JSON::Any.new(key)}).should_not be_nil
        entry = JSON.parse(read["payload"]["entries"].as_a.first.as_s)
        entry["content"].as_s.should eq("from lark")
        entry["source"]["channel"].as_s.should eq("lark")
        entry["source"]["conversation_type"].as_s.should eq("group")
        entry["source"]["sender_id"].as_s.should eq("u9")
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "rejects oversized frames (8MiB 上限)" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        raw = TCPSocket.new("127.0.0.1", server.port)
        raw.sync = true
        raw.read_timeout = 3.seconds
        big = "x" * (Admin::IPC::MAX_FRAME + 1024)
        begin
          raw.puts(big) # 超限帧：服务端判坏帧并断开
          raw.flush
        rescue IO::Error
          nil # 服务端可能先关闭连接
        end
        # 服务端可先回握手错误再关闭；最终连接终止（8MiB 防线，不炸进程）
        first = raw.gets
        if first
          err = JSON.parse(first)["error"]?.try(&.as_s?) || ""
          err.should contain("handshake")
          raw.gets.should be_nil
        end
        raw.close
      ensure
        server.close
        store.close
      end
    end

    it "fans bus events out to subscribed TUI clients (会话流实时观察)" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        client.request("events.subscribe")
        wait_for { server.tap.subscriber_count == 1 }.should be_true

        server.tap.publish(Admin::IPC.event_line("inbound.message", {
          "session_key" => JSON::Any.new("agent:main:acc1:email:p1"),
          "content"     => JSON::Any.new("live stream"),
        }))
        got = client.read_response(3.seconds) { |frame_data| frame_data["type"]?.try(&.as_s?) == "event.inbound.message" }
        content = got.try(&.["payload"]["content"].as_s?)
        content.should eq("live stream")
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "streams transcript.appended with a persistent cursor to subscribers (M6.5-WP2 #265)" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        # 与 gateway 的 wire_event_sinks 同款接线（本用例不装配整个 Gateway）
        store.on_transcript_appended = ->(kind : String, payload : Hash(String, JSON::Any)) do
          server.tap.publish(Admin::IPC.event_line(kind, payload))
        end
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        client.request("events.subscribe")
        wait_for { server.tap.subscriber_count == 1 }.should be_true

        row = store.append_transcript("agent:main:acc1:tui:p1", "user", "hello from tui")
        got = client.read_response(3.seconds) { |frame_data| frame_data["type"]?.try(&.as_s?) == "event.transcript.appended" }.should_not be_nil
        payload = got["payload"]
        payload["session_key"].as_s.should eq("agent:main:acc1:tui:p1")
        payload["cursor"].as_i64.should eq(row.id)
        payload["role"].as_s.should eq("user")
        payload["content"].as_s.should eq("hello from tui")
        payload["created_at"].as_s.should_not be_empty

        # caps 契约：TUI 订阅能力可见（09 §9.2）
        ::Sebas::Admin::IPC::CAPABILITIES.should contain("tui.subscribe")
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "sessions.read 支持 after_cursor 增量对账（M6.5-WP2 #265）" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        key = "agent:main:acc1:tui:cursor"
        store.append_transcript(key, "user", "one")
        store.append_transcript(key, "agent", "two")
        store.append_transcript(key, "user", "three")

        full = client.request("sessions.read", {"session_key" => JSON::Any.new(key)}).should_not be_nil
        entries = full["payload"]["entries"].as_a
        entries.size.should eq(3)
        cursors = entries.map { |entry| JSON.parse(entry.as_s)["cursor"].as_i64 }
        cursors.should eq(cursors.sort) # id 升序即提交顺序
        cursors[0].should be < cursors[1]

        # 断线补齐：从第 1 条的游标续读，只拿后面两条
        tail = client.request("sessions.read", {
          "session_key"  => JSON::Any.new(key),
          "after_cursor" => JSON::Any.new(cursors[0]),
        }).should_not be_nil
        tail_entries = tail["payload"]["entries"].as_a
        tail_entries.size.should eq(2)
        JSON.parse(tail_entries[0].as_s)["content"].as_s.should eq("two")

        # 追平后为空（不是报错）
        caught_up = client.request("sessions.read", {
          "session_key"  => JSON::Any.new(key),
          "after_cursor" => JSON::Any.new(cursors[2]),
        }).should_not be_nil
        caught_up["payload"]["entries"].as_a.should be_empty

        # 非法游标显式拒绝
        bad = client.request("sessions.read", {
          "session_key"  => JSON::Any.new(key),
          "after_cursor" => JSON::Any.new(-1_i64),
        }).should_not be_nil
        bad["error"].as_s.should contain("non-negative")
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "lifecycle/templates 命令面（M4.4-WP4）：dormant 执行 + 负数拒绝 + 未装配报错" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path) # discovery 同源 token → 认证
        client.handshake

        # 未装配 → 可读错误
        missing = client.request("sessions.dormant").should_not be_nil
        missing["error"].as_s.should contain("lifecycle 组件未装配")

        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, data_dir) # 与 gateway 装配同参
        server.lifecycle_store = lifecycle
        lifecycle.touch("agent:main:acc:email:ipc4@example.com", "main", "user")

        dormant = client.request("sessions.dormant").should_not be_nil
        dormant["payload"]["dormant"].as_a.should be_empty # 默认阈值下刚 touch 不休眠

        # older_than_days=0：真实休眠转换覆盖（防过滤条件写反仍通过）
        zero = client.request("sessions.dormant", {"older_than_days" => JSON::Any.new(0_i64)}).should_not be_nil
        zero["payload"]["dormant"].as_a.should eq(["agent:main:acc:email:ipc4@example.com"])

        rejected = client.request("sessions.dormant", {"older_than_days" => JSON::Any.new(-1_i64)}).should_not be_nil
        rejected["error"].as_s.should contain("non-negative")

        client.close
      ensure
        server.close
        store.close
      end
    end

    it "sessions.steer（M4.5-WP4）：未装配报错 + handler 回执（写认证）" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake

        missing = client.request("sessions.steer", {
          "session_key" => JSON::Any.new("agent:main:acc:email:st@example.com"),
          "payload"     => JSON::Any.new("纠偏"),
        }).should_not be_nil
        missing["error"].as_s.should contain("steer 中心未装配")

        registry = ::Sebas::Sessions::Scheduling::TurnRegistry.new
        center = ::Sebas::Sessions::Scheduling::SteerCenter.new(store, registry,
          ->(_session : String) { ::Sebas::Sessions::Scheduling::PolicySnapshot.new(
            "queue", 0_i64, 5000_i64, 20_i64, 65536_i64, true, "session", 8_i64, 32_i64, 1_048_576_i64,
            true, 300_i64, 16_i64, 30_000_i64) })
        server.steer_handler = ->(session_key : String, payload : String, turn_id : String?, generation : Int64?) do
          center.submit(session_key, payload, target_turn_id: turn_id, target_generation: generation)
        end
        receipt = client.request("sessions.steer", {
          "session_key" => JSON::Any.new("agent:main:acc:email:st@example.com"),
          "payload"     => JSON::Any.new("改用中文"),
        }).should_not be_nil
        receipt["payload"]["status"].as_s.should eq("queued") # 无活跃 turn
        receipt["payload"]["reason"].as_s.should eq("no_active_turn")
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "templates 命令面（M4.4-WP4）：clone 成功与冲突报错" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(data_dir / "agents")
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        registry = ::Sebas::Agents::AgentRegistry.new(data_dir / "agents")
        registry.get_or_create("ipc-tpl")
        server.template_registry = registry

        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        cloned = client.request("templates.clone", {
          "template" => JSON::Any.new("ipc-tpl"),
          "new_id"   => JSON::Any.new("ipc-clone"),
        }).should_not be_nil
        cloned["payload"]["id"].as_s.should eq("ipc-clone")

        conflict = client.request("templates.clone", {
          "template" => JSON::Any.new("ipc-tpl"),
          "new_id"   => JSON::Any.new("ipc-clone"),
        }).should_not be_nil
        conflict["error"].as_s.should contain("already exists")
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "agents.list（M4x-WP2）：只读返回当前 Config.agents，按 id 排序、缺省 null/[]" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        yaml = <<-YAML
          agents:
            worker: { model: fake/chat }
            main: { model: fake/chat, category: general, tags: [assistant, triage] }
          YAML
        ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(yaml))
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake

        reply = client.request("agents.list").should_not be_nil
        reply["ok"].as_bool.should be_true
        entries = reply["payload"]["agents"].as_a
        entries.size.should eq(2)
        # 插入序为 worker, main：输出按 id 字典序（排序口径）
        entries.map(&.["id"].as_s).should eq(["main", "worker"])
        main = entries[0]
        main["category"].as_s.should eq("general")
        main["tags"].as_a.map(&.as_s).should eq(["assistant", "triage"])
        worker = entries[1]
        worker["category"].as_s?.should be_nil # 未分类 → JSON null（非字符串 "null"）
        worker["tags"].as_a.size.should eq(0)
        client.close
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
        server.close
        store.close
      end
    end

    it "agents.list（M4x-WP2）：热更新后立即可见新值（数据源为 CURRENT 引用）" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        yaml = <<-YAML
          agents:
            main: { model: fake/chat, category: general, tags: [assistant] }
          YAML
        ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(yaml))
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        before = client.request("agents.list").should_not be_nil
        before["payload"]["agents"].as_a[0]["category"].as_s.should eq("general")

        # 整根替换 CURRENT 引用后（先验后换同款），agents.list 不经重启立即反映新值
        yaml = yaml.gsub("category: general, tags: [assistant]", "category: ops")
        ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(yaml))
        after = client.request("agents.list").should_not be_nil
        entry = after["payload"]["agents"].as_a[0]
        entry["id"].as_s.should eq("main")
        entry["category"].as_s.should eq("ops")
        entry["tags"].as_a.size.should eq(0)
        client.close
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
        server.close
        store.close
      end
    end
    it "sessions.list（M6.7-WP2）：status/kind 过滤矩阵 + 缺省不含 archived + 非法元素拒绝" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, data_dir)
        server.lifecycle_store = lifecycle
        # 四个维度各一条：主区 active、主区 dormant、分身 active、归档
        lifecycle.touch("s-main-active", "main", "user")
        lifecycle.touch("s-main-dormant", "main", "user")
        lifecycle.touch("s-fork-active", "main", "fork_child", "fork-1")
        lifecycle.touch("s-archived", "main", "user")
        store.db.exec("UPDATE sessions SET status = 'dormant' WHERE session_key = ?", "s-main-dormant")
        store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", "s-archived")

        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake

        # 缺省：active+dormant（不含 archived），kind 不限 → 含分身
        default = client.request("sessions.list").should_not be_nil
        default["payload"]["sessions"].as_a.map(&.as_s).sort!.should eq(
          %w[s-fork-active s-main-active s-main-dormant])

        # archived 必须显式
        archived = client.request("sessions.list", {"status" => JSON::Any.new("archived")}).should_not be_nil
        archived["payload"]["sessions"].as_a.map(&.as_s).should eq(["s-archived"])

        # 排除式 status 不得静默带出 archived——archived 仍须显式点名（#502）
        excl_dormant = client.request("sessions.list", {"status" => JSON::Any.new("!dormant")}).should_not be_nil
        excl_dormant["payload"]["sessions"].as_a.map(&.as_s).sort!.should eq(
          %w[s-fork-active s-main-active])

        excl_archived = client.request("sessions.list", {"status" => JSON::Any.new("!archived")}).should_not be_nil
        excl_archived["payload"]["sessions"].as_a.map(&.as_s).sort!.should eq(
          %w[s-fork-active s-main-active s-main-dormant])

        # 主区表达式：status=active,dormant 且 kind=!fork_child
        main_area = client.request("sessions.list", {
          "status" => JSON::Any.new("active,dormant"),
          "kind"   => JSON::Any.new("!fork_child"),
        }).should_not be_nil
        main_area["payload"]["sessions"].as_a.map(&.as_s).sort!.should eq(
          %w[s-main-active s-main-dormant])

        # 只取分身
        forks = client.request("sessions.list", {"kind" => JSON::Any.new("fork_child")}).should_not be_nil
        forks["payload"]["sessions"].as_a.map(&.as_s).should eq(["s-fork-active"])

        # status=* 与 kind=* 同时给出才拿到含 archived 的全量
        everything = client.request("sessions.list", {
          "status" => JSON::Any.new("*"),
          "kind"   => JSON::Any.new("*"),
        }).should_not be_nil
        everything["payload"]["sessions"].as_a.size.should eq(4)

        # 数组形式与字符串等价
        array_form = client.request("sessions.list", {"status" => JSON::Any.new([JSON::Any.new("active")])}).should_not be_nil
        array_form["payload"]["sessions"].as_a.map(&.as_s).sort!.should eq(%w[s-fork-active s-main-active])

        # 非法元素一律 error_response，不静默回退默认
        bad_status = client.request("sessions.list", {"status" => JSON::Any.new("joined")}).should_not be_nil
        bad_status["ok"].as_bool.should be_false
        bad_status["error"].as_s.should contain("must be one of")

        bad_kind = client.request("sessions.list", {"kind" => JSON::Any.new("system")}).should_not be_nil
        bad_kind["error"].as_s.should contain("must be one of")

        bad_bang = client.request("sessions.list", {"status" => JSON::Any.new("!")}).should_not be_nil
        bad_bang["error"].as_s.should contain("element after")

        mixed_star = client.request("sessions.list", {"status" => JSON::Any.new("*,active")}).should_not be_nil
        mixed_star["error"].as_s.should contain("cannot combine")

        empty = client.request("sessions.list", {"status" => JSON::Any.new("")}).should_not be_nil
        empty["error"].as_s.should contain("must not be empty")

        client.close
      ensure
        server.close
        store.close
      end
    end

    it "sessions.read（M6.7-WP2）：GC 后从 archived_path 原序回放 + after_cursor 拒绝 + 缺失/越界报错" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      archive_dir = data_dir / "archived"
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, data_dir)
        server.lifecycle_store = lifecycle
        lifecycle.touch("s-gc", "main", "user")
        # 两条转录：created_at 同秒（归档里的时间戳无法排序，顺序只能靠数组下标）
        store.append_transcript("s-gc", "user", "first")
        store.append_transcript("s-gc", "assistant", "second")
        store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", "s-gc")

        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake

        # GC 前：SQLite 路径，与归档回放同 schema
        live = client.request("sessions.read", {"session_key" => JSON::Any.new("s-gc")}).should_not be_nil
        live_entries = live["payload"]["entries"].as_a
        live_entries.size.should eq(2)
        JSON.parse(live_entries[0].as_s)["content"].as_s.should eq("first")

        cleaned = lifecycle.gc_archived(archive_dir.to_s, true)
        cleaned.should eq(1)
        store.transcripts("s-gc").should be_empty

        # GC 后：从 archived_path 原序回放，schema 一致、无 cursor 字段
        replay = client.request("sessions.read", {"session_key" => JSON::Any.new("s-gc")}).should_not be_nil
        replay["ok"].as_bool.should be_true
        entries = replay["payload"]["entries"].as_a
        entries.size.should eq(2)
        entries.map { |entry| JSON.parse(entry.as_s)["content"].as_s }.should eq(["first", "second"])
        entries.map { |entry| JSON.parse(entry.as_s).as_h.keys.sort! }.uniq!.should eq([["content", "created_at", "role"]])
        replay["payload"].as_h.has_key?("cursor").should be_false

        # 归档回放不接受 after_cursor
        cursor = client.request("sessions.read", {
          "session_key"  => JSON::Any.new("s-gc"),
          "after_cursor" => JSON::Any.new(1_i64),
        }).should_not be_nil
        cursor["ok"].as_bool.should be_false
        cursor["error"].as_s.should contain("after_cursor is not accepted")

        # 归档文件缺失 → 显式报错（不静默返回空）
        row = store.session_query_row("s-gc").should_not be_nil
        archived_path = row.archived_path.should_not be_nil
        File.delete(archived_path)
        missing = client.request("sessions.read", {"session_key" => JSON::Any.new("s-gc")}).should_not be_nil
        missing["ok"].as_bool.should be_false
        missing["error"].as_s.should contain("archive file missing or corrupted")

        # 越界路径（`..` 逃出 data_dir）被拒
        outside = Path[Dir.tempdir, "sebas-ipc-spec", "#{Random::Secure.hex(4)}.json"]
        File.write(outside, %([{"created_at": "x", "role": "user", "content": "leak"}]))
        store.db.exec("UPDATE sessions SET archived_path = ? WHERE session_key = ?",
          Path[archive_dir.to_s, "..", "..", File.basename(outside)].to_s, "s-gc")
        escaped = client.request("sessions.read", {"session_key" => JSON::Any.new("s-gc")}).should_not be_nil
        escaped["ok"].as_bool.should be_false
        escaped["error"].as_s.should contain("archive file missing or corrupted")

        # 未归档会话传 after_cursor：M6.5-WP2 #265 起走增量对账（不再是拒绝）
        fresh = store.append_transcript("s-live", "user", "hi")
        later = store.append_transcript("s-live", "agent", "after")
        pending = client.request("sessions.read", {
          "session_key"  => JSON::Any.new("s-live"),
          "after_cursor" => JSON::Any.new(fresh.id),
        }).should_not be_nil
        pending["ok"].as_bool.should be_true
        pending["payload"]["entries"].as_a.size.should eq(1)
        JSON.parse(pending["payload"]["entries"].as_a[0].as_s)["cursor"].as_i64.should eq(later.id)

        File.delete(outside) if File.exists?(outside)
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "onboarding.* 经 IPC 分发到 Commands（不再 unknown command；未装配回 501）" do
      store = ipc_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil
        response = client.request("onboarding.begin", {
          "channel"    => JSON::Any.new("dingtalk"),
          "account_id" => JSON::Any.new("bot1"),
        }).should_not be_nil
        # 传输层不再落 else；未注入 OnboardingService 时由 Commands 统一回 501 语义。
        response["ok"].as_bool.should be_false
        response["error"].as_s.should contain("onboarding commands not wired")
        response["error"].as_s.should_not contain("unknown command")

        # 未认证连接仍被认证闸拒绝（onboarding.* 属写命令）：hello 不带 token。
        raw = TCPSocket.new("127.0.0.1", server.port)
        raw.sync = true
        raw.read_timeout = 3.seconds
        raw.puts({type: "hello", protocol: "sebas.ipc", version: 1, caps: [] of String}.to_json)
        raw.flush
        ack = JSON.parse(raw.gets || raise "missing hello_ack frame")
        ack["type"].as_s.should eq("hello_ack")
        raw.puts(%({"type":"onboarding.begin","id":"unauth-1","channel":"dingtalk","account_id":"bot1"}))
        raw.flush
        frame = JSON.parse(raw.gets || raise "missing onboarding error frame")
        frame["ok"].as_bool.should be_false
        frame["error"].as_s.should contain("requires an authenticated hello handshake")
        raw.close
        client.close
      ensure
        server.close
        store.close
      end
    end
  end
end
