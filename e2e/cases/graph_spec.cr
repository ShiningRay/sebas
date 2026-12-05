# Microsoft Graph 真机 e2e（M6.9-WP3 #535，tag: graph）
#
# 只读：不提供任何写路径（订阅/条件写都不调用）。OAuth 用 client credentials
# 换 token；`include_todo: false`，因此只覆盖日历（VTODO 需 `Tasks.Read`，本用例不开）。
# delta 必须带时间窗（`calendar_view_scope`），缺窗会报 `missing_calendar_view_window`。
#
# 顶层不发请求、不读配置；运行 id 与 token 都在首次使用时才生成。
require "spec"
require "random/secure"
require "uri"
require "../support/e2e"
require "../support/http"
require "../support/oauth"
require "../support/stage"
require "../../src/orchestration/calendar/microsoft_graph_adapter"

module GraphContext
  extend self

  def run_id : String
    "e2e-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}-#{Random::Secure.hex(4)}"
  end

  class_getter provider : E2E::Provider do
    E2E::Env.require_ready!("microsoft")
  end

  class_getter http : E2E::Http do
    E2E::Http.new(E2E::Env.config.max_api_calls)
  end

  class_getter access_token : String do
    E2E::OAuth.graph_access_token(provider, http)
  end

  class_getter adapter : Cal::MicrosoftGraphAdapter do
    Cal::MicrosoftGraphAdapter.new(
      mailbox: provider["mailbox"],
      bearer_token: access_token,
      include_todo: false,
      transport: http,
    )
  end

  class_getter collections : Array(Cal::CollectionDescriptor) do
    adapter.list_collections("e2e")
  end

  class_getter calendar : Cal::CollectionDescriptor do
    wanted = provider["collection_id"]?.try(&.strip)
    found = if wanted.nil? || wanted.empty?
              collections.find { |candidate| candidate.collection_type == "calendar" }
            else
              collections.find { |candidate| candidate.collection_id == wanted }
            end
    if found.nil?
      raise E2E::ConfigError.new("microsoft 段没有可用的 calendar 集合（检查 mailbox/collection_id）")
    end
    found
  end

  class_getter scope : Cal::SyncScope do
    start_at = (Time.utc - 30.days).to_rfc3339
    end_at = (Time.utc + 30.days).to_rfc3339
    adapter.calendar_view_scope(calendar.collection_id, start_at, end_at)
  end

  # 伪造 deltaToken 时必须保留真实 deltaLink 的同源与集合路径（适配器会校验）。
  def tampered_delta_link(link : String) : String
    token = "e2e-invalid-#{run_id}"
    if link.matches?(/\$deltatoken=[^&]*/)
      link.sub(/\$deltatoken=[^&]*/, "$deltatoken=#{token}")
    else
      uri = URI.parse(link)
      params = uri.query_params
      params["$deltatoken"] = token
      uri.query = params.to_s
      uri.to_s
    end
  end

  class_property initial_resource_ids : Array(String) = [] of String
  class_property sync_cursor : Cal::SyncCursor? = nil

  # 全量拉取：follow nextLink 直到末页，末页才有 deltaLink。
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

GRAPH_REPORT = E2E::StageLog.new("graph")

describe "graph e2e（真机，tag: graph）" do
  it "阶段 1：list_collections 找到配置里的 collection_id", tags: "graph" do
    GRAPH_REPORT.stage do
      collections = GraphContext.collections
      collections.size.should be > 0
      # include_todo: false，集合里不应出现 todo_list；VTODO 需 Tasks.Read，本用例不开。
      collections.all? { |item| item.collection_type == "calendar" }.should be_true
      GraphContext.calendar
    end
  end

  it "阶段 2：calendar_view_scope 生成带时间窗的 scope", tags: "graph" do
    GRAPH_REPORT.stage do
      scope = GraphContext.scope
      scope.windowed?.should be_true
      scope.window_start.nil?.should be_false
      scope.window_end.nil?.should be_false
    end
  end

  it "阶段 3：fetch_page 全量，末页拿到 deltaLink", tags: "graph" do
    GRAPH_REPORT.stage do
      items, errors, cursor = GraphContext.fetch_all
      errors.should be_empty
      cursor.nil?.should be_false
      GraphContext.initial_resource_ids = items.map(&.resource_id)
      GraphContext.sync_cursor = cursor
    end
  end

  it "阶段 4：fetch_delta 走增量", tags: "graph" do
    GRAPH_REPORT.stage do
      cursor = GraphContext.sync_cursor
      raise "阶段 3 未拿到 deltaLink，无法验证增量" if cursor.nil?

      delta = GraphContext.adapter.fetch_delta(GraphContext.calendar, cursor)
      delta.item_errors.should be_empty
      delta.next_cursor.nil?.should be_false
    end
  end

  it "阶段 5：伪造 $deltatoken 触发游标重建，再用 fetch_page 重建", tags: "graph" do
    GRAPH_REPORT.stage do
      cursor = GraphContext.sync_cursor
      raise "阶段 3 未拿到 deltaLink，无法构造失效游标" if cursor.nil?

      forged = Cal::SyncCursor.new(
        cursor.kind,
        GraphContext.tampered_delta_link(cursor.value),
        cursor.scope
      )
      # 适配器把 410 与 syncStateNotFound/ResyncRequired 等映射为 CursorExpiredError；
      # 其余 4xx 非法 token 映射为 UnknownSyncError。两者都表示「旧游标不能再用」。
      error = expect_raises(Cal::SyncError) do
        GraphContext.adapter.fetch_delta(GraphContext.calendar, forged)
      end
      expired = error.is_a?(Cal::CursorExpiredError) || error.is_a?(Cal::UnknownSyncError)
      expired.should be_true

      rebuilt_items, rebuilt_errors, _ = GraphContext.fetch_all
      rebuilt_errors.should be_empty
      rebuilt_ids = rebuilt_items.map(&.resource_id)
      rebuilt_ids.sort!
      rebuilt_ids.should eq(GraphContext.initial_resource_ids.sort)
    end
  end
end

Spec.after_suite do
  unless Spec.cli.dry_run?
    begin
      provider = GraphContext.provider
      GRAPH_REPORT.note("provider: microsoft")
      GRAPH_REPORT.note("账号: #{E2E::Redact.id(provider["mailbox"])}")
      GRAPH_REPORT.note("集合数: #{GraphContext.collections.size}")
      GRAPH_REPORT.note("资源数: #{GraphContext.initial_resource_ids.size}")
      GRAPH_REPORT.note("游标: #{GraphContext.sync_cursor.nil? ? "未获取" : "已获取"}")
      GRAPH_REPORT.note("时间窗: -30d..+30d")
      GRAPH_REPORT.note("VTODO 需 Tasks.Read，本用例不开")
      GRAPH_REPORT.note("写模式: 关闭（只读用例）")
    rescue ex
      GRAPH_REPORT.note("报告备注生成失败: #{E2E::Redact.scrub(ex.message || ex.class.name)}")
    ensure
      GRAPH_REPORT.finish
    end
  end
end
