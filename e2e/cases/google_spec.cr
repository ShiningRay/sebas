# Google Calendar 真机 e2e（M6.9-WP3 #535，tag: google）
#
# 只读：不提供任何写路径（PUT/POST/PATCH/DELETE）。OAuth 用配置里的 refresh_token
# 换 access token（配置只存环境变量名，见 e2e/config.example.yaml）。
#
# 顶层不发请求、不读配置；运行 id 与 token 都在首次使用时才生成。
require "spec"
require "random/secure"
require "uri"
require "../support/e2e"
require "../support/http"
require "../support/oauth"
require "../support/stage"
require "../../src/orchestration/calendar/google_calendar_adapter"

module GoogleContext
  extend self

  def run_id : String
    "e2e-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}-#{Random::Secure.hex(4)}"
  end

  class_getter provider : E2E::Provider do
    E2E::Env.require_ready!("google")
  end

  class_getter http : E2E::Http do
    E2E::Http.new(E2E::Env.config.max_api_calls)
  end

  class_getter access_token : String do
    E2E::OAuth.google_access_token(provider, http)
  end

  class_getter adapter : Cal::GoogleCalendarAdapter do
    Cal::GoogleCalendarAdapter.new(bearer_token: access_token, transport: http)
  end

  class_getter collections : Array(Cal::CollectionDescriptor) do
    adapter.list_collections("e2e")
  end

  class_getter calendar : Cal::CollectionDescriptor do
    wanted = provider["calendar_id"].strip
    found = collections.find { |candidate| candidate.collection_id == wanted }
    if found.nil?
      raise E2E::ConfigError.new("google.calendar_id 未出现在 calendarList 中（检查日历是否共享给测试账号）")
    end
    found
  end

  class_getter scope : Cal::SyncScope do
    Cal::SyncScope.new(cursor_scope: "google:#{calendar.collection_id}")
  end

  class_property initial_resource_ids : Array(String) = [] of String
  class_property sync_cursor : Cal::SyncCursor? = nil

  # 全量拉取：follow nextPageToken 直到末页，末页才有 nextSyncToken。
  def fetch_all : {Array(Cal::MirrorResourceDraft), Array(Cal::ItemSyncError), Cal::SyncCursor?}
    items = [] of Cal::MirrorResourceDraft
    errors = [] of Cal::ItemSyncError
    page = adapter.fetch_page(calendar, scope)
    loop do
      items.concat(page.items)
      errors.concat(page.item_errors)
      if token = page.next_page_token
        page = adapter.fetch_page(calendar, scope, token)
      else
        return {items, errors, page.final_cursor}
      end
    end
  end
end

GOOGLE_REPORT = E2E::StageLog.new("google")

describe "google e2e（真机，tag: google）" do
  it "阶段 1：list_collections 找到配置里的 calendar_id", tags: "google" do
    GOOGLE_REPORT.stage do
      collections = GoogleContext.collections
      collections.size.should be > 0
      GoogleContext.calendar.collection_id.should eq(GoogleContext.provider["calendar_id"].strip)
    end
  end

  it "阶段 2：probe_capabilities 声明 incremental_cursor 与 vevent_read_mirror 支持", tags: "google" do
    GOOGLE_REPORT.stage do
      matrix = GoogleContext.adapter.probe_capabilities(GoogleContext.calendar)
      matrix.incremental_cursor.should eq(Cal::CapabilitySupport::Supported)
      matrix.vevent_read_mirror.should eq(Cal::CapabilitySupport::Supported)
    end
  end

  it "阶段 3：fetch_page 全量，末页拿到 sync token", tags: "google" do
    GOOGLE_REPORT.stage do
      items, errors, cursor = GoogleContext.fetch_all
      errors.should be_empty
      cursor.nil?.should be_false
      GoogleContext.initial_resource_ids = items.map(&.resource_id)
      GoogleContext.sync_cursor = cursor
    end
  end

  it "阶段 4：fetch_delta 走增量（upserted 可以为 0）", tags: "google" do
    GOOGLE_REPORT.stage do
      cursor = GoogleContext.sync_cursor
      raise "阶段 3 未拿到 nextSyncToken，无法验证增量" if cursor.nil?

      delta = GoogleContext.adapter.fetch_delta(GoogleContext.calendar, cursor)
      delta.item_errors.should be_empty
      delta.next_cursor.nil?.should be_false
    end
  end

  it "阶段 5：伪造 syncToken 触发 CursorExpiredError，再用 fetch_page 重建", tags: "google" do
    GOOGLE_REPORT.stage do
      forged = Cal::SyncCursor.new(
        "google_sync_token",
        "e2e-invalid-#{GoogleContext.run_id}",
        GoogleContext.scope.cursor_scope
      )
      expect_raises(Cal::CursorExpiredError) do
        GoogleContext.adapter.fetch_delta(GoogleContext.calendar, forged)
      end

      rebuilt_items, rebuilt_errors, _ = GoogleContext.fetch_all
      rebuilt_errors.should be_empty
      rebuilt_ids = rebuilt_items.map(&.resource_id)
      rebuilt_ids.sort!
      rebuilt_ids.should eq(GoogleContext.initial_resource_ids.sort)
    end
  end
end

Spec.after_suite do
  unless Spec.cli.dry_run?
    begin
      provider = GoogleContext.provider
      GOOGLE_REPORT.note("provider: google")
      GOOGLE_REPORT.note("账号: #{E2E::Redact.id(provider.credential("client_id_env"))}")
      GOOGLE_REPORT.note("集合数: #{GoogleContext.collections.size}")
      GOOGLE_REPORT.note("资源数: #{GoogleContext.initial_resource_ids.size}")
      GOOGLE_REPORT.note("游标: #{GoogleContext.sync_cursor.nil? ? "未获取" : "已获取"}")
      GOOGLE_REPORT.note("写模式: 关闭（只读用例）")
    rescue ex
      GOOGLE_REPORT.note("报告备注生成失败: #{E2E::Redact.scrub(ex.message || ex.class.name)}")
    ensure
      GOOGLE_REPORT.finish
    end
  end
end
