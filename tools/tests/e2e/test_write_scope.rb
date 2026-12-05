# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"
require_relative "../support/repo_paths"

# 写作用域规则（提案 §4）的入口级验证：
#   - 默认 `collection_path`/`calendar_id` 里必须含 e2e/test；
#   - iCloud 这类不透明 UUID 路径，允许用 `collection_name`（显示名）声明，
#     用例侧再与远端 displayname 逐字核对（Crystal 侧，见 e2e/cases/caldav_spec.cr）；
#   - 两条都不含 e2e/test 时必须退出 2，且错误消息把两个字段都点出来。
class WriteScopeTest < Minitest::Test
  SCRIPT = File.join(RepoPaths::ROOT, "e2e", "bin", "run")

  def test_uuid_path_with_test_display_name_is_allowed
    with_config("caldav" => caldav_section(
      collection_path: "/1950452061/calendars/702bbb2a-6cf1-4e65-a601-daca778ce846/",
      collection_name: "e2e-test",
      allow_write: true
    )) do |path|
      status, out, err = run_dry(path)
      assert_equal 0, status, "collection_name 含 e2e 时应放行：#{out}#{err}"
      assert_includes out, "allow_write=true"
    end
  end

  def test_uuid_path_without_marker_is_rejected_and_names_both_fields
    with_config("caldav" => caldav_section(
      collection_path: "/1950452061/calendars/702bbb2a-6cf1-4e65-a601-daca778ce846/",
      collection_name: "prod-calendar",
      allow_write: true
    )) do |path|
      status, out, err = run_dry(path)
      assert_equal 2, status, "路径与显示名都不含 e2e/test 时必须拒绝：#{out}#{err}"
      combined = out + err
      assert_includes combined, "collection_path"
      assert_includes combined, "collection_name"
      assert_includes combined, "e2e/test"
    end
  end

  def test_path_marker_alone_is_still_enough
    with_config("caldav" => caldav_section(
      collection_path: "/dav/e2e/work/",
      collection_name: "",
      allow_write: true
    )) do |path|
      status, out, err = run_dry(path)
      assert_equal 0, status, "路径含 e2e 时不需要显示名：#{out}#{err}"
    end
  end

  def test_non_caldav_provider_has_no_name_escape_hatch
    with_config("google" => google_section(calendar_id: "prod@example.com", allow_write: true)) do |path|
      status, out, err = run_dry(path)
      assert_equal 2, status, "google 没有 collection_name 白名单：#{out}#{err}"
      refute_includes out + err, "collection_name"
    end
  end

  private

  def caldav_section(collection_path:, collection_name:, allow_write:)
    {
      "enabled" => true,
      "base_url" => "https://caldav.example.invalid/",
      "username_env" => "SEBAS_E2E_CALDAV_USER",
      "password_env" => "SEBAS_E2E_CALDAV_PASS",
      "collection_path" => collection_path,
      "allow_write" => allow_write
    }.tap { |section| section["collection_name"] = collection_name unless collection_name.empty? }
  end

  def google_section(calendar_id:, allow_write:)
    {
      "enabled" => true,
      "calendar_id" => calendar_id,
      "client_id_env" => "SEBAS_E2E_GOOGLE_CLIENT_ID",
      "client_secret_env" => "SEBAS_E2E_GOOGLE_CLIENT_SECRET",
      "refresh_token_env" => "SEBAS_E2E_GOOGLE_REFRESH_TOKEN",
      "allow_write" => allow_write
    }
  end

  def with_config(sections)
    Dir.mktmpdir("sebas-e2e-scope-") do |dir|
      path = File.join(dir, "config.yaml")
      File.write(path, YAML.dump(sections))
      yield path
    end
  end

  def run_dry(config_path)
    env = {
      "PATH" => ENV.fetch("PATH", ""),
      "SEBAS_E2E_CALDAV_USER" => "probe-user",
      "SEBAS_E2E_CALDAV_PASS" => "probe-pass",
      "SEBAS_E2E_GOOGLE_CLIENT_ID" => "probe-id",
      "SEBAS_E2E_GOOGLE_CLIENT_SECRET" => "probe-secret",
      "SEBAS_E2E_GOOGLE_REFRESH_TOKEN" => "probe-refresh"
    }
    out, err, status = Open3.capture3(env, "ruby", SCRIPT, "--config", config_path, "--dry-run")
    [status.exitstatus, out, err]
  end
end
