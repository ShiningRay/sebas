# spec-external-ok: 仅在临时目录与临时 SQLite 中验证管理面 memory.* 命令，不访问外部服务
require "spec"
require "file_utils"
require "http/client"
require "random/secure"
require "digest/sha256"
require "../../src/sebas"

class MemoryAdminFakeProvider < ::Sebas::Providers::Provider
  property on_complete : Proc(Array(::Sebas::Providers::Message), ::Sebas::Providers::Completion)

  def initialize(&block : Array(::Sebas::Providers::Message) -> ::Sebas::Providers::Completion)
    super("fake/memory-admin")
    @on_complete = block
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @on_complete.call(messages)
  end
end

module MemoryAdminSpecSupport
  CONFIG_YAML = <<-YAML
    gateway:
      memory:
        inject: { soul: 1234, memory: 567, user: 89 }
        consolidate: { window: 3, idle_after: 10m }
    agents:
      main:
        model: fake/chat
      writer:
        model: fake/chat
        memory:
          inject: { enabled: false, soul: 0 }
    YAML

  def self.config : ::Sebas::Platform::Config::Config
    ::Sebas::Platform::Config::Loader.from_content(CONFIG_YAML)
  end

  def self.write_params(agent_id : String, layer : String, content : String,
                        date : String? = nil,
                        expected_sha256 : String? = nil) : Hash(String, JSON::Any)
    params = {
      "agent_id" => JSON::Any.new(agent_id),
      "layer"    => JSON::Any.new(layer),
      "content"  => JSON::Any.new(content),
    }
    params["date"] = JSON::Any.new(date) if date
    params["expected_sha256"] = JSON::Any.new(expected_sha256) if expected_sha256
    params
  end

  def self.agent_params(agent_id : String) : Hash(String, JSON::Any)
    {"agent_id" => JSON::Any.new(agent_id)}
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

  def self.http_request(server : ::Sebas::Admin::HTTP::Server, method : String, path : String,
                        body : String? = nil, token : String? = "tok-mem") : ::HTTP::Client::Response
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    url = "http://127.0.0.1:#{server.port}#{path}"
    case method
    when "GET"  then HTTP::Client.get(url, headers: headers)
    when "POST" then HTTP::Client.post(url, headers: headers, body: body)
    else             raise "unsupported method #{method}"
    end
  end

  def self.with_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
    dir = Path[Dir.tempdir, "sebas-memory-admin-spec", Random::Secure.hex(5)]
    FileUtils.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    previous = ::Sebas::Platform::Config::CURRENT.get
    ::Sebas::Platform::Config::CURRENT.set(config)
    ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-mem") { {} of String => JSON::Any }
    channels = ::Sebas::Channels::Registry.new
    http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
      "127.0.0.1", 0, "token", "tok-mem") { {} of String => JSON::Any }
    http.commands = ipc.commands
    ipc.listen
    http.listen
    begin
      block.call(ipc, http, store, dir)
    ensure
      ::Sebas::Platform::Config::CURRENT.set(previous)
      http.close
      ipc.close
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  def self.expect_dual_error(ipc : ::Sebas::Admin::IPC::Server, http : ::Sebas::Admin::HTTP::Server,
                             command : String, http_method : String, path : String,
                             params : Hash(String, JSON::Any) = {} of String => JSON::Any,
                             status : Int32 = 400, fragment : String = "") : Nil
    ipc_res = ipc_request(ipc.port, "tok-mem", command, params)
    ipc_res["ok"].as_bool.should be_false
    ipc_res["status"].as_i.should eq(status)
    ipc_res["error"].as_s.should contain(fragment) unless fragment.empty?
    response = if http_method == "GET"
                 http_request(http, "GET", path)
               else
                 http_request(http, "POST", path, params.to_json)
               end
    response.status_code.should eq(status)
    JSON.parse(response.body)["error"].as_s.should eq(ipc_res["error"].as_s)
  end
end

describe "管理面 memory.* 命令（M11.3-WP5 #960，E17）" do
  it "E17 四命令 IPC 与 HTTP 同形（list / read / write / status）" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, store, dir|
      mem = ::Sebas::Agents::Memory::Store.new(dir / "agents" / "main")
      mem.write_soul("# main\n")
      mem.write_memory("old memory\n")
      mem.write_note("2026-12-23", "day before\n")
      mem.write_note("2026-12-24", "today note\n")
      ::Sebas::Agents::Memory::Notes.sync_agent(store, dir / "agents", "main").should eq(2)

      ipc_list = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.list",
        MemoryAdminSpecSupport.agent_params("main"))
      ipc_list["ok"].as_bool.should be_true
      http_list = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/memory.list?agent_id=main")
      http_list.status_code.should eq(200)
      JSON.parse(http_list.body).should eq(ipc_list["payload"])

      layers = ipc_list["payload"]["layers"].as_h
      layers.keys.sort!.should eq(%w[history memory note soul user])
      layers["soul"]["exists"].as_bool.should be_true
      layers["soul"]["bytes"].as_i64.should eq("# main\n".bytesize)
      layers["soul"]["lines"].as_i64.should eq(1)
      layers["soul"]["mtime"].as_s.should match(/^\d{4}-\d{2}-\d{2}T/)
      layers["user"]["exists"].as_bool.should be_false
      layers["user"]["bytes"].as_i64.should eq(0)
      layers["user"]["lines"].as_i64.should eq(0)
      layers["user"]["mtime"].raw.should be_nil
      layers["note"]["exists"].as_bool.should be_true
      layers["note"]["count"].as_i64.should eq(2)
      notes = ipc_list["payload"]["notes"].as_a
      notes.map(&.["date"].as_s).should eq(["2026-12-24", "2026-12-23"])

      read_params = {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("memory")}
      ipc_read = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.read", read_params)
      ipc_read["ok"].as_bool.should be_true
      http_read = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/memory.read?agent_id=main&layer=memory")
      http_read.status_code.should eq(200)
      JSON.parse(http_read.body).should eq(ipc_read["payload"])
      ipc_read["payload"]["content"].as_s.should eq("old memory\n")
      ipc_read["payload"]["exists"].as_bool.should be_true
      ipc_read["payload"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest("old memory\n"))

      write_params = MemoryAdminSpecSupport.write_params("main", "memory", "new memory\n")
      ipc_write = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", write_params)
      ipc_write["ok"].as_bool.should be_true
      http_write = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write", write_params.to_json)
      http_write.status_code.should eq(200)
      JSON.parse(http_write.body).should eq(ipc_write["payload"])
      receipt = ipc_write["payload"]
      receipt["bytes"].as_i64.should eq("new memory\n".bytesize)
      receipt["sha256"].as_s.should eq(Digest::SHA256.hexdigest("new memory\n"))
      receipt["filtered"].as_i64.should eq(0)
      receipt["filtered_categories"].as_a.should be_empty
      receipt["indexed"].as_bool.should be_false
      File.read(dir / "agents" / "main" / "MEMORY.md").should eq("new memory\n")

      ipc_status = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.status",
        MemoryAdminSpecSupport.agent_params("main"))
      ipc_status["ok"].as_bool.should be_true
      http_status = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/memory.status?agent_id=main")
      http_status.status_code.should eq(200)
      JSON.parse(http_status.body).should eq(ipc_status["payload"])
      status = ipc_status["payload"]
      status["inject"]["enabled"].as_bool.should be_true
      status["inject"]["soul"].as_i64.should eq(1234)
      status["inject"]["memory"].as_i64.should eq(567)
      status["inject"]["user"].as_i64.should eq(89)
      status["consolidate"]["window"].as_i64.should eq(3)
      status["consolidate"]["idle_after_seconds"].as_i64.should eq(600)
      status["consolidation"]["inflight"].as_bool.should be_false
      status["consolidation"]["cursor"].raw.should be_nil
      status["consolidation"]["last_result"].raw.should be_nil
      status["indexed_notes"].as_i64.should eq(2)
    end
  end

  it "memory.write 拒写 SOUL / HISTORY（403，IPC 与 HTTP 同语义，不写文件）" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, _store, dir|
      mem = ::Sebas::Agents::Memory::Store.new(dir / "agents" / "main")
      mem.write_soul("original soul\n")

      soul_params = MemoryAdminSpecSupport.write_params("main", "soul", "hacked soul")
      ipc_soul = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", soul_params)
      ipc_soul["ok"].as_bool.should be_false
      ipc_soul["status"].as_i.should eq(403)
      ipc_soul["error"].as_s.should contain("refuses layer 'soul'")
      http_soul = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write", soul_params.to_json)
      http_soul.status_code.should eq(403)
      JSON.parse(http_soul.body)["error"].as_s.should eq(ipc_soul["error"].as_s)
      File.read(dir / "agents" / "main" / "SOUL.md").should eq("original soul\n")

      history_params = MemoryAdminSpecSupport.write_params("main", "history", "forged history")
      ipc_history = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", history_params)
      ipc_history["ok"].as_bool.should be_false
      ipc_history["status"].as_i.should eq(403)
      ipc_history["error"].as_s.should contain("refuses layer 'history'")
      http_history = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write", history_params.to_json)
      http_history.status_code.should eq(403)
      JSON.parse(http_history.body)["error"].as_s.should eq(ipc_history["error"].as_s)
      File.exists?(dir / "agents" / "main" / "HISTORY.md").should be_false
    end
  end

  it "写 USER 过敏感过滤：回执报条数与类别、不回显内容；账本 memory.written 不含正文" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, store, dir|
      content = "偏好中文\napi_key=super-secret-token\n13912345678\n"
      params = MemoryAdminSpecSupport.write_params("main", "user", content)
      ipc_res = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", params)
      ipc_res["ok"].as_bool.should be_true
      http_res = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write", params.to_json)
      http_res.status_code.should eq(200)
      JSON.parse(http_res.body).should eq(ipc_res["payload"])
      receipt = ipc_res["payload"]
      receipt["filtered"].as_i64.should eq(2)
      receipt["filtered_categories"].as_a.map(&.as_s).sort!.should eq(["contact", "credential"])
      receipt["bytes"].as_i64.should eq("偏好中文\n".bytesize)
      receipt["sha256"].as_s.should eq(Digest::SHA256.hexdigest("偏好中文\n"))
      receipt.to_json.should_not contain("super-secret-token")
      receipt.to_json.should_not contain("13912345678")
      File.read(dir / "agents" / "main" / "USER.md").should eq("偏好中文\n")

      rows = store.ledger_replay("memory:main").select { |row| row.kind == "memory.written" }
      rows.size.should eq(2)
      payload = JSON.parse(rows.last.payload)
      payload["agent_id"].as_s.should eq("main")
      payload["layer"].as_s.should eq("user")
      payload["bytes"].as_i64.should eq("偏好中文\n".bytesize)
      rows.last.payload.should_not contain("偏好中文")
      rows.last.payload.should_not contain("super-secret-token")
      rows.last.payload.should_not contain("13912345678")
    end
  end

  it "写 note 落盘即索引（kind=note / key=<agent>:<date>），覆盖即更新索引并记账本" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, store, dir|
      params = MemoryAdminSpecSupport.write_params("main", "note", "alpha release plan", date: "2026-12-24")
      res = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", params)
      res["ok"].as_bool.should be_true
      res["payload"]["indexed"].as_bool.should be_true
      res["payload"]["date"].as_s.should eq("2026-12-24")
      File.read(dir / "agents" / "main" / "memory" / "2026-12-24.md").should eq("alpha release plan")
      store.memory_keys("note", "main:").should eq(["main:2026-12-24"])
      store.search_memory("alpha", kind: "note", owner_agent: "main").map(&.key).should eq(["main:2026-12-24"])

      overwrite = MemoryAdminSpecSupport.write_params("main", "note", "beta release plan", date: "2026-12-24")
      http_res = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write", overwrite.to_json)
      http_res.status_code.should eq(200)
      store.search_memory("alpha", kind: "note", owner_agent: "main").should be_empty
      store.search_memory("beta", kind: "note", owner_agent: "main").map(&.key).should eq(["main:2026-12-24"])

      status = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.status",
        MemoryAdminSpecSupport.agent_params("main"))
      status["payload"]["indexed_notes"].as_i64.should eq(1)

      rows = store.ledger_replay("memory:main").select { |row| row.kind == "memory.written" }
      rows.size.should eq(2)
      payload = JSON.parse(rows.first.payload)
      payload["layer"].as_s.should eq("note")
      payload["date"].as_s.should eq("2026-12-24")
      rows.first.payload.should_not contain("alpha")
      rows.first.payload.should_not contain("beta")
    end
  end

  it "expected_sha256 冲突回 409（IPC 与 HTTP 同语义），匹配才写" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, _store, dir|
      mem = ::Sebas::Agents::Memory::Store.new(dir / "agents" / "main")
      mem.write_memory("manual edit\n")
      sha = Digest::SHA256.hexdigest("manual edit\n")

      conflict = MemoryAdminSpecSupport.write_params("main", "memory", "from admin\n",
        expected_sha256: "0" * 64)
      ipc_res = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", conflict)
      ipc_res["ok"].as_bool.should be_false
      ipc_res["status"].as_i.should eq(409)
      http_res = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write", conflict.to_json)
      http_res.status_code.should eq(409)
      JSON.parse(http_res.body)["error"].as_s.should eq(ipc_res["error"].as_s)
      File.read(dir / "agents" / "main" / "MEMORY.md").should eq("manual edit\n")

      matching = MemoryAdminSpecSupport.write_params("main", "memory", "from admin\n", expected_sha256: sha)
      ok_res = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.write", matching)
      ok_res["ok"].as_bool.should be_true
      ok_res["payload"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest("from admin\n"))
      File.read(dir / "agents" / "main" / "MEMORY.md").should eq("from admin\n")
    end
  end

  it "缺失层 read 返回空且不建文件；非法 agent / 层名 / 日期 / 内容被拒（IPC 与 HTTP 同语义）" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, _store, dir|
      read = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.read",
        {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("user")})
      read["ok"].as_bool.should be_true
      payload = read["payload"]
      payload["exists"].as_bool.should be_false
      payload["content"].as_s.should eq("")
      payload["bytes"].as_i64.should eq(0)
      payload["sha256"].as_s.should eq(Digest::SHA256.hexdigest(""))
      Dir.exists?(dir / "agents" / "main").should be_false
      http_read = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/memory.read?agent_id=main&layer=user")
      http_read.status_code.should eq(200)
      JSON.parse(http_read.body).should eq(payload)

      support = MemoryAdminSpecSupport
      support.expect_dual_error(ipc, http, "memory.list", "GET", "/api/v1/memory.list?agent_id=BadAgent",
        support.agent_params("BadAgent"), 400, "invalid agent_id")
      support.expect_dual_error(ipc, http, "memory.list", "GET", "/api/v1/memory.list?agent_id=ghost",
        support.agent_params("ghost"), 404, "not_found: agent 'ghost'")
      support.expect_dual_error(ipc, http, "memory.read", "GET", "/api/v1/memory.read?agent_id=main&layer=bogus",
        {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("bogus")}, 400, "unknown memory layer")
      support.expect_dual_error(ipc, http, "memory.read", "GET", "/api/v1/memory.read?agent_id=main&layer=note",
        {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("note")}, 400, "date is required for note layer")
      support.expect_dual_error(ipc, http, "memory.read", "GET",
        "/api/v1/memory.read?agent_id=main&layer=note&date=2026-02-30",
        {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("note"),
         "date" => JSON::Any.new("2026-02-30")}, 400, "invalid note date")
      support.expect_dual_error(ipc, http, "memory.read", "GET",
        "/api/v1/memory.read?agent_id=main&layer=memory&date=2026-12-24",
        {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("memory"),
         "date" => JSON::Any.new("2026-12-24")}, 400, "date is only valid for the note layer")
      support.expect_dual_error(ipc, http, "memory.write", "POST", "/api/v1/memory.write",
        {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("memory")}, 400, "content is required")
      support.expect_dual_error(ipc, http, "memory.write", "POST", "/api/v1/memory.write",
        support.write_params("main", "bogus", "x"), 400, "unknown memory layer")
      support.expect_dual_error(ipc, http, "memory.write", "POST", "/api/v1/memory.write",
        support.write_params("main", "note", "x"), 400, "date is required for note layer")
      support.expect_dual_error(ipc, http, "memory.write", "POST", "/api/v1/memory.write",
        support.write_params("main", "note", "x", date: "2026-02-30"), 400, "invalid note date")
      support.expect_dual_error(ipc, http, "memory.write", "POST", "/api/v1/memory.write",
        support.write_params("ghost", "memory", "x"), 404, "not_found: agent 'ghost'")
    end
  end

  it "memory.* 读写命令要求认证（HTTP 401 / IPC hello token）" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, _store, dir|
      ["memory.list?agent_id=main", "memory.read?agent_id=main&layer=memory",
       "memory.status?agent_id=main"].each do |suffix|
        response = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/#{suffix}", token: nil)
        response.status_code.should eq(401)
      end
      write_res = MemoryAdminSpecSupport.http_request(http, "POST", "/api/v1/memory.write",
        MemoryAdminSpecSupport.write_params("main", "memory", "nope").to_json, token: nil)
      write_res.status_code.should eq(401)
      File.exists?(dir / "agents" / "main" / "MEMORY.md").should be_false

      ["memory.list", "memory.status"].each do |command|
        ipc_res = MemoryAdminSpecSupport.ipc_request(ipc.port, nil, command,
          MemoryAdminSpecSupport.agent_params("main"))
        ipc_res["ok"].as_bool.should be_false
        ipc_res["error"].as_s.should contain("requires an authenticated hello handshake")
      end
      ipc_write = MemoryAdminSpecSupport.ipc_request(ipc.port, nil, "memory.write",
        MemoryAdminSpecSupport.write_params("main", "memory", "nope"))
      ipc_write["ok"].as_bool.should be_false
      ipc_write["error"].as_s.should contain("requires an authenticated hello handshake")
      File.exists?(dir / "agents" / "main" / "MEMORY.md").should be_false
    end
  end

  it "memory.status 汇总 memo 游标 / 上次时间 / 结果与 agent 级生效配置" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, store, _dir|
      store.memo_replace("memory:consolidate:main:cursor", "42")
      store.memo_replace("memory:consolidate:main:at", "2026-12-24T08:00:00Z")
      store.memo_replace("memory:consolidate:main:blocked_after", "40")
      store.ledger_append("memory:main", "memory.consolidation_failed",
        %({"agent_id":"main","reason":"provider_failed","from_id":10,"to_id":40,"messages":5,"duration_ms":12}))
      store.ledger_append("memory:main", "memory.consolidated",
        %({"agent_id":"main","from_id":40,"to_id":42,"messages":2,"duration_ms":7}))

      res = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.status",
        MemoryAdminSpecSupport.agent_params("main"))
      res["ok"].as_bool.should be_true
      payload = res["payload"]
      consolidation = payload["consolidation"]
      consolidation["cursor"].as_i64.should eq(42)
      consolidation["last_at"].as_s.should eq("2026-12-24T08:00:00Z")
      consolidation["blocked_after"].as_i64.should eq(40)
      last = consolidation["last_result"]
      last["kind"].as_s.should eq("memory.consolidated")
      last["outcome"].as_s.should eq("success")
      last["from_id"].as_i64.should eq(40)
      last["to_id"].as_i64.should eq(42)
      last["messages"].as_i64.should eq(2)
      last["duration_ms"].as_i64.should eq(7)

      writer = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.status",
        MemoryAdminSpecSupport.agent_params("writer"))
      writer["ok"].as_bool.should be_true
      inject = writer["payload"]["inject"]
      inject["enabled"].as_bool.should be_false
      inject["soul"].as_i64.should eq(0)
      inject["memory"].as_i64.should eq(567)
      inject["user"].as_i64.should eq(89)

      http_res = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/memory.status?agent_id=main")
      http_res.status_code.should eq(200)
      JSON.parse(http_res.body).should eq(payload)
    end
  end

  it "memory.status 反映 consolidator 在途状态与最近一次巩固结果" do
    MemoryAdminSpecSupport.with_dual do |_ipc, _http, store, dir|
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
      session = "agent:main:acc:email:peer"
      lifecycle.touch(session, "main", "user")
      observed_inflight = false
      provider = MemoryAdminFakeProvider.new do |_messages|
        result = ::Sebas::Admin::Service::MemoryService.new(store, dir / "agents")
          .status({"agent_id" => JSON::Any.new("main")})
        observed_inflight = result.payload.try(&.["consolidation"]["inflight"].as_bool) || false
        ::Sebas::Providers::Completion.new(%({"memory":"consolidated memory","user":"consolidated user"}), nil)
      end
      consolidator = ::Sebas::Agents::Memory::MemoryConsolidator.new(
        store, lifecycle, dir / "agents",
        ->(_agent_id : String) { provider.as(::Sebas::Providers::Provider) })
      consolidator.consolidate_agent("main").should be_false
      store.append_transcript(session, "user", "u1")
      store.append_transcript(session, "agent", "a1")
      store.append_transcript(session, "user", "u2")
      consolidator.consolidate_agent("main").should be_true
      observed_inflight.should be_true

      after = ::Sebas::Admin::Service::MemoryService.new(store, dir / "agents")
        .status({"agent_id" => JSON::Any.new("main")})
      after_payload = after.payload || raise "no status payload"
      after_payload["consolidation"]["inflight"].as_bool.should be_false
      after_payload["consolidation"]["cursor"].as_i64.should eq(3)
      after_payload["consolidation"]["last_result"]["kind"].as_s.should eq("memory.consolidated")
      after_payload["consolidation"]["last_result"]["outcome"].as_s.should eq("success")
      after_payload["consolidation"]["last_result"]["messages"].as_i64.should eq(3)
      File.read(dir / "agents" / "main" / "MEMORY.md").should eq("consolidated memory")
    end
  end

  it "memory.entries.list：列 memory.save / note 索引条目、query 搜索与 agent 归属过滤，IPC/HTTP 同形" do
    MemoryAdminSpecSupport.with_dual do |ipc, http, store, _dir|
      store.index_memory("memory", "alpha-key", "alpha body")
      store.index_memory("memory", "beta-key", "beta body")
      store.index_memory("note", "main:2026-12-24", "main note")
      store.index_memory("note", "writer:2026-12-24", "writer note")
      store.index_memory("session", "agent:main:chat:1", "session body")

      listed = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.entries.list",
        MemoryAdminSpecSupport.agent_params("main"))
      listed["ok"].as_bool.should be_true
      payload = listed["payload"]
      payload["total"].as_i64.should eq(3)
      payload["truncated"].as_bool.should be_false
      keys = payload["entries"].as_a.map(&.["key"].as_s)
      keys.should contain("alpha-key")
      keys.should contain("beta-key")
      keys.should contain("main:2026-12-24")
      keys.should_not contain("writer:2026-12-24")
      keys.should_not contain("agent:main:chat:1")

      http_res = MemoryAdminSpecSupport.http_request(http, "GET", "/api/v1/memory.entries.list?agent_id=main")
      http_res.status_code.should eq(200)
      JSON.parse(http_res.body).should eq(payload)

      searched = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.entries.list",
        {"agent_id" => JSON::Any.new("main"), "query" => JSON::Any.new("alpha")})
      searched["payload"]["total"].as_i64.should eq(1)
      searched["payload"]["entries"].as_a.map(&.["key"].as_s).should eq(["alpha-key"])

      memories = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.entries.list",
        {"agent_id" => JSON::Any.new("main"), "kind" => JSON::Any.new("memory")})
      memories["payload"]["total"].as_i64.should eq(2)

      paged = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.entries.list",
        {"agent_id" => JSON::Any.new("main"), "limit" => JSON::Any.new(2)})
      paged["payload"]["total"].as_i64.should eq(3)
      paged["payload"]["truncated"].as_bool.should be_true
      paged["payload"]["entries"].as_a.size.should eq(2)
      next_page = MemoryAdminSpecSupport.ipc_request(ipc.port, "tok-mem", "memory.entries.list",
        {"agent_id" => JSON::Any.new("main"), "limit" => JSON::Any.new(2), "offset" => JSON::Any.new(2)})
      next_page["payload"]["entries"].as_a.size.should eq(1)
      next_page["payload"]["truncated"].as_bool.should be_false

      MemoryAdminSpecSupport.expect_dual_error(ipc, http, "memory.entries.list", "GET",
        "/api/v1/memory.entries.list?agent_id=main&kind=session",
        {"agent_id" => JSON::Any.new("main"), "kind" => JSON::Any.new("session")},
        400, "kind=session")
      MemoryAdminSpecSupport.expect_dual_error(ipc, http, "memory.entries.list", "GET",
        "/api/v1/memory.entries.list?agent_id=ghost",
        MemoryAdminSpecSupport.agent_params("ghost"), status: 404, fragment: "not_found")
      MemoryAdminSpecSupport.expect_dual_error(ipc, http, "memory.entries.list", "GET",
        "/api/v1/memory.entries.list", status: 400, fragment: "agent_id")
    end
  end
end
