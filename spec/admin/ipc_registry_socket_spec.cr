# spec-external-ok: 全部本机回环临时端口 TCPSocket 测试，零外部网络请求（#1136）。
require "spec"
require "json"
require "socket"
require "file_utils"
require "../../src/admin/ipc/server"
require "../../src/platform/store/store"

# #1136：M10.1 命令 registry 在真实 IPC socket 上的分发与认证闸回归。
# 刻意全部走真实 TCP socket 帧（不直调 ipc.commands.call），防止服务层直调假覆盖。

private def ipc_reg_open_socket(port : Int32, token : String?) : TCPSocket
  socket = TCPSocket.new("127.0.0.1", port)
  socket.sync = true
  socket.read_timeout = 5.seconds
  hello = Hash(String, JSON::Any).new
  hello["type"] = JSON::Any.new("hello")
  hello["protocol"] = JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL)
  hello["version"] = JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64)
  hello["caps"] = JSON::Any.new([] of JSON::Any)
  hello["token"] = JSON::Any.new(token) if token
  socket.puts(JSON::Any.new(hello).to_json)
  ack_line = socket.gets || raise "missing handshake ack"
  ack = JSON.parse(ack_line)
  raise "handshake failed: #{ack_line}" unless ack["type"]?.try(&.as_s?) == "hello_ack"
  socket
end

private def ipc_reg_call(socket : TCPSocket, type : String, id : String,
                         params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
  frame = params.dup
  frame["type"] = JSON::Any.new(type)
  frame["id"] = JSON::Any.new(id)
  socket.puts(JSON::Any.new(frame).to_json)
  line = socket.gets || raise "connection closed waiting for #{type} (#{id})"
  JSON.parse(line)
end

describe "IPC socket REGISTRY 单源分派与认证（#1136）" do
  it "认证 hello 后全部 REGISTRY 命令经真实 socket 可达 handler，不再落 unknown command" do
    store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-ipc-reg-#{Random::Secure.hex(4)}.db"])
    data_dir = Path[Dir.tempdir, "sebas-ipc-reg-dir-#{Random::Secure.hex(4)}"]
    server = ::Sebas::Admin::IPC::Server.new(store, data_dir, port: 0, token: "tok-reg-1136") { {} of String => JSON::Any }
    server.listen
    begin
      socket = ipc_reg_open_socket(server.port, "tok-reg-1136")
      commands = ::Sebas::Admin::Service::Commands::COMMANDS
      commands.size.should be >= 67
      commands.each_with_index do |name, idx|
        reply = ipc_reg_call(socket, name, "r-#{idx}")
        reply["type"]?.try(&.as_s?).should eq("response")
        reply["id"]?.try(&.as_s?).should eq("r-#{idx}")
        err_text = reply["error"]?.try(&.as_s?)
        (err_text == "unknown command: #{name}").should be_false
      end
      socket.close
    ensure
      server.close
      store.close
    end
  end

  it "原缺口代表命令（workflows.create/get 等）经 socket 到达服务层并回带 status 的业务结果" do
    store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-ipc-reg2-#{Random::Secure.hex(4)}.db"])
    data_dir = Path[Dir.tempdir, "sebas-ipc-reg2-dir-#{Random::Secure.hex(4)}"]
    server = ::Sebas::Admin::IPC::Server.new(store, data_dir, port: 0, token: "tok-reg-1136") { {} of String => JSON::Any }
    server.listen
    begin
      socket = ipc_reg_open_socket(server.port, "tok-reg-1136")
      yaml_source = "id: wf-socket-probe\ndescription: socket probe\nenabled: false\ntrigger:\n  type: cron\n  schedule: \"*/5 * * * *\"\nactions: []\n"
      create_reply = ipc_reg_call(socket, "workflows.create", "wf-1",
        {"source" => JSON::Any.new(yaml_source)})
      create_reply["ok"].as_bool.should be_false
      create_reply["status"].as_i.should eq(501) # workflow_writer 未装配 → 501（证明已到达服务层，而非路由兜底）
      create_reply["error"].as_s.should_not eq("unknown command: workflows.create")

      get_reply = ipc_reg_call(socket, "workflows.get", "wf-2", {"id" => JSON::Any.new("nonexistent")})
      get_reply["error"]?.try(&.as_s?).should_not eq("unknown command: workflows.get")

      list_reply = ipc_reg_call(socket, "models.list", "m-1",
        {"provider" => JSON::Any.new("nonexistent")})
      list_reply["error"]?.try(&.as_s?).should_not eq("unknown command: models.list")
      socket.close
    ensure
      server.close
      store.close
    end
  end

  it "无 token hello 的真实 socket 上，认证口径与 auth_required? 完全一致（仅 anonymous 项放行）" do
    store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-ipc-reg3-#{Random::Secure.hex(4)}.db"])
    data_dir = Path[Dir.tempdir, "sebas-ipc-reg3-dir-#{Random::Secure.hex(4)}"]
    server = ::Sebas::Admin::IPC::Server.new(store, data_dir, port: 0, token: "tok-reg-1136") { {} of String => JSON::Any }
    server.listen
    begin
      socket = ipc_reg_open_socket(server.port, nil)
      anon_names = [] of String
      ::Sebas::Admin::Service::Commands::REGISTRY.definitions.each_with_index do |definition, idx|
        name = definition.name
        reply = ipc_reg_call(socket, name, "anon-#{idx}")
        if ::Sebas::Admin::Service::Commands.auth_required?(name)
          reply["ok"].as_bool.should be_false
          # 空参数在过认证闸前就被拦截（错误为认证文案而非参数校验文案）
          reply["error"].as_s.should eq("#{name} requires an authenticated hello handshake")
        else
          anon_names << name
          reply["ok"].as_bool.should be_true
        end
      end
      anon_names.should eq(["sessions.list"])
      socket.close
    ensure
      server.close
      store.close
    end
  end

  it "未知命令在 socket 上仍回 unknown command，非 REGISTRY 专有帧不受影响" do
    store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-ipc-reg4-#{Random::Secure.hex(4)}.db"])
    data_dir = Path[Dir.tempdir, "sebas-ipc-reg4-dir-#{Random::Secure.hex(4)}"]
    server = ::Sebas::Admin::IPC::Server.new(store, data_dir, port: 0, token: "tok-reg-1136") { {} of String => JSON::Any }
    server.listen
    begin
      socket = ipc_reg_open_socket(server.port, "tok-reg-1136")
      unknown = ipc_reg_call(socket, "zz.does.not.exist", "u-1")
      unknown["ok"].as_bool.should be_false
      unknown["error"].as_s.should eq("unknown command: zz.does.not.exist")

      slash = ipc_reg_call(socket, "commands.list", "s-1")
      slash["ok"].as_bool.should be_true
      slash["payload"]["commands"].as_a.size.should be > 0

      ping = ipc_reg_call(socket, "ping", "p-1")
      ping["ok"].as_bool.should be_true
      socket.close
    ensure
      server.close
      store.close
    end
  end

  it "dispatch 遗留 case 中不含任何 REGISTRY 命令名（静态防第二份路由权威）" do
    source_path = Path[__DIR__, "../../src/admin/ipc/server.cr"]
    lines = File.read(source_path).lines
    in_case = false
    case_literals = [] of String
    lines.each do |line|
      if line.includes?("private def legacy_dispatch")
        in_case = true
        next
      end
      if in_case
        break if line.includes?("private def commands_list_response")
        if line.lstrip.starts_with?("when ") || line =~ /^\s{12,}"[a-z]/
          line.scan(/"([a-z][a-z0-9_.-]+)"/) do |match|
            case_literals << match[1]
          end
        end
      end
    end
    case_literals.should_not be_empty
    overlap = case_literals.select { |lit| ::Sebas::Admin::Service::Commands.known?(lit) }
    overlap.should be_empty
  end
end
