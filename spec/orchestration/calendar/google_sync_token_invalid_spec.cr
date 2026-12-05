require "spec"
require "../../../src/orchestration/calendar/google_calendar_adapter"
require "../../support/recorded_google_transport"

# 真机实测（M6.9-WP3 #535 跑 Google e2e 时暴露）：
# 拿一个**格式非法**的 syncToken 去请求 events，Google 回的是 400 `Invalid sync token value.`，
# 而不是文档里常见的 410 Gone。适配器原来把 400 落到「未知错误」→ SyncEngine 记 unknown 并
# fail-closed，游标永远推进不了，每次同步都撞同一堵墙。这里钉住两条：
#   1. 面向游标的 400 + 服务端明说 sync token → 必须映射成 CursorExpiredError（可全量重建恢复）；
#   2. 其它 400 不许被顺手放宽成游标失效。
private def sync_token_invalid_collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: "google",
    account_id: "g-sync-token",
    collection_id: "primary@group.calendar.google.com",
    name: "Work",
    collection_type: "calendar",
    access: "read_only",
    default_tz: "Asia/Shanghai",
    declared_components: ["VEVENT"]
  )
end

private def sync_token_invalid_cursor : ::Sebas::Orchestration::Calendar::SyncCursor
  ::Sebas::Orchestration::Calendar::SyncCursor.new(
    "google_sync_token",
    "e2e-invalid-sync-token",
    "google:primary@group.calendar.google.com"
  )
end

describe "Google Calendar 非法 syncToken（HTTP 400）" do
  it "把 Invalid sync token value 映射为 CursorExpiredError，让引擎能全量重建" do
    transport = RecordedGoogleTransport.new do |_call|
      ::Sebas::Orchestration::Calendar::HttpResponse.new(
        400,
        {} of String => String,
        google_fixture("sync_token_invalid.01")
      )
    end
    adapter = ::Sebas::Orchestration::Calendar::GoogleCalendarAdapter.new(
      base_url: "https://calendar.example.test/v3",
      transport: transport
    )

    ex = expect_raises(::Sebas::Orchestration::Calendar::CursorExpiredError) do
      adapter.fetch_delta(sync_token_invalid_collection, sync_token_invalid_cursor)
    end
    ex.code.should eq("google_sync_token_invalid")
  end

  it "没有提到 sync token 的 400 仍然是未知错误，不被当成游标失效" do
    transport = RecordedGoogleTransport.new do |_call|
      ::Sebas::Orchestration::Calendar::HttpResponse.new(
        400,
        {} of String => String,
        google_fixture("sync_token_invalid.02")
      )
    end
    adapter = ::Sebas::Orchestration::Calendar::GoogleCalendarAdapter.new(
      base_url: "https://calendar.example.test/v3",
      transport: transport
    )

    ex = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) do
      adapter.fetch_delta(sync_token_invalid_collection, sync_token_invalid_cursor)
    end
    ex.code.should eq("http_400")
  end
end
