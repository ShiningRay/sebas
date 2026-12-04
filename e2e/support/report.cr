# e2e 报告（M6.9-WP1 #533）
#
# 与 `e2e/bin/run --report` 同 schema（提案 §7：schema: 1 手写、不进 git）。
# 用例侧只记计数与短 id；凭据、完整邮箱、事件标题原文一律不进报告。
require "json"
require "time"
require "./redact"

module E2E
  class Report
    SCHEMA = 1

    getter providers = [] of ProviderResult
    getter started_at : Time
    getter config_path : String
    getter git_rev : String

    record ProviderResult,
      name : String,
      enabled : Bool,
      cases : Int32,
      passed : Int32,
      failed : Int32,
      errors : Int32,
      skipped : Array(String),
      notes : Array(String)

    def initialize(@config_path : String, @git_rev : String = "unknown", @started_at : Time = Time.utc)
    end

    # 用例侧登记结果；notes 会先过 Redact.scrub。
    def add(name : String, cases : Int32, passed : Int32, failed : Int32, errors : Int32 = 0,
            skipped : Array(String) = [] of String, notes : Array(String) = [] of String) : Nil
      @providers << ProviderResult.new(
        name: name,
        enabled: true,
        cases: cases,
        passed: passed,
        failed: failed,
        errors: errors,
        skipped: skipped,
        notes: notes.map { |note| Redact.scrub(note) },
      )
    end

    def exit_code : Int32
      @providers.any? { |result| result.failed.positive? || result.errors.positive? } ? 1 : 0
    end

    def to_json_build : String
      JSON.build do |json|
        json.object do
          json.field "schema", SCHEMA
          json.field "git_rev", @git_rev
          json.field "started_at", @started_at.to_s("%Y-%m-%dT%H:%M:%SZ")
          json.field "duration_ms", ((Time.utc - @started_at).total_milliseconds).round.to_i
          json.field "config_path", @config_path
          json.field "providers" do
            json.array do
              @providers.each do |provider|
                json.object do
                  json.field "name", provider.name
                  json.field "enabled", provider.enabled
                  json.field "cases", provider.cases
                  json.field "passed", provider.passed
                  json.field "failed", provider.failed
                  json.field "errors", provider.errors
                  json.field "skipped" do
                    json.array { provider.skipped.each { |item| json.string item } }
                  end
                  json.field "notes" do
                    json.array { provider.notes.each { |item| json.string item } }
                  end
                end
              end
            end
          end
          json.field "redactions" do
            json.array do
              json.string "tokens"
              json.string "credentials"
              json.string "emails"
            end
          end
          json.field "exit_code", exit_code
        end
      end
    end

    def write(path : String) : String
      dir = File.dirname(path)
      Dir.mkdir_p(dir) unless Dir.exists?(dir)
      File.write(path, to_json_build + "\n", encoding: "UTF-8")
      path
    end
  end
end
