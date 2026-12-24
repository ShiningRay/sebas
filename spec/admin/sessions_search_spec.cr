# spec-external-ok: 仅在临时目录与临时 SQLite / 本机回环临时端口验证 sessions.search，不访问外部服务
require "spec"
require "file_utils"
require "http/client"
require "random/secure"
require "uri"
require "../../src/sebas"

module SessionsSearchSpecSupport
  TOKEN    = "tok-search"
  SEARCHED = "sessions.search"

  def self.with_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
    dir = Path[Dir.tempdir, "sebas-sessions-search-spec", Random::Secure.hex(5)]
    FileUtils.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: TOKEN) { {} of String => JSON::Any }
    channels = ::Sebas::Channels::Registry.new
    http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
      "127.0.0.1", 0, "token", TOKEN) { {} of String => JSON::Any }
    http.commands = ipc.commands
    ipc.listen
    http.listen
    begin
      block.call(ipc, http, store, dir)
    ensure
      http.close
      ipc.close
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  def self.ipc_request(port : Int32, token : String?, type : String,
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

  def self.http_get(server : ::Sebas::Admin::HTTP::Server, path : String,
                    params : Hash(String, String) = {} of String => String,
                    token : String? = TOKEN) : ::HTTP::Client::Response
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    query = params.map { |key, value| "#{URI.encode_www_form(key)}=#{URI.encode_www_form(value)}" }.join("&")
    url = "http://127.0.0.1:#{server.port}#{path}"
    url += "?#{query}" unless query.empty?
    HTTP::Client.get(url, headers: headers)
  end

  def self.search_via_ipc(ipc : ::Sebas::Admin::IPC::Server,
                          params : Hash(String, JSON::Any)) : JSON::Any
    response = ipc_request(ipc.port, TOKEN, SEARCHED, params)
    response["ok"].as_bool.should be_true
    payload = response["payload"]
    payload.should_not be_nil
    payload
  end

  def self.expect_dual_invalid(ipc : ::Sebas::Admin::IPC::Server, http : ::Sebas::Admin::HTTP::Server,
                               ipc_params : Hash(String, JSON::Any),
                               http_params : Hash(String, String),
                               fragment : String) : Nil
    response = ipc_request(ipc.port, TOKEN, SEARCHED, ipc_params)
    response["ok"].as_bool.should be_false
    response["status"].as_i.should eq(400)
    response["error"].as_s.should contain(fragment)
    http_response = http_get(http, "/api/v1/sessions.search", http_params)
    http_response.status_code.should eq(400)
    JSON.parse(http_response.body)["error"].as_s.should eq(response["error"].as_s)
  end

  def self.seed_session(store : ::Sebas::Platform::Store::Store, key : String, agent_id : String,
                        kind : String, status : String) : Nil
    store.db.exec(
      "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
      "VALUES (?, ?, ?, ?, '2026-12-24T00:00:00Z', '2026-12-24T00:00:00Z')",
      key, agent_id, kind, status)
  end

  def self.index_all(store : ::Sebas::Platform::Store::Store) : Int64
    store.index_transcripts_batch(0_i64, 1000)
    store.set_transcript_search_cursor(store.max_transcript_id || 0_i64)
    store.transcript_search_cursor.id
  end

  def self.table_count(store : ::Sebas::Platform::Store::Store, table : String) : Int64
    store.db.query_one("SELECT COUNT(*) FROM #{table}", as: Int64)
  end

  def self.read_source(ipc : ::Sebas::Admin::IPC::Server, session_key : String, cursor : Int64) : JSON::Any
    response = ipc_request(ipc.port, TOKEN, "sessions.read", {"session_key" => JSON::Any.new(session_key)})
    response["ok"].as_bool.should be_true
    entries = response["payload"]["entries"].as_a
    entries.each do |raw|
      entry = JSON.parse(raw.as_s)
      return entry["source"] if entry["cursor"].as_i64 == cursor
    end
    raise "sessions.read entry cursor=#{cursor} not found"
  end

  def self.match_for(payload : JSON::Any, cursor : Int64) : JSON::Any
    payload["matches"].as_a.each do |match|
      return match if match["cursor"].as_i64 == cursor
    end
    raise "sessions.search match cursor=#{cursor} not found"
  end
end

describe "管理面 sessions.search（M11.5-WP4 #974，E10 / E13）" do
  it "E10 全局 / session_key / agent_id / 交集范围与条目字段（含状态 null、source 与角色闭集）" do
    SessionsSearchSpecSupport.with_dual do |ipc, http, store, _dir|
      s1 = "agent:main:acc:email:peer1"
      s2 = "agent:main:acc:email:peer2"
      s3 = "agent:other:acc:email:peer3"
      s4 = "agent:main:acc:email:peer4"
      SessionsSearchSpecSupport.seed_session(store, s1, "main", "user", "active")
      SessionsSearchSpecSupport.seed_session(store, s2, "main", "fork_child", "dormant")
      SessionsSearchSpecSupport.seed_session(store, s3, "other", "user", "archived")
      source = ::Sebas::Platform::Bus::MessageSource.new(
        "email", "acc", "peer1", "p2p", "u9", "th-1", "hello")
      r1 = store.append_transcript(s1, "user", "nebula first in main", source: source)
      r2 = store.append_transcript(s1, "agent", "nebula reply in main")
      r3 = store.append_transcript(s2, "user", "nebula fork")
      r4 = store.append_transcript(s3, "agent", "nebula other agent")
      r5 = store.append_transcript(s4, "user", "nebula orphan")
      store.append_transcript(s1, "tool", "nebula tool should not index")
      store.append_transcript(s1, "assistant", "nebula assistant should not index")
      store.append_transcript(s2, "user", "unrelated text")
      max_id = SessionsSearchSpecSupport.index_all(store)

      # 全局：5 条索引命中（tool / assistant 不入索引），字段齐全。
      global = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("nebula")})
      global["query"].as_s.should eq("nebula")
      global["scope"]["session_key"].raw.should be_nil
      global["scope"]["agent_id"].raw.should be_nil
      global["indexed_through"].as_i64.should eq(max_id)
      global["truncated"].as_bool.should be_false
      matches = global["matches"].as_a
      matches.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id, r5.id, r3.id, r4.id].sort)

      m1 = SessionsSearchSpecSupport.match_for(global, r1.id)
      m1["session_key"].as_s.should eq(s1)
      m1["agent_id"].as_s.should eq("main")
      m1["session_kind"].as_s.should eq("user")
      m1["session_status"].as_s.should eq("active")
      m1["role"].as_s.should eq("user")
      m1["created_at"].as_s.should eq(r1.created_at)
      m1["excerpt"].as_s.should contain("nebula")
      read_source = SessionsSearchSpecSupport.read_source(ipc, s1, r1.id)
      m1["source"].should eq(read_source)
      m1["source"]["channel"].as_s.should eq("email")
      m1["source"]["account"].as_s.should eq("acc")
      m1["source"]["peer"].as_s.should eq("peer1")
      m1["source"]["conversation_type"].as_s.should eq("p2p")
      m1["source"]["sender_id"].as_s.should eq("u9")
      m1["source"]["thread_id"].as_s.should eq("th-1")
      m1["source"]["subject"].as_s.should eq("hello")

      # 无 source 的行不带 source 键；无 sessions 行的会话状态/类型为 null。
      m2 = SessionsSearchSpecSupport.match_for(global, r2.id)
      m2.as_h.has_key?("source").should be_false
      m5 = SessionsSearchSpecSupport.match_for(global, r5.id)
      m5["session_key"].as_s.should eq(s4)
      m5["agent_id"].as_s.should eq("main")
      m5["session_kind"].raw.should be_nil
      m5["session_status"].raw.should be_nil
      m5.as_h.has_key?("source").should be_false

      m3 = SessionsSearchSpecSupport.match_for(global, r3.id)
      m3["session_kind"].as_s.should eq("fork_child")
      m3["session_status"].as_s.should eq("dormant")
      m4 = SessionsSearchSpecSupport.match_for(global, r4.id)
      m4["agent_id"].as_s.should eq("other")
      m4["session_status"].as_s.should eq("archived")

      # 按 session_key 精确。
      by_key = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"       => JSON::Any.new("nebula"),
        "session_key" => JSON::Any.new(s1),
      })
      by_key["scope"]["session_key"].as_s.should eq(s1)
      by_key["scope"]["agent_id"].raw.should be_nil
      by_key["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id].sort)

      orphan = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"       => JSON::Any.new("nebula"),
        "session_key" => JSON::Any.new(s4),
      })
      orphan["matches"].as_a.map(&.["cursor"].as_i64).should eq([r5.id])
      orphan["matches"].as_a.first["session_kind"].raw.should be_nil

      # 按 agent_id（会话键第二段）。
      by_agent = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"    => JSON::Any.new("nebula"),
        "agent_id" => JSON::Any.new("main"),
      })
      by_agent["scope"]["session_key"].raw.should be_nil
      by_agent["scope"]["agent_id"].as_s.should eq("main")
      by_agent["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id, r3.id, r5.id].sort)

      # session_key 与 agent_id 同时给出取交集（不符即为空）。
      both = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"       => JSON::Any.new("nebula"),
        "session_key" => JSON::Any.new(s1),
        "agent_id"    => JSON::Any.new("main"),
      })
      both["scope"]["session_key"].as_s.should eq(s1)
      both["scope"]["agent_id"].as_s.should eq("main")
      both["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id].sort)
      mismatch = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"       => JSON::Any.new("nebula"),
        "session_key" => JSON::Any.new(s1),
        "agent_id"    => JSON::Any.new("other"),
      })
      mismatch["matches"].as_a.should be_empty

      # IPC 与 HTTP 同形（HTTP 走 GET query，offset/limit 在传输层转整数）。
      http_params = {"query" => "nebula", "session_key" => s1, "limit" => "10", "offset" => "0"}
      http_res = SessionsSearchSpecSupport.http_get(http, "/api/v1/sessions.search", http_params)
      http_res.status_code.should eq(200)
      ipc_params = {
        "query"       => JSON::Any.new("nebula"),
        "session_key" => JSON::Any.new(s1),
        "limit"       => JSON::Any.new(10_i64),
        "offset"      => JSON::Any.new(0_i64),
      }
      JSON.parse(http_res.body).should eq(SessionsSearchSpecSupport.search_via_ipc(ipc, ipc_params))
    end
  end

  it "E13 摘录：以首个命中短语为中心 300 字符窗口、截断标 …、定位不到取头部、短正文不截断、CJK 短语" do
    SessionsSearchSpecSupport.with_dual do |ipc, _http, store, _dir|
      key = "agent:main:acc:email:excerpt"
      SessionsSearchSpecSupport.seed_session(store, key, "main", "user", "active")
      centered = store.append_transcript(key, "user", "A" * 500 + " kwalign " + "B" * 500)
      head = store.append_transcript(key, "user", "headterm " + "C" * 600)
      short = store.append_transcript(key, "user", "shortterm only")
      cjk = store.append_transcript(key, "user", "前" * 200 + "北京开会" + "后" * 200)
      multi = store.append_transcript(key, "user",
        "X" * 400 + "上海" + "Y" * 400 + " secondterm " + "Z" * 100)
      SessionsSearchSpecSupport.index_all(store)

      centered_payload = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("kwalign")})
      centered_excerpt = SessionsSearchSpecSupport.match_for(centered_payload, centered.id)["excerpt"].as_s
      centered_excerpt.size.should eq(300)
      centered_excerpt.starts_with?("…").should be_true
      centered_excerpt.ends_with?("…").should be_true
      centered_excerpt.index("kwalign").should eq(150)

      head_payload = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("headterm")})
      head_excerpt = SessionsSearchSpecSupport.match_for(head_payload, head.id)["excerpt"].as_s
      head_excerpt.size.should eq(300)
      head_excerpt.starts_with?("headterm").should be_true
      head_excerpt.starts_with?("…").should be_false
      head_excerpt.ends_with?("…").should be_true

      short_payload = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("shortterm")})
      short_excerpt = SessionsSearchSpecSupport.match_for(short_payload, short.id)["excerpt"].as_s
      short_excerpt.should eq("shortterm only")
      short_excerpt.includes?("…").should be_false

      cjk_payload = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("北京开会")})
      cjk_excerpt = SessionsSearchSpecSupport.match_for(cjk_payload, cjk.id)["excerpt"].as_s
      cjk_excerpt.size.should eq(300)
      cjk_excerpt.includes?("北京开会").should be_true
      cjk_excerpt.starts_with?("…").should be_true
      cjk_excerpt.ends_with?("…").should be_true

      multi_payload = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("上海 secondterm")})
      multi_excerpt = SessionsSearchSpecSupport.match_for(multi_payload, multi.id)["excerpt"].as_s
      multi_excerpt.size.should eq(300)
      multi_excerpt.includes?("上海").should be_true
      multi_excerpt.index("上海").should eq(150)
    end
  end

  it "分页：truncated 表示当前页之后仍有命中，offset/limit 翻页无重无漏，indexed_through 取游标" do
    SessionsSearchSpecSupport.with_dual do |ipc, http, store, _dir|
      key = "agent:main:acc:email:pages"
      SessionsSearchSpecSupport.seed_session(store, key, "main", "user", "active")
      rows = Array.new(5) { |i| store.append_transcript(key, "user", "paginate item #{i}") }
      max_id = SessionsSearchSpecSupport.index_all(store)
      expected = rows.map(&.id).reverse!

      page1 = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"  => JSON::Any.new("paginate"),
        "limit"  => JSON::Any.new(2_i64),
        "offset" => JSON::Any.new(0_i64),
      })
      page1["truncated"].as_bool.should be_true
      page1["matches"].as_a.map(&.["cursor"].as_i64).should eq(expected[0, 2])
      page1["indexed_through"].as_i64.should eq(max_id)

      page2 = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"  => JSON::Any.new("paginate"),
        "limit"  => JSON::Any.new(2_i64),
        "offset" => JSON::Any.new(2_i64),
      })
      page2["truncated"].as_bool.should be_true
      page2["matches"].as_a.map(&.["cursor"].as_i64).should eq(expected[2, 2])

      page3 = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"  => JSON::Any.new("paginate"),
        "limit"  => JSON::Any.new(2_i64),
        "offset" => JSON::Any.new(4_i64),
      })
      page3["truncated"].as_bool.should be_false
      page3["matches"].as_a.map(&.["cursor"].as_i64).should eq([expected[4]])

      beyond = SessionsSearchSpecSupport.search_via_ipc(ipc, {
        "query"  => JSON::Any.new("paginate"),
        "limit"  => JSON::Any.new(2_i64),
        "offset" => JSON::Any.new(5_i64),
      })
      beyond["truncated"].as_bool.should be_false
      beyond["matches"].as_a.should be_empty

      # HTTP offset/limit 查询串经传输层转换后与 IPC 同形。
      http_res = SessionsSearchSpecSupport.http_get(http, "/api/v1/sessions.search",
        {"query" => "paginate", "limit" => "2", "offset" => "2"})
      http_res.status_code.should eq(200)
      JSON.parse(http_res.body).should eq(page2)

      # indexed_through 直接取 Store#transcript_search_cursor.id（不重算 MAX）。
      store.set_transcript_search_cursor(3_i64)
      lagging = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("paginate")})
      lagging["indexed_through"].as_i64.should eq(3)
      lagging["matches"].as_a.size.should eq(5)
    end
  end

  it "非法参数显式 400 / error_response（IPC 与 HTTP 同文案，不静默回退默认）" do
    SessionsSearchSpecSupport.with_dual do |ipc, http, _store, _dir|
      support = SessionsSearchSpecSupport
      empty = {} of String => String
      support.expect_dual_invalid(ipc, http, {} of String => JSON::Any, empty, "query is required")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("   ")}, {"query" => "   "}, "query must not be blank")
      long = "x" * 201
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new(long)}, {"query" => long}, "query must be at most 200 characters")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "limit" => JSON::Any.new(0_i64)},
        {"query" => "ok", "limit" => "0"}, "limit must be an integer between 1 and 100")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "limit" => JSON::Any.new(101_i64)},
        {"query" => "ok", "limit" => "101"}, "limit must be an integer between 1 and 100")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "limit" => JSON::Any.new("abc")},
        {"query" => "ok", "limit" => "abc"}, "limit must be an integer between 1 and 100")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "offset" => JSON::Any.new(-1_i64)},
        {"query" => "ok", "offset" => "-1"}, "offset must be a non-negative integer")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "offset" => JSON::Any.new("abc")},
        {"query" => "ok", "offset" => "abc"}, "offset must be a non-negative integer")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "session_key" => JSON::Any.new(" ")},
        {"query" => "ok", "session_key" => " "}, "session_key must not be blank")
      support.expect_dual_invalid(ipc, http,
        {"query" => JSON::Any.new("ok"), "agent_id" => JSON::Any.new(" ")},
        {"query" => "ok", "agent_id" => " "}, "agent_id must not be blank")

      # IPC 参数类型错误（HTTP 查询串无对应类型形态之外的非法类型）。
      type_cases = [
        {params: {"query" => JSON::Any.new(123_i64)} of String => JSON::Any, error: "query must be a string"},
        {params: {"query" => JSON::Any.new("ok"), "session_key" => JSON::Any.new(5_i64)} of String => JSON::Any,
         error:  "session_key must be a string"},
        {params: {"query" => JSON::Any.new("ok"), "agent_id" => JSON::Any.new(5_i64)} of String => JSON::Any,
         error:  "agent_id must be a string"},
        {params: {"query" => JSON::Any.new("ok"), "limit" => JSON::Any.new(1.5)} of String => JSON::Any,
         error:  "limit must be an integer between 1 and 100"},
        {params: {"query" => JSON::Any.new("ok"), "limit" => JSON::Any.new(true)} of String => JSON::Any,
         error:  "limit must be an integer between 1 and 100"},
        {params: {"query" => JSON::Any.new("ok"), "offset" => JSON::Any.new(1.5)} of String => JSON::Any,
         error:  "offset must be a non-negative integer"},
        {params: {"query" => JSON::Any.new("ok"), "offset" => JSON::Any.new(2_147_483_648_i64)} of String => JSON::Any,
         error:  "offset must be a non-negative integer"},
      ]
      type_cases.each do |type_case|
        params = type_case[:params]
        res = support.ipc_request(ipc.port, SessionsSearchSpecSupport::TOKEN,
          SessionsSearchSpecSupport::SEARCHED, params)
        res["ok"].as_bool.should be_false
        res["status"].as_i.should eq(400)
        res["error"].as_s.should contain(type_case[:error])
      end

      # 合法边界值不报错：limit=1/100、offset=0、200 字符查询、纯标点规范化后为空。
      [1_i64, 100_i64].each do |limit|
        payload = support.search_via_ipc(ipc, {
          "query" => JSON::Any.new("ok"), "limit" => JSON::Any.new(limit),
        })
        payload["matches"].as_a.should be_empty
      end
      exactly_200 = "x" * 200
      boundary = support.search_via_ipc(ipc, {"query" => JSON::Any.new(exactly_200)})
      boundary["query"].as_s.should eq(exactly_200)
      punctuation = support.search_via_ipc(ipc, {"query" => JSON::Any.new("。。。！？")})
      punctuation["matches"].as_a.should be_empty
      punctuation["truncated"].as_bool.should be_false
    end
  end

  it "认证：HTTP 无 token 401 / 错 token 401，IPC hello 无 token 拒绝" do
    SessionsSearchSpecSupport.with_dual do |ipc, http, _store, _dir|
      no_auth = SessionsSearchSpecSupport.http_get(http, "/api/v1/sessions.search",
        {"query" => "nebula"}, token: nil)
      no_auth.status_code.should eq(401)
      JSON.parse(no_auth.body)["error"].as_s.should eq("unauthorized")
      wrong = SessionsSearchSpecSupport.http_get(http, "/api/v1/sessions.search",
        {"query" => "nebula"}, token: "wrong")
      wrong.status_code.should eq(401)
      ipc_res = SessionsSearchSpecSupport.ipc_request(ipc.port, nil,
        SessionsSearchSpecSupport::SEARCHED, {"query" => JSON::Any.new("nebula")})
      ipc_res["ok"].as_bool.should be_false
      ipc_res["error"].as_s.should contain("requires an authenticated hello handshake")
      Sebas::Admin::Service::Commands.known?("sessions.search").should be_true
      Sebas::Admin::Service::Commands.auth_required?("sessions.search").should be_true
    end
  end

  it "只读：不落账本、不触发 transcript.appended、不修改任何表行" do
    SessionsSearchSpecSupport.with_dual do |ipc, http, store, _dir|
      key = "agent:main:acc:email:readonly"
      SessionsSearchSpecSupport.seed_session(store, key, "main", "user", "active")
      store.append_transcript(key, "user", "readonly nebula")
      SessionsSearchSpecSupport.index_all(store)
      appended = [] of String
      store.on_transcript_appended = ->(kind : String, _payload : Hash(String, JSON::Any)) { appended << kind }

      tables = %w[transcripts search sessions memos ledger]
      before = tables.map { |table| SessionsSearchSpecSupport.table_count(store, table) }
      before_cursor = store.memo_get("transcript_search_cursor")

      payload = SessionsSearchSpecSupport.search_via_ipc(ipc, {"query" => JSON::Any.new("nebula")})
      payload["matches"].as_a.size.should eq(1)
      response = SessionsSearchSpecSupport.http_get(http, "/api/v1/sessions.search", {"query" => "nebula"})
      response.status_code.should eq(200)

      after = tables.map { |table| SessionsSearchSpecSupport.table_count(store, table) }
      after.should eq(before)
      store.memo_get("transcript_search_cursor").should eq(before_cursor)
      appended.should be_empty
    end
  end
end
