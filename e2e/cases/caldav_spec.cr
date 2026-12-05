# CalDAV 真机 e2e（M6.9-WP3 #535，tag: caldav）
#
# 六个阶段全部走真实 `CalDAVAdapter` + `Cal::LiveHttpTransport`（经 `E2E::Http` 计数）：
#   1. 枚举集合；2. 全量/初始 sync-collection；3. 增量；4. 改期（写模式开启时）；
#   5. 游标失效重建；6. 删除自建资源。
#
# 写模式关闭时第 4/6 阶段不执行任何写请求：第 4 阶段只断言 `assert_writable!` 确实
# 拦下写、目标 URL 不存在；第 6 阶段若第 4 阶段没建过资源，则验证目标 URL 仍不存在。
# 这不是 skip——断言照常执行，失败照常 fail。
#
# 注意：本文件在文件顶层只做 require / 定义，不发请求、不读配置；运行 id 也在首次
# 使用时才生成（`crystal spec --dry-run` 会加载顶层代码，见 e2e/README.md）。
require "spec"
require "base64"
require "random/secure"
require "uri"
require "../support/e2e"
require "../support/http"
require "../support/stage"
require "../../src/orchestration/calendar/caldav_adapter"

module CalDAVSupport
  extend self

  # 本次运行的写标记：UID、URL 文件名、ICS 扩展属性三处共用。
  # **必须记忆化**：每调用一次生成新 id 会让「创建时写的标记」与「清理/断言时算的标记」
  # 不一致——真机上表现为「资源明明是自己建的，却被标记校验拒绝删除」。
  @@run_id : String?

  def run_id : String
    @@run_id ||= "e2e-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}-#{Random::Secure.hex(4)}"
  end

  def uid : String
    "#{run_id}@sebas.test"
  end

  def auth_headers(provider : E2E::Provider) : Hash(String, String)
    username = provider.credential("username_env")
    password = provider.credential("password_env")
    {"Authorization" => "Basic #{Base64.strict_encode("#{username}:#{password}")}"}
  end

  # 与 CalDAVAdapter#resolve_url 一致：`/` 开头的集合路径挂在 origin 上。
  def origin(base_url : String) : String
    uri = URI.parse(base_url)
    port = uri.port
    default_port = uri.scheme == "https" ? 443 : 80
    host = uri.host || ""
    if port && port != default_port
      "#{uri.scheme}://#{host}:#{port}"
    else
      "#{uri.scheme}://#{host}"
    end
  end

  def event_ics(start : Time) : String
    stamp = Time.utc.to_s("%Y%m%dT%H%M%SZ")
    dtstart = start.to_s("%Y%m%dT%H%M%SZ")
    dtend = (start + 1.hour).to_s("%Y%m%dT%H%M%SZ")
    [
      "BEGIN:VCALENDAR",
      "VERSION:2.0",
      "PRODID:-//sebas//e2e//CN",
      "CALSCALE:GREGORIAN",
      "BEGIN:VEVENT",
      "UID:#{uid}",
      "DTSTAMP:#{stamp}",
      "DTSTART:#{dtstart}",
      "DTEND:#{dtend}",
      "SUMMARY:sebas e2e #{run_id}",
      "X-SEBAS-E2E-RUN:#{run_id}",
      "END:VEVENT",
      "END:VCALENDAR",
      "",
    ].join("\r\n")
  end

  def dtstart(ics : String) : String?
    ics.each_line do |line|
      next unless line.starts_with?("DTSTART")
      parts = line.split(":", 2)
      return parts[1].strip if parts.size == 2
    end
    nil
  end

  # 删除前必须能在读回的原文里同时看到 UID 与本次运行标记。
  def marked?(ics : String, expected_uid : String, expected_run : String) : Bool
    ics.includes?("UID:#{expected_uid}") && ics.includes?("X-SEBAS-E2E-RUN:#{expected_run}")
  end

  def delete_if_marked(http : E2E::Http, url : String, provider : E2E::Provider) : Nil
    headers = auth_headers(provider)
    current = http.get(url, headers)
    return if current.status_code == 404 || current.status_code == 410
    unless current.status_code == 200
      raise "清理前读取资源失败（HTTP #{current.status_code}）"
    end
    unless marked?(current.body, uid, run_id)
      raise "清理前发现资源缺少本次运行标记，拒绝删除"
    end
    etag = http.propfind_etag(url, headers)
    delete_headers = auth_headers(provider)
    delete_headers["If-Match"] = etag if etag
    response = http.delete(url, delete_headers)
    return if {200, 204, 404}.includes?(response.status_code)
    raise "清理删除资源失败（HTTP #{response.status_code}）"
  end
end

module CalDAVContext
  extend self

  class_getter provider : E2E::Provider do
    E2E::Env.require_ready!("caldav")
  end

  class_getter http : E2E::Http do
    E2E::Http.new(E2E::Env.config.max_api_calls)
  end

  class_getter adapter : Cal::CalDAVAdapter do
    Cal::CalDAVAdapter.new(
      provider["base_url"],
      provider["collection_path"],
      username: provider.credential("username_env"),
      password: provider.credential("password_env"),
      transport: http,
    )
  end

  class_getter collections : Array(Cal::CollectionDescriptor) do
    adapter.list_collections("e2e")
  end

  class_getter calendars : Array(Cal::CollectionDescriptor) do
    collections.select { |collection| collection.collection_type == "calendar" }
  end

  class_getter collection : Cal::CollectionDescriptor do
    wanted = provider["collection_path"].rstrip("/")
    found = calendars.find { |candidate| candidate.collection_id.rstrip("/") == wanted }
    # 配了路径就必须命中：**不许回落到「第一个日历」**。回落会把「路径写错一个字符」
    # 变成「安静地换成另一个日历」，写段就会往别人的日历里 PUT 事件（核验 B1）。
    if found.nil?
      raise E2E::ConfigError.new(
        "caldav.collection_path=#{wanted} 不在集合清单里（远端 #{calendars.size} 个 calendar：" \
        "#{calendars.map(&.collection_id).join(", ")}）：请核对路径，不会回落到第一个日历"
      )
    end
    assert_collection_name!(found)
    assert_write_target!(found)
    found
  end

  # `collection_name` 是「这个 UUID 路径确实指向测试日历」的声明：远端 displayname 必须逐字一致。
  # 它参与 allow_write 的作用域判定（见 e2e/bin/run 的 SCOPE_NAME_FIELDS），所以不能只是自由文本。
  # 写段自证：不管作用域来自「路径含 e2e/test」还是「显示名含 e2e/test」，最终**真正被写的**
  # 那个集合本身必须落在测试作用域里，防止「配置写 A、远端解析成 B」时把事件写进 B。
  def assert_write_target!(collection : Cal::CollectionDescriptor) : Nil
    return unless provider["allow_write"]? == "true"

    haystack = "#{collection.collection_id}/#{collection.name}".downcase
    return if haystack.includes?("e2e") || haystack.includes?("test")

    raise E2E::ConfigError.new(
      "caldav.allow_write=true 但解析出的集合 #{collection.collection_id}#{collection.name} 不在测试作用域里：" \
      "拒绝写入（作用域必须由真实集合证明，不能只靠配置声明）"
    )
  end

  def assert_collection_name!(collection : Cal::CollectionDescriptor) : Nil
    configured = provider["collection_name"]?.to_s.strip
    return if configured.empty?

    actual = collection.name.to_s
    return if actual == configured

    raise E2E::ConfigError.new(
      "caldav.collection_name=#{configured.inspect} 与远端 displayname=#{actual.inspect} 不一致：" \
      "作用域声明必须对应真实集合（不允许靠改名绕过写保护）"
    )
  end

  class_getter scope : Cal::SyncScope do
    Cal::SyncScope.new(cursor_scope: "caldav:#{collection.collection_id}")
  end

  class_getter resource_url : String do
    path = collection.collection_id
    path = "#{path}/" unless path.ends_with?('/')
    "#{CalDAVSupport.origin(provider["base_url"])}#{path}#{CalDAVSupport.run_id}.ics"
  end

  # 全量拉取：follow next_page_token 直到末页，末页才有 sync-token。
  def fetch_all : {Array(Cal::MirrorResourceDraft), Array(Cal::ItemSyncError), Cal::SyncCursor?}
    items = [] of Cal::MirrorResourceDraft
    errors = [] of Cal::ItemSyncError
    page = adapter.fetch_page(collection, scope)
    loop do
      items.concat(page.items)
      errors.concat(page.item_errors)
      if token = page.next_page_token
        page = adapter.fetch_page(collection, scope, token)
      else
        return {items, errors, page.final_cursor}
      end
    end
  end
end

CALDAV_REPORT = E2E::StageLog.new("caldav")

describe "caldav e2e（真机，tag: caldav）" do
  initial_ids = [] of String
  sync_cursor : Cal::SyncCursor? = nil
  created_url : String? = nil

  it "阶段 1：list_collections 至少返回 1 个 calendar 集合", tags: "caldav" do
    CALDAV_REPORT.stage do
      collections = CalDAVContext.collections
      collections.size.should be > 0
      CalDAVContext.calendars.size.should be > 0
      configured = CalDAVContext.provider["collection_path"]
      matched = CalDAVContext.calendars.any? { |item| item.collection_id.rstrip("/") == configured.rstrip("/") }
      matched.should be_true
    end
  end

  it "阶段 2：probe_capabilities + fetch_page 全量或初始 sync-collection", tags: "caldav" do
    CALDAV_REPORT.stage do
      collection = CalDAVContext.collection
      matrix = CalDAVContext.adapter.probe_capabilities(collection)
      matrix.vevent_read_mirror.should eq(Cal::CapabilitySupport::Supported)
      # 后续阶段要靠真实 sync-token；服务端不声明 RFC 6578 时直接失败，而不是退回假增量。
      matrix.incremental_cursor.should eq(Cal::CapabilitySupport::Supported)

      items, errors, cursor = CalDAVContext.fetch_all
      errors.should be_empty
      (items.size > 0 || !cursor.nil?).should be_true
      initial_ids = items.map(&.resource_id)
      sync_cursor = cursor
    end
  end

  it "阶段 3：fetch_delta 能返回（资源可以为空）", tags: "caldav" do
    CALDAV_REPORT.stage do
      collection = CalDAVContext.collection
      cursor = sync_cursor || Cal::SyncCursor.new("caldav_sync_token", "", CalDAVContext.scope.cursor_scope)
      raise "阶段 2 没有产生可用游标" if cursor.nil?
      delta = CalDAVContext.adapter.fetch_delta(collection, cursor)
      delta.item_errors.should be_empty
      delta.next_cursor.nil?.should be_false
    end
  end

  it "阶段 4：PUT 建事件并按 ETag 改期（写模式关闭时只验证写保护）", tags: "caldav" do
    CALDAV_REPORT.stage do
      provider = CalDAVContext.provider
      http = CalDAVContext.http
      url = CalDAVContext.resource_url

      if provider.allow_write?
        provider.assert_writable!
        start = Time.utc + 1.hour
        put = http.put(url, CalDAVSupport.auth_headers(provider).merge({
          "Content-Type"  => "text/calendar; charset=utf-8",
          "If-None-Match" => "*",
        }), CalDAVSupport.event_ics(start))
        {200, 201, 204}.includes?(put.status_code).should be_true
        created_url = url

        # 创建成功后立刻登记清理；断言失败也会在 after_suite 执行到这里。
        E2E::Env.cleanup.register("caldav #{CalDAVSupport.run_id} 事件") do
          CalDAVSupport.delete_if_marked(http, url, provider)
        end

        etag = http.propfind_etag(url, CalDAVSupport.auth_headers(provider))
        raise "PUT 成功后读不到 ETag，无法做条件改期" if etag.nil?
        current_etag = etag.should_not be_nil

        read = http.get(url, CalDAVSupport.auth_headers(provider))
        read.status_code.should eq(200)
        CalDAVSupport.marked?(read.body, CalDAVSupport.uid, CalDAVSupport.run_id).should be_true
        CalDAVSupport.dtstart(read.body).should eq(start.to_s("%Y%m%dT%H%M%SZ"))

        updated = start + 2.hours
        rewrite = http.put(url, CalDAVSupport.auth_headers(provider).merge({
          "Content-Type" => "text/calendar; charset=utf-8",
          "If-Match"     => current_etag,
        }), CalDAVSupport.event_ics(updated))
        {200, 201, 204}.includes?(rewrite.status_code).should be_true

        after = http.get(url, CalDAVSupport.auth_headers(provider))
        CalDAVSupport.dtstart(after.body).should eq(updated.to_s("%Y%m%dT%H%M%SZ"))
        CalDAVSupport.dtstart(after.body).should_not eq(start.to_s("%Y%m%dT%H%M%SZ"))
      else
        # 写模式关闭：入口必须拦下；同时目标 URL 不应存在（无残留、没偷偷写）。
        expect_raises(E2E::ConfigError) { provider.assert_writable! }
        probe = http.get(url, CalDAVSupport.auth_headers(provider))
        {404, 410}.includes?(probe.status_code).should be_true
      end
    end
  end

  it "阶段 5：伪造 sync-token 触发 CursorExpiredError，再用 fetch_page 重建", tags: "caldav" do
    CALDAV_REPORT.stage do
      collection = CalDAVContext.collection
      forged = Cal::SyncCursor.new(
        "caldav_sync_token",
        "e2e-invalid-#{CalDAVSupport.run_id}",
        CalDAVContext.scope.cursor_scope
      )
      expect_raises(Cal::CursorExpiredError) do
        CalDAVContext.adapter.fetch_delta(collection, forged)
      end

      rebuilt_items, rebuilt_errors, rebuilt_cursor = CalDAVContext.fetch_all
      rebuilt_errors.should be_empty
      rebuilt_ids = rebuilt_items.map(&.resource_id)
      # 阶段 2 见过的资源不能在重建后消失；写阶段新建的资源可以出现。
      (initial_ids - rebuilt_ids).should be_empty
      (rebuilt_items.size > 0 || !rebuilt_cursor.nil?).should be_true
    end
  end

  it "阶段 6：删除第 4 阶段自建的事件，随后读不到", tags: "caldav" do
    CALDAV_REPORT.stage do
      provider = CalDAVContext.provider
      http = CalDAVContext.http
      url = CalDAVContext.resource_url

      if provider.allow_write?
        provider.assert_writable!
        target = created_url
        raise "第 4 阶段未创建资源，无法验证删除（写阶段失败时这里按 fail 处理）" if target.nil?
        before = http.get(target, CalDAVSupport.auth_headers(provider))
        before.status_code.should eq(200)
        CalDAVSupport.marked?(before.body, CalDAVSupport.uid, CalDAVSupport.run_id).should be_true

        etag = http.propfind_etag(target, CalDAVSupport.auth_headers(provider))
        delete_headers = CalDAVSupport.auth_headers(provider)
        delete_headers["If-Match"] = etag if etag
        deleted = http.delete(target, delete_headers)
        {200, 204}.includes?(deleted.status_code).should be_true

        after = http.get(target, CalDAVSupport.auth_headers(provider))
        {404, 410}.includes?(after.status_code).should be_true
        created_url = nil
      else
        expect_raises(E2E::ConfigError) { provider.assert_writable! }
        probe = http.get(url, CalDAVSupport.auth_headers(provider))
        {404, 410}.includes?(probe.status_code).should be_true
      end
    end
  end
end

Spec.after_suite do
  # --dry-run 也会执行 after_suite；没跑 example 时不去读配置/联网。
  unless Spec.cli.dry_run?
    begin
      provider = CalDAVContext.provider
      CALDAV_REPORT.note("协议: CalDAV")
      CALDAV_REPORT.note("账号: #{E2E::Redact.id(provider.credential("username_env"))}")
      CALDAV_REPORT.note("calendar 集合数: #{CalDAVContext.calendars.size}")
      CALDAV_REPORT.note("写模式: #{provider.allow_write? ? "开" : "关"}")
    rescue ex
      CALDAV_REPORT.note("报告备注生成失败: #{E2E::Redact.scrub(ex.message || ex.class.name)}")
    ensure
      CALDAV_REPORT.finish
    end
  end
end
