require "json"
require "../../admin/tui/client"

# `sebas agents`（M11.2-WP3 #938）：Agent 管理面的 CLI 入口。
# 首版只提供 `agents import <path> [--dry-run]`：经 IPC 由运行中的 gateway
# 执行（路径由 gateway 本机读取）；HTTP 只接受内联 manifest，不读服务器路径。
module Sebas
  module Platform
    module CLI
      module AgentsCommand
        USAGE = "sebas agents import <path> [--dry-run]"

        def self.run(args : Array(String), data_dir : Path) : Int32
          sub = args.first?
          case sub
          when "import"
            run_import(args[1..], data_dir)
          else
            STDERR.puts "usage: #{USAGE}"
            1
          end
        end

        private def self.run_import(args : Array(String), data_dir : Path) : Int32
          dry_run = false
          path : String? = nil
          args.each do |arg|
            if arg == "--dry-run"
              dry_run = true
            elsif arg.starts_with?("-")
              STDERR.puts "usage: #{USAGE}"
              return 1
            elsif path.nil?
              path = arg
            else
              STDERR.puts "usage: #{USAGE}"
              return 1
            end
          end
          local = path
          unless local
            STDERR.puts "usage: #{USAGE}"
            return 1
          end
          discovery = data_dir / "ipc" / "discovery.json"
          unless File.exists?(discovery)
            STDERR.puts "gateway not running: #{discovery} missing; start `sebas gateway` first"
            return 1
          end
          payload = {
            "path"    => ::JSON::Any.new(Path[local].expand.to_s),
            "dry_run" => ::JSON::Any.new(dry_run),
          } of String => ::JSON::Any
          client = ::Sebas::Admin::TUI::Client.new(discovery)
          begin
            unless client.handshake
              STDERR.puts "gateway handshake failed (protocol mismatch?)"
              return 1
            end
            response = client.request("agents.import", payload)
            unless response
              STDERR.puts "no response for agents.import (gateway closed or timeout)"
              return 1
            end
            unless response["ok"]?.try(&.as_bool?)
              STDERR.puts "error: #{response["error"]?.try(&.as_s?) || "unknown"}"
              return 1
            end
            body = response["payload"]? || ::JSON::Any.new(nil)
            puts body.to_json
            0
          rescue ex : ::Exception
            STDERR.puts "gateway request failed: #{ex.message}"
            1
          ensure
            client.close
          end
        end
      end
    end
  end
end
