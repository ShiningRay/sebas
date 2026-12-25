# ameba:disable Lint/SpecFilename
require "spec"
require "file_utils"
require "json"
require "yaml"
require "../../../src/platform/config/schema"
require "../../../src/platform/store/store"
require "../../../src/tools/registry"
require "../../../src/mcp/client/runtime_snapshot"

module Wp2Helpers
  extend self

  class FakeBin
    @@wp2 : String?
    @@legacy : String?

    def self.wp2 : String
      @@wp2 ||= compile("wp2_fake_server.cr", "wp2_mcp_fake")
    end

    def self.legacy : String
      @@legacy ||= compile("../../support/mcp_fake_server.cr", "legacy_mcp_fake")
    end

    private def self.compile(relative : String, prefix : String) : String
      source = File.expand_path(relative, __DIR__)
      bin = File.join(Dir.tempdir, "#{prefix}_#{Process.pid}")
      return bin if File.exists?(bin)
      output = IO::Memory.new
      status = Process.run("crystal", ["build", "--no-debug", "-o", bin, source],
        output: output, error: output)
      unless status.success?
        raise "编译 MCP fake server 失败: #{output}"
      end
      bin
    end
  end

  def wait_until(timeout : Time::Span = 5.seconds, &block : -> Bool) : Bool
    deadline = Time.instant + timeout
    while Time.instant < deadline
      return true if block.call
      sleep 25.milliseconds
    end
    block.call
  end

  def mcp_config(yaml : String) : ::Sebas::Platform::Config::McpConfig
    ::Sebas::Platform::Config::McpConfig.from_yaml(yaml)
  end

  def stdio_yaml(command : String, args : Array(String),
                 extra : String = "") : String
    quoted_args = args.map(&.to_json).join(", ")
    <<-YAML
      servers:
        srv:
          transport: stdio
          command: #{command.to_json}
          args: [#{quoted_args}]
          timeout_ms: 5000
          idle_timeout_ms: 0
          max_concurrent_calls: 2
      #{extra}
      YAML
  end

  def ctx(dir : Path, store : ::Sebas::Platform::Store::Store? = nil) : {::Sebas::Tools::ToolContext, ::Sebas::Platform::Store::Store}
    FileUtils.mkdir_p(dir)
    actual_store = store || ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    ctx = ::Sebas::Tools::ToolContext.new("agent:main:s:e:p", "main", "evt", actual_store)
    {ctx, actual_store}
  end

  def args(json : String = "{}") : JSON::Any
    JSON.parse(json)
  end
end
