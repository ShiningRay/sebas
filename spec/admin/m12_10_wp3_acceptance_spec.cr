require "spec"
require "http/client"
require "file_utils"
require "json"
require "../../src/sebas"
require "../../src/tools/executor"

def m1170_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def m1170_ipc_request(port : Int32, token : String?, type : String,
                      params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
  socket = TCPSocket.new("127.0.0.1", port)
  socket.sync = true
  socket.read_timeout = 5.seconds
  begin
    hello = {"type" => JSON::Any.new("hello"), "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
             "version" => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
             "caps" => JSON::Any.new([] of JSON::Any)}
    hello["token"] = JSON::Any.new(token) if token
    socket.puts(JSON::Any.new(hello).to_json)
    socket.gets || raise "no handshake ack"
    frame = params.dup
    frame["type"] = JSON::Any.new(type)
    frame["id"] = JSON::Any.new("req-#{type}")
    socket.puts(JSON::Any.new(frame).to_json)
    line = socket.gets || raise "no response line for #{type}"
    JSON.parse(line)
  ensure
    socket.close
  end
end

def m1170_http(server : ::Sebas::Admin::HTTP::Server, method : String, path : String,
               body : String? = nil, token : String? = "tok-m1170") : ::HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  url = "http://127.0.0.1:#{server.port}#{path}"
  case method
  when "GET"  then HTTP::Client.get(url, headers: headers)
  when "POST" then HTTP::Client.post(url, headers: headers, body: body)
  else             raise "unsupported method #{method}"
  end
end

def m1170_with_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-m1170-admin-spec", Random::Secure.hex(4)]
  Dir.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-m1170") { {} of String => JSON::Any }
  channels = ::Sebas::Channels::Registry.new
  http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", "tok-m1170") { {} of String => JSON::Any }
  http.commands = ipc.commands
  ipc.listen
  http.listen
  begin
    block.call(ipc, http, store, dir)
  ensure
    http.close
    ipc.close
    store.close
  end
end

def m1170_insert_session(store : ::Sebas::Platform::Store::Store, key : String,
                         kind : String = "user", status : String = "active") : Nil
  now = Time.utc.to_rfc3339(fraction_digits: 9)
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', ?, NULL, ?, ?, ?)",
    key, kind, status, now, now)
end

def m1170_seed(store : ::Sebas::Platform::Store::Store, key : String,
               sealed_count : Int32, rows_per_segment : Int32 = 2, open_rows : Int32 = 0,
               kind : String = "user") : Nil
  m1170_insert_session(store, key, kind)
  sealed_count.times do |i|
    m1170_unwrap(store.ensure_open_topic_segment(key))
    rows_per_segment.times { |j| store.append_transcript(key, "user", "seg#{i + 1}-row#{j + 1}") }
    store.seal_topic_segment(key, m1170_unwrap(store.last_transcript_id(key)),
      ::Sebas::Platform::Store::TopicSegmentSummary.new("段#{i + 1} 摘要", 10 + i, "主题#{i + 1}", i.even?))
  end
  if open_rows.positive?
    m1170_unwrap(store.ensure_open_topic_segment(key))
    open_rows.times { |j| store.append_transcript(key, "user", "open-row#{j + 1}") }
  end
end

def m1170_command_payload(commands : ::Sebas::Admin::Service::Commands,
                          params : Hash(String, JSON::Any)) : JSON::Any
  result = m1170_unwrap(commands.call("sessions.segments", params))
  result.ok?.should be_true
  JSON.parse(m1170_unwrap(result.payload).to_json)
end

def m1170_read_entries(payload : JSON::Any) : Array(JSON::Any)
  payload["entries"].as_a.map { |item| JSON.parse(item.as_s) }
end

describe "M12.10-WP3 权限/游标/兼容独立验收（#1170，复核 E1–E7 + E8 数据面 + E9 证据）" do
  it "E1 权限与基线：sessions.segments 85 条基线路由、默认要 token、未认证拒绝、双传输同形" do
    registry = ::Sebas::Admin::Service::Commands::REGISTRY
    registry.size.should eq(85)
    definition = registry.find("sessions.segments")
    definition.should_not be_nil
    definition.try(&.http_method).should eq("GET")
    definition.try(&.http_path).should eq("/api/v1/sessions.segments")
    definition.try(&.anonymous).should be_false
    ::Sebas::Admin::Service::Commands.auth_required?("sessions.segments").should be_true
    ::Sebas::Admin::Service::Commands.auth_required?("sessions.read").should be_true
    ::Sebas::Admin::Service::Commands.auth_required?("sessions.list").should be_false
    table = registry.route_table
    table.size.should eq(85)
    table["sessions.segments"].should eq(["GET", "/api/v1/sessions.segments"])
    table["sessions.list"].should eq(["GET", "/api/v1/sessions.list"])

    m1170_with_dual do |ipc, http, store, _dir|
      key = "agent:main:acc1:email:wp3-e1"
      m1170_seed(store, key, sealed_count: 2, rows_per_segment: 2, open_rows: 1)

      anon_http = m1170_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}", token: nil)
      anon_http.status_code.should eq(401)
      anon_ipc = m1170_ipc_request(ipc.port, nil, "sessions.segments",
        {"session_key" => JSON::Any.new(key)})
      anon_ipc["ok"].as_bool.should be_false
      anon_ipc["error"].as_s.should contain("requires an authenticated hello handshake")

      client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
      client.handshake.should_not be_nil
      ipc_reply = m1170_unwrap(client.request("sessions.segments", {"session_key" => JSON::Any.new(key)}))
      ipc_payload = ipc_reply["payload"]
      http_reply = m1170_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}")
      http_reply.status_code.should eq(200)
      JSON.parse(http_reply.body).should eq(ipc_payload)
      ipc_payload.as_h.keys.sort!.should eq(["open", "sealed"])
      client.close
    end
  end

  it "E2 段字段闭集/排序/open 标记与 fork_child、归档只剩 sealed、空段/无段退化" do
    dir = Path[Dir.tempdir, "sebas-m1170-segments-e2", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    commands = ::Sebas::Admin::Service::Commands.new(store, dir)
    begin
      key = "agent:main:acc1:email:wp3-e2"
      m1170_seed(store, key, sealed_count: 3, rows_per_segment: 2, open_rows: 2)
      payload = m1170_command_payload(commands, {"session_key" => JSON::Any.new(key)})
      payload.as_h.keys.sort!.should eq(["open", "sealed"])
      sealed = payload["sealed"].as_a
      sealed.map(&.["seq"].as_i).should eq([3, 2, 1])
      sealed.first.as_h.keys.sort!.should eq([
        "created_at", "first_transcript_id", "has_open_items", "last_transcript_id", "sealed_at",
        "segment_id", "seq", "summary_text", "summary_tokens", "topic_title", "transcript_count",
      ])
      sealed[0]["summary_text"].as_s.should eq("段3 摘要")
      sealed[0]["summary_tokens"].as_i.should eq(12)
      sealed[0]["topic_title"].as_s.should eq("主题3")
      sealed[0]["has_open_items"].as_bool.should be_true
      sealed[0]["first_transcript_id"].as_i.should eq(5)
      sealed[0]["last_transcript_id"].as_i.should eq(6)
      sealed[0]["transcript_count"].as_i.should eq(2)
      sealed[2]["first_transcript_id"].as_i.should eq(1)
      sealed[2]["last_transcript_id"].as_i.should eq(2)
      sealed[2]["transcript_count"].as_i.should eq(2)
      payload["open"].as_h.keys.sort!.should eq(["first_transcript_id", "seq"])
      payload["open"]["seq"].as_i.should eq(4)
      payload["open"]["first_transcript_id"].as_i.should eq(7)

      limited = m1170_command_payload(commands, {
        "session_key" => JSON::Any.new(key), "limit" => JSON::Any.new(2_i64),
      })
      limited["sealed"].as_a.map(&.["seq"].as_i).should eq([3, 2])
      limited["open"]["seq"].as_i.should eq(4)
      limited["open"]["first_transcript_id"].as_i.should eq(7)

      [0, 1001].each do |bad_limit|
        bad = m1170_unwrap(commands.call("sessions.segments", {
          "session_key" => JSON::Any.new(key), "limit" => JSON::Any.new(bad_limit.to_i64),
        }))
        bad.ok?.should be_false
        bad.status.should eq(400)
        bad.code.should eq("invalid_request")
        bad.error.to_s.should eq("limit must be an integer between 1 and 1000")
      end
      missing_key = m1170_unwrap(commands.call("sessions.segments", {} of String => JSON::Any))
      missing_key.status.should eq(400)
      missing_key.error.to_s.should eq("session_key is required")
      blank_key = m1170_unwrap(commands.call("sessions.segments", {"session_key" => JSON::Any.new("  ")}))
      blank_key.status.should eq(400)
      blank_key.error.to_s.should eq("session_key must not be blank")
      bad_key = m1170_unwrap(commands.call("sessions.segments", {"session_key" => JSON::Any.new(1_i64)}))
      bad_key.status.should eq(400)
      bad_key.error.to_s.should eq("session_key must be a string")

      fork_key = "agent:main:internal:fork:fork:wp3:1"
      m1170_insert_session(store, fork_key, kind: "fork_child")
      store.ensure_open_topic_segment(fork_key).should be_nil
      fork_payload = m1170_command_payload(commands, {"session_key" => JSON::Any.new(fork_key)})
      fork_payload["sealed"].as_a.should be_empty
      fork_payload["open"].raw.should be_nil

      archived_key = "agent:main:acc1:email:wp3-archived"
      m1170_seed(store, archived_key, sealed_count: 2, rows_per_segment: 2, open_rows: 1)
      store.archive_topic_segment(archived_key).should be_true
      archived_payload = m1170_command_payload(commands, {"session_key" => JSON::Any.new(archived_key)})
      archived_payload["sealed"].as_a.size.should eq(3)
      archived_payload["sealed"].as_a.map(&.["seq"].as_i).should eq([3, 2, 1])
      archived_payload["open"].raw.should be_nil

      no_seg_key = "agent:main:acc1:email:wp3-noseg"
      m1170_insert_session(store, no_seg_key)
      no_seg = m1170_command_payload(commands, {"session_key" => JSON::Any.new(no_seg_key)})
      no_seg["sealed"].as_a.should be_empty
      no_seg["open"].raw.should be_nil
      absent = m1170_command_payload(commands, {"session_key" => JSON::Any.new("agent:main:acc1:email:wp3-absent")})
      absent["sealed"].as_a.should be_empty
      absent["open"].raw.should be_nil

      empty_seg_key = "agent:main:acc1:email:wp3-empty-seg"
      m1170_insert_session(store, empty_seg_key)
      now = Time.utc.to_rfc3339(fraction_digits: 9)
      store.db.exec(
        "INSERT INTO session_topic_segments " \
        "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, " \
        "summary_text, summary_tokens, topic_title, has_open_items, created_at, sealed_at) " \
        "VALUES ('seg:empty:wp3', ?, 1, 'sealed', 1, 0, '空段', 0, '空', 0, ?, ?)",
        empty_seg_key, now, now)
      empty_seg = m1170_command_payload(commands, {"session_key" => JSON::Any.new(empty_seg_key)})
      empty_seg["sealed"].as_a.size.should eq(1)
      empty_seg["sealed"][0]["transcript_count"].as_i.should eq(0)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E3 段夹取/after_cursor 优先级/段内续页/错误与 raw 路径不回归（含双传输数字字符串）" do
    dir = Path[Dir.tempdir, "sebas-m1170-read-e3", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    commands = ::Sebas::Admin::Service::Commands.new(store, dir)
    begin
      key = "agent:main:acc1:email:wp3-read"
      m1170_seed(store, key, sealed_count: 3, rows_per_segment: 3, open_rows: 2)
      read = ->(params : Hash(String, JSON::Any)) {
        result = m1170_unwrap(commands.call("sessions.read", params))
        result.ok?.should be_true
        JSON.parse(m1170_unwrap(result.payload).to_json)
      }
      raw_before = read.call({"session_key" => JSON::Any.new(key)})
      m1170_read_entries(raw_before).map(&.["cursor"].as_i).should eq((1_i64..11_i64).to_a)
      raw_before["has_more"].as_bool.should be_false
      raw_before.as_h.has_key?("next_cursor").should be_false

      seg2 = read.call({"session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64)})
      m1170_read_entries(seg2).map(&.["cursor"].as_i).should eq([4, 5, 6])
      seg2["has_more"].as_bool.should be_false
      seg2.as_h.has_key?("next_cursor").should be_false

      page1 = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "limit" => JSON::Any.new(2_i64),
      })
      m1170_read_entries(page1).map(&.["cursor"].as_i).should eq([4, 5])
      page1["has_more"].as_bool.should be_true
      page1["next_cursor"].as_i.should eq(5)
      page2 = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(5_i64),
      })
      m1170_read_entries(page2).map(&.["cursor"].as_i).should eq([6])
      page2["has_more"].as_bool.should be_false
      page2.as_h.has_key?("next_cursor").should be_false

      below = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(0_i64),
      })
      m1170_read_entries(below).map(&.["cursor"].as_i).should eq([4, 5, 6])
      beyond = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(100_i64),
      })
      m1170_read_entries(beyond).should be_empty
      beyond["has_more"].as_bool.should be_false
      beyond.as_h.has_key?("next_cursor").should be_false

      open_seg = read.call({"session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(4_i64)})
      m1170_read_entries(open_seg).map(&.["cursor"].as_i).should eq([10, 11])
      open_tail = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(4_i64),
        "after_cursor" => JSON::Any.new(10_i64), "limit" => JSON::Any.new(1_i64),
      })
      m1170_read_entries(open_tail).map(&.["cursor"].as_i).should eq([11])

      [JSON::Any.new(0_i64), JSON::Any.new(-1_i64), JSON::Any.new("abc"), JSON::Any.new(true)].each do |value|
        result = m1170_unwrap(commands.call("sessions.read", {
          "session_key" => JSON::Any.new(key), "segment_seq" => value,
        }))
        result.ok?.should be_false
        result.status.should eq(400)
        result.code.should eq("invalid_request")
        result.error.to_s.should contain("segment_seq must be a positive integer")
      end
      missing = m1170_unwrap(commands.call("sessions.read", {
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(99_i64),
      }))
      missing.ok?.should be_false
      missing.status.should eq(400)
      missing.error.to_s.should contain("segment_seq not found")

      # 负例：segment_seq 不能破坏 raw 路径；不带参数的 raw 载荷与调用前逐字段一致。
      raw_after = read.call({"session_key" => JSON::Any.new(key)})
      raw_after.should eq(raw_before)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end

    m1170_with_dual do |ipc, http, dual_store, _dir|
      key = "agent:main:acc1:email:wp3-dual"
      m1170_seed(dual_store, key, sealed_count: 3, rows_per_segment: 3, open_rows: 2)
      client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
      client.handshake.should_not be_nil
      ipc_reply = m1170_unwrap(client.request("sessions.read", {
        "session_key"  => JSON::Any.new(key),
        "segment_seq"  => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(4_i64),
        "limit"        => JSON::Any.new(1_i64),
      }))
      http_reply = m1170_http(http, "GET",
        "/api/v1/sessions.read?session_key=#{key}&segment_seq=2&after_cursor=4&limit=1")
      http_reply.status_code.should eq(200)
      JSON.parse(http_reply.body).should eq(ipc_reply["payload"])
      client.close
    end
  end

  it "E4/E8 模型工具 scope_denied/topic_not_found 不回归；sessions.list 两字段可供前端消费" do
    dir = Path[Dir.tempdir, "sebas-m1170-tools-e4", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    begin
      key = "agent:main:acc1:email:wp3-tools"
      other = "agent:main:acc1:email:wp3-other"
      m1170_seed(store, key, sealed_count: 2, rows_per_segment: 2, open_rows: 0)
      m1170_seed(store, other, sealed_count: 1, rows_per_segment: 2, open_rows: 0)
      ctx = ::Sebas::Tools::ToolContext.new(key, "acc1", "evt-m1170", store)
      topics = ::Sebas::Tools::SessionTopicsTool.new
      topic_read = ::Sebas::Tools::SessionTopicReadTool.new
      ok_topics = topics.run(JSON.parse("{}"), ctx)
      ok_topics.ok?.should be_true
      ok_topics.output.should contain("#2 · 主题2")
      ok_topics.output.should contain("段2 摘要")
      denied_topics = topics.run(JSON.parse(%({"session_key": "#{other}"})), ctx)
      denied_topics.ok?.should be_false
      denied_topics.code.should eq("scope_denied")
      denied_read = topic_read.run(JSON.parse(%({"session_key": "#{other}", "seq": 1})), ctx)
      denied_read.ok?.should be_false
      denied_read.code.should eq("scope_denied")
      unknown_read = topic_read.run(JSON.parse(%({"seq": 99})), ctx)
      unknown_read.ok?.should be_false
      unknown_read.code.should eq("topic_not_found")

      # #1081 两字段供 sebas-web 前端消费（E8 数据面契约，不依赖前端仓）。
      commands = ::Sebas::Admin::Service::Commands.new(store, dir)
      listed = m1170_unwrap(commands.call("sessions.list", {} of String => JSON::Any))
      listed.ok?.should be_true
      entries = JSON.parse(m1170_unwrap(listed.payload).to_json)["entries"].as_a
      entry = entries.find { |item| item["session_key"].as_s == key }
      entry.should_not be_nil
      entry = m1170_unwrap(entry)
      entry.as_h.has_key?("sealed_segment_count").should be_true
      entry.as_h.has_key?("last_sealed_at").should be_true
      entry["sealed_segment_count"].as_i.should eq(2)
      entry["last_sealed_at"].as_s.should_not be_empty
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E6/E7 归档会话 raw 回放不回归；segment_seq/after_cursor 在归档路径拒绝且 v2 段视图可读" do
    dir = Path[Dir.tempdir, "sebas-m1170-archived-read", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
    commands = ::Sebas::Admin::Service::Commands.new(store, dir)
    begin
      key = "agent:main:acc1:email:wp3-archived-read"
      lifecycle.touch(key, "main", "user")
      store.append_transcript(key, "user", "归档原文1")
      store.append_transcript(key, "agent", "归档原文2")
      lifecycle.archive(key).should be_true
      lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: true).should eq(1)
      archived_path = m1170_unwrap(m1170_unwrap(lifecycle.get(key)).archived_path)
      raw = m1170_unwrap(commands.call("sessions.read", {"session_key" => JSON::Any.new(key)}))
      raw.ok?.should be_true
      raw_payload = JSON.parse(m1170_unwrap(raw.payload).to_json)
      m1170_read_entries(raw_payload).map(&.["content"].as_s).should eq(["归档原文1", "归档原文2"])
      m1170_read_entries(raw_payload)[0].as_h.keys.sort!.should eq(["content", "created_at", "role"])
      raw_payload.as_h.has_key?("next_cursor").should be_false

      rejected_seg = m1170_unwrap(commands.call("sessions.read", {
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(1_i64),
      }))
      rejected_seg.ok?.should be_false
      rejected_seg.error.to_s.should contain("segment_seq")
      rejected_cursor = m1170_unwrap(commands.call("sessions.read", {
        "session_key" => JSON::Any.new(key), "after_cursor" => JSON::Any.new(1_i64),
      }))
      rejected_cursor.ok?.should be_false
      rejected_cursor.error.to_s.should contain("after_cursor")

      view = ::Sebas::Admin::IPC::SessionArchive.read_archive(archived_path, dir)
      view.segment_view?.should be_true
      view.segments.size.should eq(1)
      view.segments[0].status.should eq("sealed")
      view.open_segment.should be_nil
      view.entries_for_seq(1).should_not be_nil
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E8/E9 证据完整性：主仓无 web 前端目录；m12-gate 含 M12.10 段与 sebas-web 未实测状态" do
    root = Path[__DIR__, "../.."]
    Dir.exists?(root / "web").should be_false
    gate = File.read(root / "docs/design/review/m12-gate.md")
    gate.should contain("## 14. M12.10")
    gate.should contain("sebas-web")
    gate.should contain("未实测")
  end
end
