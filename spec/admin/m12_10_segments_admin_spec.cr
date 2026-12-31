require "spec"
require "http/client"
require "file_utils"
require "../../src/sebas"

def m1210_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def m1210_ipc_request(port : Int32, token : String?, type : String,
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

def m1210_http(server : ::Sebas::Admin::HTTP::Server, method : String, path : String,
               body : String? = nil, token : String? = "tok-m1210") : ::HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  url = "http://127.0.0.1:#{server.port}#{path}"
  case method
  when "GET"  then HTTP::Client.get(url, headers: headers)
  when "POST" then HTTP::Client.post(url, headers: headers, body: body)
  else             raise "unsupported method #{method}"
  end
end

def m1210_with_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-m1210-admin-spec", Random::Secure.hex(4)]
  Dir.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-m1210") { {} of String => JSON::Any }
  channels = ::Sebas::Channels::Registry.new
  http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", "tok-m1210") { {} of String => JSON::Any }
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

def m1210_insert_session(store : ::Sebas::Platform::Store::Store, key : String,
                         kind : String = "user", status : String = "active") : Nil
  now = Time.utc.to_rfc3339(fraction_digits: 9)
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', ?, NULL, ?, ?, ?)",
    key, kind, status, now, now)
end

def m1210_seed(store : ::Sebas::Platform::Store::Store, key : String,
               sealed_count : Int32, rows_per_segment : Int32 = 2, open_rows : Int32 = 0,
               kind : String = "user") : Nil
  m1210_insert_session(store, key, kind)
  sealed_count.times do |i|
    m1210_unwrap(store.ensure_open_topic_segment(key))
    rows_per_segment.times { |j| store.append_transcript(key, "user", "seg#{i + 1}-row#{j + 1}") }
    store.seal_topic_segment(key, m1210_unwrap(store.last_transcript_id(key)),
      ::Sebas::Platform::Store::TopicSegmentSummary.new("段#{i + 1} 摘要", 10 + i, "主题#{i + 1}", i.even?))
  end
  if open_rows.positive?
    m1210_unwrap(store.ensure_open_topic_segment(key))
    open_rows.times { |j| store.append_transcript(key, "user", "open-row#{j + 1}") }
  end
end

def m1210_command_payload(commands : ::Sebas::Admin::Service::Commands,
                          params : Hash(String, JSON::Any)) : JSON::Any
  result = m1210_unwrap(commands.call("sessions.segments", params))
  result.ok?.should be_true
  JSON.parse(m1210_unwrap(result.payload).to_json)
end

def m1210_read_entries(payload : JSON::Any) : Array(JSON::Any)
  payload["entries"].as_a.map { |item| JSON.parse(item.as_s) }
end

describe "M12.10-WP1 sessions.segments / sessions.read segment_seq 管理面（#1168）" do
  it "E1 注册与认证：85 条基线、GET 路由、须 token、双传输同形与参数校验" do
    definition = ::Sebas::Admin::Service::Commands::REGISTRY.find("sessions.segments")
    definition.should_not be_nil
    definition.try(&.http_method).should eq("GET")
    definition.try(&.http_path).should eq("/api/v1/sessions.segments")
    definition.try(&.anonymous).should be_false
    ::Sebas::Admin::Service::Commands.auth_required?("sessions.segments").should be_true
    ::Sebas::Admin::Service::Commands.auth_required?("sessions.read").should be_true
    ::Sebas::Admin::Service::Commands.auth_required?("sessions.list").should be_false
    ::Sebas::Admin::Service::Commands::REGISTRY.route_table["sessions.segments"].should eq(["GET", "/api/v1/sessions.segments"])

    m1210_with_dual do |ipc, http, store, _dir|
      key = "agent:main:acc1:email:seg-e1"
      m1210_seed(store, key, sealed_count: 2, open_rows: 1)

      anon_http = m1210_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}", token: nil)
      anon_http.status_code.should eq(401)
      anon_ipc = m1210_ipc_request(ipc.port, nil, "sessions.segments",
        {"session_key" => JSON::Any.new(key)})
      anon_ipc["ok"].as_bool.should be_false
      anon_ipc["error"].as_s.should contain("requires an authenticated hello handshake")

      client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
      client.handshake.should_not be_nil
      ipc_reply = m1210_unwrap(client.request("sessions.segments", {"session_key" => JSON::Any.new(key)}))
      ipc_payload = ipc_reply["payload"]
      http_reply = m1210_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}")
      http_reply.status_code.should eq(200)
      JSON.parse(http_reply.body).should eq(ipc_payload)

      payload = ipc_payload
      payload.as_h.keys.sort!.should eq(["open", "sealed"])
      sealed = payload["sealed"].as_a
      sealed.size.should eq(2)
      sealed.first.as_h.keys.sort!.should eq([
        "created_at", "first_transcript_id", "has_open_items", "last_transcript_id", "sealed_at",
        "segment_id", "seq", "summary_text", "summary_tokens", "topic_title", "transcript_count",
      ])
      open = payload["open"]
      open.as_h.keys.sort!.should eq(["first_transcript_id", "seq"])

      limited_http = m1210_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}&limit=1")
      limited_http.status_code.should eq(200)
      limited = JSON.parse(limited_http.body)
      limited["sealed"].as_a.size.should eq(1)
      limited["open"]["seq"].as_i.should eq(3)
      ipc_limited = m1210_unwrap(client.request("sessions.segments", {
        "session_key" => JSON::Any.new(key), "limit" => JSON::Any.new(1_i64),
      }))
      limited.should eq(ipc_limited["payload"])

      [0, 1001].each do |bad_limit|
        bad = m1210_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}&limit=#{bad_limit}")
        bad.status_code.should eq(400)
        JSON.parse(bad.body)["error"].as_s.should eq("limit must be an integer between 1 and 1000")
        bad_ipc = m1210_unwrap(client.request("sessions.segments", {
          "session_key" => JSON::Any.new(key), "limit" => JSON::Any.new(bad_limit.to_i64),
        }))
        bad_ipc["error"].as_s.should eq("limit must be an integer between 1 and 1000")
      end
      bad_str = m1210_http(http, "GET", "/api/v1/sessions.segments?session_key=#{key}&limit=abc")
      bad_str.status_code.should eq(400)
      JSON.parse(bad_str.body)["error"].as_s.should eq("limit must be an integer between 1 and 1000")

      missing = m1210_http(http, "GET", "/api/v1/sessions.segments")
      missing.status_code.should eq(400)
      JSON.parse(missing.body)["error"].as_s.should eq("session_key is required")
      blank = m1210_http(http, "GET", "/api/v1/sessions.segments?session_key=%20")
      blank.status_code.should eq(400)
      JSON.parse(blank.body)["error"].as_s.should eq("session_key must not be blank")

      client.close
    end
  end

  it "E2 段字段闭集/seq 倒序/open 标记与 fork_child、归档、空段、无段退化路径" do
    dir = Path[Dir.tempdir, "sebas-m1210-segments-e2", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    commands = ::Sebas::Admin::Service::Commands.new(store, dir)
    begin
      key = "agent:main:acc1:email:seg-e2"
      m1210_seed(store, key, sealed_count: 3, rows_per_segment: 2, open_rows: 2)
      payload = m1210_command_payload(commands, {"session_key" => JSON::Any.new(key)})
      payload.as_h.keys.sort!.should eq(["open", "sealed"])
      sealed = payload["sealed"].as_a
      sealed.map(&.["seq"].as_i).should eq([3, 2, 1])
      sealed[0]["segment_id"].as_s.starts_with?("seg:").should be_true
      sealed[0]["segment_id"].as_s.ends_with?(":3").should be_true
      sealed[0]["topic_title"].as_s.should eq("主题3")
      sealed[0]["summary_text"].as_s.should eq("段3 摘要")
      sealed[0]["summary_tokens"].as_i.should eq(12)
      sealed[0]["has_open_items"].as_bool.should be_true
      sealed[0]["created_at"].as_s.should_not be_empty
      sealed[0]["sealed_at"].as_s.should_not be_empty
      sealed[0]["first_transcript_id"].as_i.should eq(5)
      sealed[0]["last_transcript_id"].as_i.should eq(6)
      sealed[0]["transcript_count"].as_i.should eq(2)
      sealed[2]["has_open_items"].as_bool.should be_true
      sealed[1]["has_open_items"].as_bool.should be_false
      sealed[2]["first_transcript_id"].as_i.should eq(1)
      sealed[2]["last_transcript_id"].as_i.should eq(2)
      sealed[2]["transcript_count"].as_i.should eq(2)
      open = payload["open"]
      open["seq"].as_i.should eq(4)
      open["first_transcript_id"].as_i.should eq(7)
      open.as_h.keys.sort!.should eq(["first_transcript_id", "seq"])

      limited = m1210_command_payload(commands, {
        "session_key" => JSON::Any.new(key), "limit" => JSON::Any.new(2_i64),
      })
      limited["sealed"].as_a.map(&.["seq"].as_i).should eq([3, 2])
      limited["open"]["seq"].as_i.should eq(4)
      limited["open"]["first_transcript_id"].as_i.should eq(7)

      empty_key = "agent:main:acc1:email:seg-empty"
      m1210_insert_session(store, empty_key)
      empty = m1210_command_payload(commands, {"session_key" => JSON::Any.new(empty_key)})
      empty["sealed"].as_a.should be_empty
      empty["open"].raw.should be_nil
      missing = m1210_command_payload(commands, {"session_key" => JSON::Any.new("agent:main:acc1:email:absent")})
      missing["sealed"].as_a.should be_empty
      missing["open"].raw.should be_nil

      fork_key = "agent:main:internal:fork:fork:abc:1"
      m1210_insert_session(store, fork_key, kind: "fork_child")
      store.ensure_open_topic_segment(fork_key).should be_nil
      fork_payload = m1210_command_payload(commands, {"session_key" => JSON::Any.new(fork_key)})
      fork_payload["sealed"].as_a.should be_empty
      fork_payload["open"].raw.should be_nil

      archived_key = "agent:main:acc1:email:seg-archived"
      m1210_seed(store, archived_key, sealed_count: 2, rows_per_segment: 2, open_rows: 1)
      store.archive_topic_segment(archived_key).should be_true
      archived = m1210_command_payload(commands, {"session_key" => JSON::Any.new(archived_key)})
      archived["sealed"].as_a.size.should eq(3)
      archived["sealed"].as_a.map(&.["seq"].as_i).should eq([3, 2, 1])
      archived["open"].raw.should be_nil

      empty_seg_key = "agent:main:acc1:email:seg-empty-sealed"
      m1210_insert_session(store, empty_seg_key)
      store.db.exec(
        "INSERT INTO session_topic_segments " \
        "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, " \
        "summary_text, summary_tokens, topic_title, has_open_items, created_at, sealed_at) " \
        "VALUES ('seg:empty:1', ?, 1, 'sealed', 1, 0, '空段', 0, '空', 0, ?, ?)",
        empty_seg_key, "2026-12-27T00:00:00Z", "2026-12-27T00:01:00Z")
      empty_seg = m1210_command_payload(commands, {"session_key" => JSON::Any.new(empty_seg_key)})
      empty_seg["sealed"].as_a.size.should eq(1)
      empty_seg["sealed"][0]["transcript_count"].as_i.should eq(0)
      empty_seg["sealed"][0]["first_transcript_id"].as_i.should eq(1)
      empty_seg["sealed"][0]["last_transcript_id"].as_i.should eq(0)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E3 sessions.read segment_seq 夹取、after_cursor 优先级、raw 不变与非法/不存在错误" do
    dir = Path[Dir.tempdir, "sebas-m1210-read-e3", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    commands = ::Sebas::Admin::Service::Commands.new(store, dir)
    begin
      key = "agent:main:acc1:email:seg-read"
      m1210_seed(store, key, sealed_count: 3, rows_per_segment: 3, open_rows: 2)
      read = ->(params : Hash(String, JSON::Any)) {
        result = m1210_unwrap(commands.call("sessions.read", params))
        result.ok?.should be_true
        JSON.parse(m1210_unwrap(result.payload).to_json)
      }

      raw = read.call({"session_key" => JSON::Any.new(key)})
      m1210_read_entries(raw).map(&.["cursor"].as_i).should eq((1_i64..11_i64).to_a)
      m1210_read_entries(raw).map(&.["content"].as_s).should eq([
        "seg1-row1", "seg1-row2", "seg1-row3",
        "seg2-row1", "seg2-row2", "seg2-row3",
        "seg3-row1", "seg3-row2", "seg3-row3",
        "open-row1", "open-row2",
      ])
      raw["has_more"].as_bool.should be_false
      raw.as_h.has_key?("next_cursor").should be_false

      seg2 = read.call({"session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64)})
      m1210_read_entries(seg2).map(&.["cursor"].as_i).should eq([4, 5, 6])
      m1210_read_entries(seg2).map(&.["content"].as_s).should eq(["seg2-row1", "seg2-row2", "seg2-row3"])
      seg2["has_more"].as_bool.should be_false
      seg2.as_h.has_key?("next_cursor").should be_false

      page1 = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "limit" => JSON::Any.new(2_i64),
      })
      m1210_read_entries(page1).map(&.["cursor"].as_i).should eq([4, 5])
      page1["has_more"].as_bool.should be_true
      page1["next_cursor"].as_i.should eq(5)

      page2 = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(page1["next_cursor"].as_i),
      })
      m1210_read_entries(page2).map(&.["cursor"].as_i).should eq([6])
      page2["has_more"].as_bool.should be_false
      page2.as_h.has_key?("next_cursor").should be_false

      below = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(0_i64),
      })
      m1210_read_entries(below).map(&.["cursor"].as_i).should eq([4, 5, 6])
      beyond = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(100_i64),
      })
      m1210_read_entries(beyond).should be_empty
      beyond["has_more"].as_bool.should be_false
      beyond.as_h.has_key?("next_cursor").should be_false

      open_seg = read.call({"session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(4_i64)})
      m1210_read_entries(open_seg).map(&.["cursor"].as_i).should eq([10, 11])
      open_tail = read.call({
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(4_i64),
        "after_cursor" => JSON::Any.new(10_i64),
      })
      m1210_read_entries(open_tail).map(&.["cursor"].as_i).should eq([11])

      invalid_values = [JSON::Any.new(0_i64), JSON::Any.new(-1_i64), JSON::Any.new("abc"), JSON::Any.new(true)]
      invalid_values.each do |value|
        result = m1210_unwrap(commands.call("sessions.read", {
          "session_key" => JSON::Any.new(key), "segment_seq" => value,
        }))
        result.ok?.should be_false
        result.status.should eq(400)
        result.code.should eq("invalid_request")
        result.error.to_s.should contain("segment_seq must be a positive integer")
      end
      missing = m1210_unwrap(commands.call("sessions.read", {
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(99_i64),
      }))
      missing.ok?.should be_false
      missing.status.should eq(400)
      missing.error.to_s.should contain("segment_seq not found")
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E3/E1 双传输：HTTP query 的 segment_seq 与 IPC 同形；归档会话拒绝 segment_seq 但不改 raw 回放" do
    m1210_with_dual do |ipc, http, store, dir|
      key = "agent:main:acc1:email:seg-dual"
      m1210_seed(store, key, sealed_count: 3, rows_per_segment: 3, open_rows: 2)
      client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
      client.handshake.should_not be_nil

      ipc_reply = m1210_unwrap(client.request("sessions.read", {
        "session_key"  => JSON::Any.new(key),
        "segment_seq"  => JSON::Any.new(2_i64),
        "after_cursor" => JSON::Any.new(4_i64),
        "limit"        => JSON::Any.new(1_i64),
      }))
      ipc_payload = ipc_reply["payload"]
      m1210_read_entries(ipc_payload).map(&.["cursor"].as_i).should eq([5])
      ipc_payload["has_more"].as_bool.should be_true
      ipc_payload["next_cursor"].as_i.should eq(5)

      http_reply = m1210_http(http, "GET",
        "/api/v1/sessions.read?session_key=#{key}&segment_seq=2&after_cursor=4&limit=1")
      http_reply.status_code.should eq(200)
      JSON.parse(http_reply.body).should eq(ipc_payload)

      invalid_http = m1210_http(http, "GET", "/api/v1/sessions.read?session_key=#{key}&segment_seq=99")
      invalid_http.status_code.should eq(400)
      JSON.parse(invalid_http.body)["error"].as_s.should contain("segment_seq not found")
      invalid_ipc = m1210_unwrap(client.request("sessions.read", {
        "session_key" => JSON::Any.new(key), "segment_seq" => JSON::Any.new(99_i64),
      }))
      invalid_ipc["error"].as_s.should eq(JSON.parse(invalid_http.body)["error"].as_s)

      archived_key = "s-archived-m1210"
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
      lifecycle.touch(archived_key, "main", "user")
      store.append_transcript(archived_key, "user", "archive-row")
      store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", archived_key)
      lifecycle.gc_archived((dir / "archived").to_s, true).should eq(1)
      row = m1210_unwrap(store.session_query_row(archived_key))
      row.archived_path.should_not be_nil

      raw_archive = m1210_unwrap(client.request("sessions.read", {"session_key" => JSON::Any.new(archived_key)}))
      raw_archive["ok"].as_bool.should be_true
      m1210_read_entries(raw_archive["payload"]).map(&.["content"].as_s).should eq(["archive-row"])
      rejected = m1210_unwrap(client.request("sessions.read", {
        "session_key" => JSON::Any.new(archived_key),
        "segment_seq" => JSON::Any.new(1_i64),
      }))
      rejected["ok"].as_bool.should be_false
      rejected["error"].as_s.should contain("segment_seq is not accepted for archived session")
      rejected_http = m1210_http(http, "GET",
        "/api/v1/sessions.read?session_key=#{archived_key}&segment_seq=1")
      rejected_http.status_code.should eq(400)
      JSON.parse(rejected_http.body)["error"].as_s.should eq(rejected["error"].as_s)

      client.close
    end
  end
end
