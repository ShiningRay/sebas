require "json"
require "../../admin/tui/client"

# `sebas mcp servers`（M12-WP3 #1018，契约 mcp-client-wiring.md §8.2）：
# 只读查询当前 generation 的 MCP server 状态。经既有 IPC client 调共享服务，
# 不直读 SQLite、不打印配置凭据/环境值；未连接 gateway 时明确报 unavailable。
module Sebas
  module Platform
    module CLI
      module McpServersCommand
        USAGE = <<-TEXT
          用法：
            sebas mcp servers list
            sebas mcp servers get <server_id>
          TEXT

        def self.run(args : Array(String), data_dir : Path,
                     stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
          sub = args.first?
          case sub
          when "list"
            return usage_error(stderr) unless args.size == 1
            request_servers(data_dir, "mcp.servers.list", {} of String => ::JSON::Any, stdout, stderr) do |payload|
              render_servers_list(payload)
            end
          when "get"
            return usage_error(stderr) unless args.size == 2
            server_id = args[1]
            return usage_error(stderr) if server_id.starts_with?("-")
            payload = {"server_id" => ::JSON::Any.new(server_id)} of String => ::JSON::Any
            request_servers(data_dir, "mcp.servers.get", payload, stdout, stderr) do |body|
              render_server(body)
            end
          when nil, "help", "--help", "-h"
            stdout.puts USAGE
            0
          else
            usage_error(stderr)
          end
        end

        def self.render_servers_list(payload : ::JSON::Any) : String
          hash = payload.as_h?
          return "unavailable: invalid mcp.servers.list payload" unless hash
          servers = hash["servers"]?.try(&.as_a?)
          return "unavailable: invalid mcp.servers.list payload" unless servers
          generation = display(hash["generation"]?)
          return "MCP servers: none configured (generation=#{generation})" if servers.empty?

          lines = ["MCP servers: generation=#{generation}"]
          servers.each do |item|
            entry = item.as_h?
            next unless entry
            lines << [
              "server_id=#{display(entry["server_id"]?)}",
              "state=#{display(entry["state"]?)}",
              "transport=#{display(entry["transport"]?)}",
              "enabled=#{display(entry["enabled"]?)}",
              "protocol_version=#{display(entry["protocol_version"]?)}",
              "latency_ms=#{display(entry["latency_ms"]?)}",
              "generation=#{display(entry["generation"]?)}",
              "tools=#{display(entry["tool_count"]?)}",
              "resources=#{display(entry["resource_count"]?)}",
              "templates=#{display(entry["template_count"]?)}",
              "prompts=#{display(entry["prompt_count"]?)}",
              "last_error=#{display(entry["last_error"]?)}",
            ].join('\t')
          end
          lines.join('\n')
        end

        def self.render_server(payload : ::JSON::Any) : String
          hash = payload.as_h?
          return "unavailable: invalid mcp.servers.get payload" unless hash
          lines = [
            "server_id: #{display(hash["server_id"]?)}",
            "state: #{display(hash["state"]?)}",
            "transport: #{display(hash["transport"]?)}",
            "enabled: #{display(hash["enabled"]?)}",
            "protocol_version: #{display(hash["protocol_version"]?)}",
            "latency_ms: #{display(hash["latency_ms"]?)}",
            "generation: #{display(hash["generation"]?)}",
            "reconnect_attempts: #{display(hash["reconnect_attempts"]?)}",
            "catalog: tools=#{display(hash["tool_count"]?)} resources=#{display(hash["resource_count"]?)} " \
            "templates=#{display(hash["template_count"]?)} prompts=#{display(hash["prompt_count"]?)}",
            "last_error: #{display(hash["last_error"]?)}",
          ]
          lines << format_config(hash["config"]?)
          lines << format_discovery_errors(hash["discovery_errors"]?)
          lines.join('\n')
        end

        private def self.format_config(config : ::JSON::Any?) : String
          entry = config.try(&.as_h?)
          return "config: unavailable" unless entry
          auth = entry["auth"]?.try(&.as_h?)
          auth_text = if auth
                        "mode=#{display(auth["mode"]?)} scopes=#{display(auth["scopes"]?)}"
                      else
                        "none"
                      end
          "config: transport=#{display(entry["transport"]?)} enabled=#{display(entry["enabled"]?)} " \
          "tool_policy=#{display(entry["tool_policy"]?)} timeout_ms=#{display(entry["timeout_ms"]?)} " \
          "max_concurrent_calls=#{display(entry["max_concurrent_calls"]?)} " \
          "max_response_bytes=#{display(entry["max_response_bytes"]?)} " \
          "idle_timeout_ms=#{display(entry["idle_timeout_ms"]?)} auth=#{auth_text}"
        end

        private def self.format_discovery_errors(errors : ::JSON::Any?) : String
          list = errors.try(&.as_a?)
          return "discovery_errors: none" if list.nil? || list.empty?
          lines = ["discovery_errors: #{list.size}"]
          list.each { |item| lines << "  - #{display(item)}" }
          lines.join('\n')
        end

        private def self.request_servers(data_dir : Path, command : String,
                                         payload : Hash(String, ::JSON::Any),
                                         stdout : IO, stderr : IO,
                                         &renderer : ::JSON::Any -> String) : Int32
          discovery = data_dir / "ipc" / "discovery.json"
          unless File.exists?(discovery)
            stderr.puts "unavailable: gateway not running (#{discovery} missing); start `sebas gateway` first"
            return 1
          end
          client = ::Sebas::Admin::TUI::Client.new(discovery)
          begin
            unless client.handshake
              stderr.puts "unavailable: gateway handshake failed (protocol mismatch?)"
              return 1
            end
            response = client.request(command, payload)
            unless response
              stderr.puts "unavailable: no response for #{command} (gateway closed or timeout)"
              return 1
            end
            unless response["ok"]?.try(&.as_bool?)
              error = response["error"]?.try(&.as_s?) || "unknown error"
              stderr.puts "error: #{error}"
              return 1
            end
            body = response["payload"]? || ::JSON::Any.new(nil)
            stdout.puts renderer.call(body)
            0
          rescue ex : ::Exception
            stderr.puts "unavailable: gateway request failed: #{ex.message}"
            1
          ensure
            client.close
          end
        end

        private def self.display(value : ::JSON::Any?, default : String = "unknown") : String
          return default if value.nil?
          raw = value.raw
          case raw
          when Nil     then default
          when String  then sanitize_display(raw)
          when Bool    then raw ? "true" : "false"
          when Int64   then raw.to_s
          when Float64 then raw.to_s
          else              sanitize_display(value.to_json, 200)
          end
        end

        private def self.sanitize_display(text : String, limit : Int32 = 300) : String
          cleaned = text.gsub(/[\r\n\t]+/, " ").strip
          cleaned = cleaned[0, limit] + "…" if cleaned.size > limit
          cleaned
        end

        private def self.usage_error(stderr : IO) : Int32
          stderr.puts "usage: #{USAGE}"
          1
        end
      end
    end
  end
end
