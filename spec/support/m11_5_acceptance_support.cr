# frozen_string_literal: true

# M11.5 独立验收（#976）公共夹具：隔离临时目录、临时 SQLite、管理面 IPC/HTTP 双端、
# Gateway 装载实例与可推进单调时钟。仅在临时目录与本地回环运行，不访问外部网络。

require "file_utils"
require "json"
require "http/client"
require "random/secure"
require "uri"
require "log/spec"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/platform/config/loader"
require "../../src/providers/fake_provider"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/sessions/search/transcript_indexer"
require "./gateway_spec_helper"

# Linux spec 二进制链接属性：同 M11.3/M11.4/M11.7 验收夹具，取消默认 -rdynamic
# 导出，避免验收 spec 增长后 ld.so 版本表越界报 xmlFree 假性链接错误。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M115NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

class M115Clock
  property instant : ::Time::Instant

  def initialize
    @instant = ::Time.instant
  end

  def now : ::Time::Instant
    @instant
  end

  def advance(span : ::Time::Span) : Nil
    @instant += span
  end
end

module M115Acc
  extend self

  TOKEN = "tok-m115"

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M115NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m115-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.mkdir_p(dir)
    dir
  end

  def unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
    raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
    value
  end

  def new_store(tag : String) : ::Sebas::Platform::Store::Store
    dir = tmp_dir(tag)
    ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  end

  def with_store(tag : String, &block : ::Sebas::Platform::Store::Store -> Nil) : Nil
    dir = tmp_dir(tag)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    begin
      block.call(store)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  def ctx(store : ::Sebas::Platform::Store::Store,
          key : String = "agent:main:acc1:email:peer") : ::Sebas::Tools::ToolContext
    ::Sebas::Tools::ToolContext.new(key, "acc1", "evt-m115", store)
  end

  def args(query : String, limit : Int32? = nil, session_key : String? = nil,
           kind : String? = nil) : JSON::Any
    hash = {} of String => JSON::Any
    hash["query"] = JSON::Any.new(query)
    hash["limit"] = JSON::Any.new(limit.to_i64) if limit
    hash["session_key"] = JSON::Any.new(session_key) if session_key
    hash["kind"] = JSON::Any.new(kind) if kind
    JSON::Any.new(hash)
  end

  def append(store : ::Sebas::Platform::Store::Store, key : String, role : String, content : String,
             source : ::Sebas::Platform::Bus::MessageSource? = nil) : ::Sebas::Platform::Store::TranscriptRow
    store.append_transcript(key, role, content, source: source)
  end

  def index_all(store : ::Sebas::Platform::Store::Store) : Int64
    indexer = ::Sebas::Sessions::Search::TranscriptIndexer.new(store, inter_batch_delay: 0.milliseconds)
    indexer.drain
    store.transcript_search_cursor.id
  end

  def search_ids(store : ::Sebas::Platform::Store::Store, query : String,
                 session_key : String? = nil, agent_id : String? = nil,
                 limit : Int32 = 20) : Array(Int64)
    match = ::Sebas::Platform::Store::SearchText.to_match(query)
    store.search_transcripts(match, session_key: session_key, agent_id: agent_id, limit: limit).map(&.id)
  end

  def wait_until(seconds : ::Time::Span = 5.seconds, &condition : -> Bool) : Bool
    deadline = ::Time.instant + seconds
    until ::Time.instant > deadline
      return true if condition.call
      sleep 20.milliseconds
    end
    condition.call
  end

  def gateway_yaml : String
    gw_random_port_yaml + "\n" + <<-YAML
      channels:
        email:
          accounts:
            - id: test-acc
              platform: 127.0.0.1
              receive: imap-idle
              smtp: { port: 2525, tls: none }
              credentials: { user: me@example.com, password: p }
      agents:
        main:
          model: fake/main
          compaction:
            idle: { enabled: false }
            token: { enabled: false }
      bindings:
        - { channel: email, account: test-acc, peer: "*", agent: main }
      YAML
  end

  def with_gateway(tag : String, seed : (::Sebas::Platform::Store::Store -> Nil)? = nil,
                   reloadable : Bool = false,
                   auto_shutdown : Bool = true,
                   &block : ::Sebas::Platform::CLI::Gateway, Path -> Nil) : Nil
    dir = tmp_dir(tag)
    if seed
      seed_store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      begin
        seed.call(seed_store)
      ensure
        seed_store.close
      end
    end
    config_path = dir / "config.yaml"
    File.write(config_path, gateway_yaml) if reloadable
    previous = ::Sebas::Platform::Config::CURRENT.get
    config = ::Sebas::Platform::Config::Loader.from_content(gateway_yaml)
    gw = ::Sebas::Platform::CLI::Gateway.new(config, dir, reloadable ? config_path.to_s : "") do |agent, _key|
      ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"]).as(::Sebas::Providers::Provider)
    end
    begin
      block.call(gw, dir)
    ensure
      gw.shutdown if auto_shutdown
      ::Sebas::Platform::Config::CURRENT.set(previous.as(::Sebas::Platform::Config::Config))
      FileUtils.rm_rf(dir)
    end
  end

  def with_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
    dir = tmp_dir("dual")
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

  def ipc_request(port : Int32, token : String?, type : String,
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

  def http_get(server : ::Sebas::Admin::HTTP::Server, path : String,
               params : Hash(String, String) = {} of String => String,
               token : String? = TOKEN) : ::HTTP::Client::Response
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    query = params.map { |key, value| "#{URI.encode_www_form(key)}=#{URI.encode_www_form(value)}" }.join("&")
    url = "http://127.0.0.1:#{server.port}#{path}"
    url += "?#{query}" unless query.empty?
    HTTP::Client.get(url, headers: headers)
  end

  def search_via_ipc(ipc : ::Sebas::Admin::IPC::Server,
                     params : Hash(String, JSON::Any)) : JSON::Any
    response = ipc_request(ipc.port, TOKEN, "sessions.search", params)
    response["ok"].as_bool.should be_true
    payload = response["payload"]
    payload.should_not be_nil
    payload
  end

  def expect_dual_invalid(ipc : ::Sebas::Admin::IPC::Server, http : ::Sebas::Admin::HTTP::Server,
                          ipc_params : Hash(String, JSON::Any),
                          http_params : Hash(String, String),
                          fragment : String) : Nil
    response = ipc_request(ipc.port, TOKEN, "sessions.search", ipc_params)
    response["ok"].as_bool.should be_false
    response["status"].as_i.should eq(400)
    response["error"].as_s.should contain(fragment)
    http_response = http_get(http, "/api/v1/sessions.search", http_params)
    http_response.status_code.should eq(400)
    JSON.parse(http_response.body)["error"].as_s.should eq(response["error"].as_s)
  end

  def match_for(payload : JSON::Any, cursor : Int64) : JSON::Any
    payload["matches"].as_a.each do |match|
      return match if match["cursor"].as_i64 == cursor
    end
    raise "sessions.search match cursor=#{cursor} not found"
  end

  def seed_session(store : ::Sebas::Platform::Store::Store, key : String, agent_id : String,
                   kind : String, status : String) : Nil
    store.db.exec(
      "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
      "VALUES (?, ?, ?, ?, '2026-12-24T00:00:00Z', '2026-12-24T00:00:00Z')",
      key, agent_id, kind, status)
  end

  def table_count(store : ::Sebas::Platform::Store::Store, table : String) : Int64
    store.db.query_one("SELECT COUNT(*) FROM #{table}", as: Int64)
  end

  def transcript_index_count(store : ::Sebas::Platform::Store::Store) : Int64
    store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64)
  end

  def duplicate_index_count(store : ::Sebas::Platform::Store::Store) : Int64
    store.db.query_one(
      "SELECT COUNT(*) FROM (SELECT key FROM search WHERE kind = 'session' GROUP BY key HAVING COUNT(*) > 1)",
      as: Int64)
  end

  def seed_raw_transcript(conn : ::DB::Connection, key : String, role : String, content : String,
                          created_at : String = "2026-12-24T00:00:00Z") : Nil
    conn.exec(
      "INSERT INTO transcripts (session_key, role, content, created_at) VALUES (?, ?, ?, ?)",
      key, role, content, created_at)
  end
end
