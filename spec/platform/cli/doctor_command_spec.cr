# frozen_string_literal: true

# spec-external-ok: sebas doctor 分支用例（M12.5-WP5 #1059；本地临时目录 + 本地
# socket，无外部网络）。逐分支断言可判定退出码与 stdout JSON 报告；token 只报
# 存在与来源，任何分支不回显值。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "socket"
require "../../../src/sebas"

private def doc_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-doctor", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  Dir.mkdir_p(dir / "data" / "ipc")
  dir
end

private def doc_config(dir : Path) : Nil
  File.write(dir / "config.yaml", "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\nagents:\n  main: { model: fake/chat }\n")
end

private def doc_discovery(dir : Path, content : String) : Nil
  File.write(dir / "data" / "ipc" / "discovery.json", content)
end

private def doc_run(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def doc_with_env(dir : Path?, &)
  previous_home = ENV["SEBAS_HOME"]?
  previous_token = ENV["SEBAS_TOKEN"]?
  previous_discovery = ENV["SEBAS_DISCOVERY"]?
  if dir
    ENV["SEBAS_HOME"] = dir.to_s
  else
    ENV.delete("SEBAS_HOME")
  end
  ENV.delete("SEBAS_TOKEN")
  ENV.delete("SEBAS_DISCOVERY")
  begin
    yield
  ensure
    if previous_home
      ENV["SEBAS_HOME"] = previous_home
    else
      ENV.delete("SEBAS_HOME")
    end
    if previous_token
      ENV["SEBAS_TOKEN"] = previous_token
    else
      ENV.delete("SEBAS_TOKEN")
    end
    if previous_discovery
      ENV["SEBAS_DISCOVERY"] = previous_discovery
    else
      ENV.delete("SEBAS_DISCOVERY")
    end
  end
end

private def doc_check(code : Int32, output : String, name : String, expected_ok : Bool) : Hash(String, JSON::Any)
  payload = JSON.parse(output).as_h
  checks = payload["checks"].as_a
  entry_row = checks.find { |item| item.as_h["name"].as_s == name }
  entry_row = entry_row.should_not be_nil
  entry = entry_row.as_h
  entry["ok"].as_bool.should eq(expected_ok), "check #{name} ok=#{entry["ok"]} (expected #{expected_ok})"
  payload
end

private class DocEchoIpcServer
  getter port : Int32
  getter token : String

  def initialize(@token : String = "tok123")
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { accept_loop }
  end

  def close : Nil
    @server.close
  rescue
    nil
  end

  private def accept_loop : Nil
    loop do
      io = @server.accept
      spawn handle(io)
    rescue
      break
    end
  end

  private def handle(io : TCPSocket) : Nil
    io.sync = true
    io.gets
    io.puts JSON::Any.new({
      "type"     => JSON::Any.new("hello_ack"),
      "protocol" => JSON::Any.new("sebas.ipc"),
      "version"  => JSON::Any.new(1_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }).to_json
  ensure
    io.close rescue nil
  end

  def discovery_json : String
    JSON.build do |json|
      json.object do
        json.field "protocol", "sebas.ipc"
        json.field "version", 1
        json.field "transport", "tcp"
        json.field "host", "127.0.0.1"
        json.field "port", @port
        json.field "token", @token
      end
    end
  end
end

module Sebas
  module Platform
    module CLI
      describe "sebas doctor 分支（M12.5-WP5 #1059）" do
        it "help/未知选项/注册：doctor 进帮助与候选，未知 flag 退 2" do
          doc_with_env(nil) do
            code, output, _ = doc_run(["doctor", "--help"])
            code.should eq(0)
            output.should contain("usage: sebas doctor")
            CommandCatalog.known_command?("doctor").should be_true
            CommandCatalog.all_names.should contain("doctor")

            code, output, error_text = doc_run(["doctor", "--nope"])
            code.should eq(2)
            output.should eq("")
            JSON.parse(error_text)["exit"].as_i.should eq(2)
          end
        end

        it "无 SEBAS_HOME 与无 discovery：config 或 discovery 失败退 3，后继 skipped" do
          doc_with_env(nil) do
            code, output, error_text = doc_run(["doctor", "--json"])
            code.should eq(3)
            error_text.should eq("")
            payload = JSON.parse(output).as_h
            payload["ok"].as_bool.should be_false
            payload["checks"].as_a.map(&.as_h.["name"].as_s).should eq(
              %w[config discovery token gateway handshake])
          end
        end

        it "坏 JSON/协议不符退 3；无 token 退 4；不可达端口退 3；skipped 标记正确" do
          dir = doc_dir("matrix")
          doc_config(dir)
          doc_with_env(dir) do
            doc_discovery(dir, %({"bad json"))
            code, output, _ = doc_run(["doctor", "--json"])
            code.should eq(3)
            doc_check(code, output, "discovery", false)
            handshake_entry_row = JSON.parse(output).as_h["checks"].as_a.find { |item| item.as_h["name"].as_s == "handshake" }
            handshake_entry_row = handshake_entry_row.should_not be_nil
            handshake_entry_row.as_h["skipped"].as_bool.should be_true

            doc_discovery(dir, %({"protocol":"other","version":9,"host":"127.0.0.1","port":1,"token":"t"}))
            code, _, _ = doc_run(["doctor", "--json"])
            code.should eq(3)

            doc_discovery(dir, %({"protocol":"sebas.ipc","version":1,"host":"127.0.0.1","port":1}))
            code, output, _ = doc_run(["doctor", "--json"])
            code.should eq(4)
            token_entry_row = JSON.parse(output).as_h["checks"].as_a.find { |item| item.as_h["name"].as_s == "token" }
            token_entry_row = token_entry_row.should_not be_nil
            token_check = token_entry_row.as_h
            token_check["ok"].as_bool.should be_false
            token_check["detail"].as_s.should eq("token missing")

            # 可达性失败：占用后立即关闭的端口
            closed = TCPServer.new("127.0.0.1", 0)
            dead_port = closed.local_address.port
            closed.close
            doc_discovery(dir, %({"protocol":"sebas.ipc","version":1,"transport":"tcp","host":"127.0.0.1","port":#{dead_port},"token":"t"}))
            code, output, _ = doc_run(["doctor", "--json"])
            code.should eq(3)
            doc_check(code, output, "gateway", false)
            handshake_row = JSON.parse(output).as_h["checks"].as_a.find { |item| item.as_h["name"].as_s == "handshake" }
            handshake_row = handshake_row.should_not be_nil
            handshake = handshake_row.as_h
            handshake["skipped"].as_bool.should be_true
          end
          FileUtils.rm_rf(dir)
        end

        it "全过路径：本地回显 IPC 握手成功退 0 且 ok=true；token 不回显值" do
          server = DocEchoIpcServer.new
          dir = doc_dir("happy")
          doc_config(dir)
          doc_discovery(dir, server.discovery_json)
          doc_with_env(dir) do
            code, output, error_text = doc_run(["doctor", "--json"])
            code.should eq(0)
            error_text.should eq("")
            payload = JSON.parse(output).as_h
            payload["ok"].as_bool.should be_true
            payload["checks"].as_a.all? { |item| item.as_h["ok"].as_bool && !item.as_h["skipped"].as_bool }.should be_true
            token_entry_row = payload["checks"].as_a.find { |item| item.as_h["name"].as_s == "token" }
            token_entry_row = token_entry_row.should_not be_nil
            token_entry = token_entry_row.as_h
            token_entry["detail"].as_s.should contain("discovery")
            output.should_not contain(server.token)
            JSON.parse(output).as_h["ok"].should_not be_nil
          end
          server.close
          FileUtils.rm_rf(dir)
        end
      end
    end
  end
end
