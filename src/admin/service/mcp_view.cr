require "digest/sha256"
require "json"
require "set"
require "../../mcp/client/runtime_snapshot"
require "../../mcp/bridge/annotations"
require "../../mcp/bridge/naming"
require "../../mcp/bridge/tool_bridge"
require "../../platform/config/schema"
require "../../tools/registry"
require "../../tools/view_projection"
require "./result"

# MCP Client 只读管理视图（M12-WP3 #1018，契约 mcp-client-wiring.md §8.1）。
#
# 四命令共用同一实现，IPC 与 HTTP 只做传输适配：
# - mcp.servers.list / mcp.servers.get 读当前 RuntimeSnapshot 的只读状态；
# - mcp.bridge.tools.list 读当前 generation 的桥接投影（可见条目 + 有界隐藏原因）；
# - mcp.calls.get 读 Manager 有界内存调用记录，不另建历史副本。
# 不打开 SQLite、不读取 vault、不因读取主动连接远端；配置文件仅输出安全白名单摘要，
# 不返回 env / URL / token_ref / 凭据或完整正文。
module Sebas
  module Admin
    module Service
      class McpView
        def initialize(@runtime_provider : Proc(::Sebas::Mcp::Client::RuntimeSnapshot?),
                       @reserved_names_provider : Proc(Set(String)) = -> { Set(String).new })
        end

        def servers_list(params : Hash(String, JSON::Any)) : Result
          snapshot = runtime
          return Result.unavailable("mcp runtime unavailable") unless snapshot
          servers = snapshot.statuses.map { |status| JSON::Any.new(status.to_h) }
          Result.ok({
            "generation" => JSON::Any.new(snapshot.generation),
            "servers"    => JSON::Any.new(servers),
          })
        end

        def servers_get(params : Hash(String, JSON::Any)) : Result
          server_id = required_param(params, "server_id")
          return server_id if server_id.is_a?(Result)
          snapshot = runtime
          return Result.unavailable("mcp runtime unavailable") unless snapshot
          status = snapshot.server_status(server_id)
          return Result.failure("not_found: mcp server #{server_id}", 404) unless status
          payload = status.to_h
          payload["config"] = JSON::Any.new(safe_config(snapshot.config.servers[server_id]?))
          Result.ok(payload)
        end

        def bridge_tools_list(params : Hash(String, JSON::Any)) : Result
          filter = optional_param(params, "server_id")
          return filter if filter.is_a?(Result)
          snapshot = runtime
          return Result.unavailable("mcp runtime unavailable") unless snapshot
          if filter && snapshot.server_status(filter).nil?
            return Result.failure("not_found: mcp server #{filter}", 404)
          end
          Result.ok({
            "generation" => JSON::Any.new(snapshot.generation),
            "tools"      => JSON::Any.new(bridge_tools(snapshot, filter)),
          })
        end

        def calls_get(params : Hash(String, JSON::Any)) : Result
          request_id = required_param(params, "request_id")
          return request_id if request_id.is_a?(Result)
          snapshot = runtime
          return Result.unavailable("mcp runtime unavailable") unless snapshot
          record = snapshot.call_record(request_id)
          return Result.failure("not_found: mcp call #{request_id}", 404) unless record
          Result.ok(call_payload(record))
        end

        private def runtime : ::Sebas::Mcp::Client::RuntimeSnapshot?
          @runtime_provider.call
        end

        private def required_param(params : Hash(String, JSON::Any), key : String) : String | Result
          raw = params[key]?
          return Result.invalid("#{key} is required") if raw.nil?
          value = raw.as_s?
          return Result.invalid("#{key} must be a non-empty string") if value.nil? || value.strip.empty?
          value
        end

        private def optional_param(params : Hash(String, JSON::Any), key : String) : String? | Result
          return unless params.has_key?(key)
          value = params[key].as_s?
          return Result.invalid("#{key} must be a non-empty string") if value.nil? || value.strip.empty?
          value
        end

        # 安全配置摘要白名单：只给预算/策略/传输/授权模式，不含 env、URL、token_ref、args 或命令。
        private def safe_config(cfg : ::Sebas::Platform::Config::McpClientServerConfig?) : Hash(String, JSON::Any)?
          return unless cfg
          auth = cfg.auth
          auth_summary = if auth
                           {
                             "configured" => JSON::Any.new(true),
                             "mode"       => JSON::Any.new(auth.mode),
                             "scopes"     => JSON::Any.new(auth.scopes.map { |scope| JSON::Any.new(scope) }),
                           } of String => JSON::Any
                         end
          {
            "transport"            => JSON::Any.new(cfg.transport),
            "enabled"              => JSON::Any.new(cfg.enabled?),
            "tool_policy"          => JSON::Any.new(cfg.tool_policy),
            "timeout_ms"           => JSON::Any.new(cfg.timeout_ms),
            "max_concurrent_calls" => JSON::Any.new(cfg.max_concurrent_calls),
            "max_response_bytes"   => JSON::Any.new(cfg.max_response_bytes),
            "idle_timeout_ms"      => cfg.transport == "stdio" ? JSON::Any.new(cfg.idle_timeout_ms) : JSON::Any.new(nil),
            "auth"                 => auth.nil? ? JSON::Any.new(nil) : JSON::Any.new(auth_summary),
          }
        end

        private def call_payload(record : ::Sebas::Mcp::Client::CallRecord) : Hash(String, JSON::Any)
          summary = {
            "category"  => JSON::Any.new(record.category),
            "bytes"     => JSON::Any.new(record.bytes),
            "digest"    => JSON::Any.new(record.digest),
            "truncated" => JSON::Any.new(record.truncated?),
          } of String => JSON::Any
          {
            "request_id"  => JSON::Any.new(record.request_id),
            "server_id"   => JSON::Any.new(record.server_id),
            "tool"        => JSON::Any.new(record.tool),
            "generation"  => JSON::Any.new(record.generation),
            "status"      => JSON::Any.new(record.status),
            "started_at"  => JSON::Any.new(record.started_at.to_rfc3339),
            "duration_ms" => JSON::Any.new(record.duration_ms),
            "error_code"  => JSON::Any.new(record.error_code),
            "summary"     => JSON::Any.new(summary),
          } of String => JSON::Any
        end

        private def bridge_tools(snapshot : ::Sebas::Mcp::Client::RuntimeSnapshot,
                                 filter : String?) : Array(JSON::Any)
          entries = [] of Hash(String, JSON::Any)
          seen = Set(String).new
          statuses = snapshot.statuses
          projected = snapshot.projected_tools(@reserved_names_provider.call)
          projected.each do |tool|
            server_id = tool_server_id(tool, statuses)
            next if filter && server_id != filter
            entries << projected_entry(tool, server_id)
            seen.add(tool.name)
          end

          statuses.each do |status|
            next if filter && status.server_id != filter
            hidden_errors = snapshot.discovery_errors(status.server_id).select { |message| hidden_tool_error?(message) }
            next if hidden_errors.empty?
            remotes = snapshot.remote_tools(status.server_id)
            hidden_errors.each do |message|
              entry = hidden_entry(status.server_id, message, remotes, seen)
              next unless entry
              entries << entry
              seen.add(entry["name"].as_s)
            end
          end

          entries.sort_by! { |entry| {entry["name"].as_s, entry["server_id"]?.try(&.as_s?) || ""} }
          entries.map { |entry| JSON::Any.new(entry) }
        end

        private def projected_entry(tool : ::Sebas::Tools::Tool, server_id : String?) : Hash(String, JSON::Any)
          remote = tool.as?(::Sebas::Mcp::Bridge::McpTool)
          approval_required = tool.side_effect == ::Sebas::Tools::SideEffect::Irreversible
          schema = remote ? summarize_schema(remote.input_schema) : generic_schema
          {
            "name"              => JSON::Any.new(tool.name),
            "server_id"         => JSON::Any.new(server_id),
            "remote_name"       => JSON::Any.new(remote.try(&.remote_name) || derived_remote_name(tool.name, server_id)),
            "kind"              => JSON::Any.new(remote ? "remote" : "generic"),
            "source"            => JSON::Any.new("mcp"),
            "risk"              => JSON::Any.new(tool.risk.to_s.downcase),
            "replay"            => JSON::Any.new(tool.replay.to_s.downcase),
            "side_effect"       => JSON::Any.new(::Sebas::Tools::ViewProjection.wire_side_effect(tool.side_effect)),
            "approval_required" => JSON::Any.new(approval_required),
            "approval_policy"   => JSON::Any.new(approval_required ? "required" : "none"),
            "schema_summary"    => JSON::Any.new(schema),
            "visible"           => JSON::Any.new(true),
            "excluded_reason"   => JSON::Any.new(nil),
          } of String => JSON::Any
        end

        private def hidden_entry(server_id : String, message : String,
                                 remotes : Array(::Sebas::Mcp::Bridge::RemoteTool),
                                 seen : Set(String)) : Hash(String, JSON::Any)?
          reason, remote_name, name = classify_hidden_error(server_id, message)
          return if name.nil? || seen.includes?(name)
          remote = find_remote(remotes, remote_name)
          policy = remote.try { |item| ::Sebas::Mcp::Bridge::ToolPolicy.resolve(item.annotations, ::Sebas::Mcp::Bridge::HostOverride.new) }
          approval_required = policy.try(&.approval_required)
          schema = remote ? summarize_schema(remote.tool.input_schema) : empty_schema
          {
            "name"              => JSON::Any.new(name),
            "server_id"         => JSON::Any.new(server_id),
            "remote_name"       => JSON::Any.new(remote_name),
            "kind"              => JSON::Any.new("remote"),
            "source"            => JSON::Any.new("mcp"),
            "risk"              => JSON::Any.new(policy.try(&.risk.to_s.downcase)),
            "replay"            => JSON::Any.new(policy.try(&.replay.to_s.downcase)),
            "side_effect"       => JSON::Any.new(::Sebas::Tools::ViewProjection.wire_side_effect(policy.try(&.side_effect))),
            "approval_required" => JSON::Any.new(approval_required),
            "approval_policy"   => JSON::Any.new(policy ? (approval_required ? "required" : "none") : nil),
            "schema_summary"    => JSON::Any.new(schema),
            "visible"           => JSON::Any.new(false),
            "excluded_reason"   => JSON::Any.new(reason),
          } of String => JSON::Any
        end

        private def hidden_tool_error?(message : String) : Bool
          message.starts_with?("tool ") || message.starts_with?("duplicate tool name: ") ||
            message.starts_with?("tool name conflict: ")
        end

        private def classify_hidden_error(server_id : String, message : String) : {String, String, String?}
          if message.starts_with?("tool name conflict: ")
            name = message["tool name conflict: ".size..].strip
            remote_name = remote_name_from_qualified(server_id, name)
            {"conflict", remote_name, name.empty? ? nil : name}
          elsif message.starts_with?("duplicate tool name: ")
            remote_name = message["duplicate tool name: ".size..].strip
            {"duplicate", remote_name, remote_name.empty? ? nil : "mcp.#{server_id}.#{remote_name}"}
          elsif message.starts_with?("tool ")
            rest = message["tool ".size..]
            split = rest.index(": ")
            if split
              remote_name = rest[0...split].strip
              lower = message.downcase
              reason = if lower.includes?("schema")
                         "invalid_schema"
                       elsif lower.includes?("name")
                         "naming"
                       else
                         "invalid"
                       end
              {reason, remote_name, remote_name.empty? ? nil : "mcp.#{server_id}.#{remote_name}"}
            else
              {"invalid", rest.strip, nil}
            end
          else
            {"hidden", "", nil}
          end
        end

        private def find_remote(remotes : Array(::Sebas::Mcp::Bridge::RemoteTool),
                                name : String) : ::Sebas::Mcp::Bridge::RemoteTool?
          remotes.find { |remote| remote.tool.name == name }
        end

        private def remote_name_from_qualified(server_id : String, name : String) : String
          prefix = "mcp.#{server_id}."
          name.starts_with?(prefix) ? name[prefix.size..] : name
        end

        private def tool_server_id(tool : ::Sebas::Tools::Tool,
                                   statuses : Array(::Sebas::Mcp::Client::ServerStatus)) : String?
          if remote = tool.as?(::Sebas::Mcp::Bridge::McpTool)
            return remote.server_id
          end
          matches = statuses.map(&.server_id).select { |id| tool.name.starts_with?("mcp.#{id}.") }
          matches.max_by?(&.size)
        end

        private def derived_remote_name(name : String, server_id : String?) : String
          return name unless server_id
          prefix = "mcp.#{server_id}."
          name.starts_with?(prefix) ? name[prefix.size..] : name
        end

        private def generic_schema : Hash(String, JSON::Any)
          {
            "type"           => JSON::Any.new("generic"),
            "properties"     => JSON::Any.new([] of JSON::Any),
            "required"       => JSON::Any.new([] of JSON::Any),
            "property_count" => JSON::Any.new(0_i64),
            "bytes"          => JSON::Any.new(0_i64),
            "digest"         => JSON::Any.new(""),
          } of String => JSON::Any
        end

        private def summarize_schema(schema : JSON::Any?) : Hash(String, JSON::Any)
          table = schema.try(&.as_h?)
          return empty_schema unless table
          props_hash = table["properties"]?.try(&.as_h?)
          props = if props_hash
                    props_hash.keys.sort!.first(64).map { |key| JSON::Any.new(sanitize_token(key, 80)) }
                  else
                    [] of JSON::Any
                  end
          req_values = (table["required"]?.try(&.as_a?) || [] of JSON::Any).compact_map(&.as_s?)
          req_values.uniq!
          req_values.sort!
          req = req_values.first(64).map { |item| JSON::Any.new(sanitize_token(item, 80)) }
          type = table["type"]?.try(&.as_s?).try { |value| sanitize_token(value, 40) }
          raw = schema.to_json
          digest = Digest::SHA256.hexdigest(raw)
          {
            "type"           => JSON::Any.new(type),
            "properties"     => JSON::Any.new(props),
            "required"       => JSON::Any.new(req),
            "property_count" => JSON::Any.new(props_hash.nil? ? 0_i64 : props_hash.size.to_i64),
            "bytes"          => JSON::Any.new(raw.bytesize.to_i64),
            "digest"         => JSON::Any.new("sha256:#{digest}"),
          } of String => JSON::Any
        end

        private def empty_schema : Hash(String, JSON::Any)
          {
            "type"           => JSON::Any.new(nil),
            "properties"     => JSON::Any.new(nil),
            "required"       => JSON::Any.new(nil),
            "property_count" => JSON::Any.new(nil),
            "bytes"          => JSON::Any.new(nil),
            "digest"         => JSON::Any.new(nil),
          } of String => JSON::Any
        end

        private def sanitize_token(value : String, limit : Int32) : String
          text = value.gsub(/[\r\n\t]+/, " ").strip
          text = text[0, limit] + "…" if text.size > limit
          text
        end
      end
    end
  end
end
