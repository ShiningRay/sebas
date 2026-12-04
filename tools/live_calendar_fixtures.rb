#!/usr/bin/env ruby
# frozen_string_literal: true

# 真机日历 round-trip 的测试夹具工具（M6.4-WP1 #86）。
#
# 为什么需要它：装置里的用例按标记 UID 精确回读夹具事件（`sebas-live-move` 等），
# 而网页版建不出指定 UID 的事件，只能通过 API 导入。本工具就是那一步。
#
# 两家 provider 的差异（决定了为什么要有后端分支）：
# - Google：`events/import` 接受调用方指定的 `iCalUID`，因此标记 UID 就是回读键；
#   `events.list` 的 `iCalUID` 只支持精确匹配，前缀筛选用自由文本 `q=` + 客户端过滤。
# - Microsoft Graph：`POST /me/events` 不接受 `iCalUID`，服务端重新生成，`subject` 才保留；
#   因此只能按 `subject` 前缀匹配（`$filter=startswith(subject,'sebas-live-')`），
#   并把标记名→服务端 `iCalUId` 的映射写进证据目录，供装置把断言键换成真实 UID。
#
# 用法（默认 dry-run，只打印计划不写远端）：
#   ruby tools/live_calendar_fixtures.rb seed            # 看计划
#   ruby tools/live_calendar_fixtures.rb seed --apply    # 真建 6 个标记事件
#   ruby tools/live_calendar_fixtures.rb mutate --apply  # 改期 / 取消 / 物理删除
#   ruby tools/live_calendar_fixtures.rb list            # 回读当前夹具状态
#   ruby tools/live_calendar_fixtures.rb cleanup --apply # 删掉全部标记事件
#
# provider 由 SEBAS_LIVE_PROVIDER 决定（google|graph；microsoft 视为 graph）。
#
# 说明：
# - 只写 VEVENT。「完成」一格的 VTODO 夹具不在本工具范围：能力矩阵判定不支持 VTODO 的
#   provider（如 Google 日历 API）按 unsupported 记矩阵，不建夹具。
# - token 只从环境变量读，从不打印、不落盘。
# - 只碰标记事件（Google 按 iCalUID 前缀、Graph 按 subject 前缀），删除前会先回读确认。

require "json"
require "net/http"
require "uri"
require "time"
require "fileutils"

UID_PREFIX = "sebas-live-"
REPO_ROOT = File.expand_path("..", __dir__)

# 与 spec 侧 SpecEnv.load_test 对齐：读仓库根的 .env.test，但绝不覆盖已有环境变量。
# 这样读 token 只需粘一次（spec 与工具共用同一个文件）。
def load_dotenv_test!
  return if ENV.key?("CI")

  path = File.join(REPO_ROOT, ".env.test")
  return unless File.file?(path)

  File.readlines(path, chomp: true).each do |line|
    text = line.strip
    next if text.empty? || text.start_with?("#")

    text = text.sub(/\Aexport\s+/, "")
    key, separator, value = text.partition("=")
    next if separator.empty?

    key = key.strip
    next unless key.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
    next if ENV.key?(key)

    trimmed = value.strip
    trimmed = trimmed[1..-2] if trimmed.length >= 2 && %w[" '].include?(trimmed[0]) && trimmed[-1] == trimmed[0]
    ENV[key] = trimmed
  end
end

load_dotenv_test!

# 装置对外的 provider 口径是 google|graph|caldav；Graph 适配器自报的名字是 microsoft。
PROVIDER = (ENV["SEBAS_LIVE_PROVIDER"] || "google").to_s.strip.downcase.then do |value|
  %w[microsoft graph].include?(value) ? "graph" : value
end
GOOGLE_ROOT = "https://www.googleapis.com/calendar/v3"
GRAPH_ROOT  = "https://graph.microsoft.com/v1.0"

API_ROOT = ENV["SEBAS_LIVE_API_ROOT"].to_s.then do |root|
  next root.chomp("/") unless root.empty?

  PROVIDER == "graph" ? GRAPH_ROOT : GOOGLE_ROOT
end

# 证据目录：`SEBAS_LIVE_EVIDENCE_DIR` 既可能给相对仓库根的路径，也可能给绝对路径
# （契约测试就把它指到临时目录）。绝对路径必须原样使用——`File.join(REPO_ROOT, "C:/…")`
# 会拼出 `仓库根/C:/…` 这种非法路径。
EVIDENCE_DIR = begin
  configured = ENV["SEBAS_LIVE_EVIDENCE_DIR"].to_s
  if configured.empty?
    File.join(REPO_ROOT, "tmp", "live-calendar")
  elsif configured.start_with?("/") || configured.match?(%r{\A[A-Za-z]:[/\\]})
    configured
  else
    File.join(REPO_ROOT, configured)
  end
end

# 三条时间边界用固定时区与固定墙钟，便于跨机器复核
DST_GAP_UID   = "sebas-live-dst-gap"
FALL_BACK_UID = "sebas-live-fall-back"
ALL_DAY_UID   = "sebas-live-all-day"

# wall 是当地墙钟（不带偏移），offset 是建夹具时的显式偏移，timezone 是 IANA 名字。
# 分成三个字段是因为两家 API 的入参形态不同：
# - Google 的 `start.dateTime` 要 RFC3339（墙钟 + 偏移），并另给 `timeZone`；
# - Graph 的 `start.dateTime` 要裸墙钟，偏移只体现在 `timeZone` 里。
# 显式偏移同时钉住了 DST 缺口的「哪一侧」与秋季重复的「第一次出现」。
Fixture = Struct.new(:uid, :summary, :wall, :offset, :timezone, :duration, :all_day, keyword_init: true) do
  def uid_key
    "#{UID_PREFIX}#{uid}"
  end

  def all_day?
    all_day == true
  end

  def instant
    Time.parse("#{wall}#{offset}")
  end

  # Google 的自由文本 `q=` 只索引 summary/description/location，不索引 iCalUID，
  # 所以标记名必须出现在 summary 里，否则 list/cleanup 会静默返回 0 个。
  def marked_summary
    "#{uid_key} #{summary}"
  end
end

def bearer_token
  # 写权限 token 优先；没有就退回读 token（list 够用，写操作会被拒）
  token = ENV["SEBAS_LIVE_WRITE_TOKEN"] || ENV["SEBAS_LIVE_TOKEN"]
  if token.nil? || token.empty?
    abort("缺少环境变量 SEBAS_LIVE_WRITE_TOKEN（或 SEBAS_LIVE_TOKEN）；可写进仓库根的 .env.test")
  end
  token
end

def calendar_id
  ENV["SEBAS_LIVE_COLLECTION"].to_s.then { |v| v.empty? ? "primary" : v }
end

def mailbox
  ENV["SEBAS_LIVE_MAILBOX"].to_s.then { |v| v.empty? ? "me" : v }
end

def uid_map_path
  File.join(EVIDENCE_DIR, "#{PROVIDER}-uid-map.json")
end

# 这台机器解析域名会先给 AAAA 记录，而 IPv6 实际不可达；net/http 的 Happy Eyeballs
# 在这版 Ruby 上不生效，表现为 20 秒后 Net::OpenTimeout。显式钉 IPv4，保留域名走 Host/SNI。
def ipv4_address(host)
  info = Socket.getaddrinfo(host, 443, Socket::AF_INET, Socket::SOCK_STREAM)
  info.first&.[](3)
rescue SocketError
  nil
end

# 这台机器到 provider 的 TLS 握手会间歇被重置（`unexpected eof while reading`），
# curl 同样 2/5 失败，属链路问题；连接级故障一律退避重试（此时尚未拿到响应，重试安全）。
RETRYABLE = [
  Net::OpenTimeout, Net::ReadTimeout, IO::TimeoutError, OpenSSL::SSL::SSLError,
  Errno::ECONNRESET, Errno::ECONNABORTED, Errno::ECONNREFUSED, EOFError, SocketError,
].freeze
ATTEMPTS = 6

def request(method, url, body = nil)
  uri = URI(url)
  attempt = 0
  begin
    attempt += 1
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 20
    http.read_timeout = 60
    http.ipaddr = ipv4_address(uri.host) if uri.scheme == "https"
    req = case method
          when :get    then Net::HTTP::Get.new(uri)
          when :post   then Net::HTTP::Post.new(uri)
          when :patch  then Net::HTTP::Patch.new(uri)
          when :delete then Net::HTTP::Delete.new(uri)
          else abort("不支持的方法 #{method}")
          end
    req["Authorization"] = "Bearer #{bearer_token}"
    req["Accept"] = "application/json"
    if body
      req["Content-Type"] = "application/json"
      req.body = JSON.generate(body)
    end
    response = http.request(req)
  rescue *RETRYABLE => e
    raise if attempt >= ATTEMPTS
    warn("  重试 #{attempt}/#{ATTEMPTS}（#{method.to_s.upcase} #{uri.path}）：#{e.class}: #{e.message}")
    sleep(attempt * 2)
    retry
  end
  parsed = begin
    JSON.parse(response.body.to_s)
  rescue JSON::ParserError
    { "raw" => response.body.to_s }
  end
  [response.code.to_i, parsed]
end

# ---- 夹具定义（两家共用同一份语义）----

def fixtures
  soon = (Date.today + 7).strftime("%Y-%m-%d")
  [Fixture.new(uid: "move", summary: "改期用",
               wall: "#{soon}T10:00:00", offset: "+08:00", timezone: "Asia/Shanghai", duration: 3600),
   Fixture.new(uid: "delete", summary: "物删除用",
               wall: "#{soon}T10:00:00", offset: "+08:00", timezone: "Asia/Shanghai", duration: 3600),
   Fixture.new(uid: "cancel", summary: "取消用",
               wall: "#{soon}T10:00:00", offset: "+08:00", timezone: "Asia/Shanghai", duration: 3600),
   # 2026-03-08 02:30 America/New_York 在 DST 缺口里（不存在）。显式偏移 -05:00 把它钉在
   # 缺口前一侧；provider 可能归一（03:30 EDT = 07:30Z）也可能拒绝——两种结果装置都接受。
   Fixture.new(uid: "dst-gap", summary: "DST 缺口",
               wall: "2026-03-08T02:30:00", offset: "-05:00", timezone: "America/New_York", duration: 3600),
   # 2026-11-01 01:30 America/New_York 出现两次（EDT/EST）；-04:00 钉第一次出现，
   # 两轮同步必须映射到同一 UTC 时刻
   Fixture.new(uid: "fall-back", summary: "秋季重复",
               wall: "2026-11-01T01:30:00", offset: "-04:00", timezone: "America/New_York", duration: 3600),
   Fixture.new(uid: "all-day", summary: "全天跨时区",
               wall: "2026-12-20", offset: "", timezone: nil, duration: 86_400, all_day: true)]
end

def describe(fixture)
  when_ = fixture.all_day? ? fixture.wall : "#{fixture.wall}#{fixture.offset}"
  tz = fixture.timezone || "(date-only)"
  "#{fixture.uid_key}  #{when_}  #{tz}  #{fixture.summary}"
end

# ---- Google 后端 ----

def google_url(path)
  "#{API_ROOT}/calendars/#{URI.encode_www_form_component(calendar_id)}#{path}"
end

def google_create(fixture)
  payload = if fixture.all_day?
              { "iCalUID" => fixture.uid_key, "summary" => fixture.marked_summary, "status" => "confirmed",
                "start" => { "date" => fixture.wall },
                "end"   => { "date" => (Date.parse(fixture.wall) + 1).strftime("%Y-%m-%d") } }
            else
              started = fixture.instant
              { "iCalUID" => fixture.uid_key, "summary" => fixture.marked_summary, "status" => "confirmed",
                "start" => { "dateTime" => started.iso8601, "timeZone" => fixture.timezone },
                "end"   => { "dateTime" => (started + fixture.duration).iso8601, "timeZone" => fixture.timezone } }
            end
  status, body = request(:post, google_url("/events/import"), payload)
  return puts("  FAIL #{status} #{google_error(body)}") unless status == 200

  puts "  ok  id=#{body["id"]} uid=#{body["iCalUID"]} start=#{body.dig("start", "dateTime") || body.dig("start", "date")}"
  record_uid(fixture.uid_key, body["iCalUID"])
end

def google_marked_events
  # 自由文本 q= 只索引 summary/description/location，不索引 iCalUID；
  # 早期版本的夹具 summary 里没有标记名，q= 会返回 0、cleanup 静默不删。
  # 所以 q= 命中为空时退回「宽时间窗扫描 + 客户端前缀过滤」，老夹具也删得掉。
  found = google_search_events("/events?maxResults=250&q=#{URI.encode_www_form_component(UID_PREFIX)}")
  return found unless found.empty?

  google_search_events("/events?maxResults=2500&timeMin=2000-01-01T00:00:00Z&timeMax=2100-01-01T00:00:00Z")
end

def google_search_events(query)
  status, body = request(:get, google_url(query))
  unless status == 200
    puts "FAIL 列出事件：#{status} #{google_error(body)}"
    return []
  end

  (body["items"] || []).select { |item| item["iCalUID"].to_s.start_with?(UID_PREFIX) }
end

def google_lookup(marker)
  status, body = request(:get, google_url("/events?iCalUID=#{URI.encode_www_form_component(marker)}"))
  return nil unless status == 200

  (body["items"] || []).first
end

def google_error(body)
  body["error"].is_a?(Hash) ? body.dig("error", "message") : body
end

# ---- Microsoft Graph 后端 ----

def graph_url(path)
  "#{API_ROOT}/#{mailbox}#{path}"
end

def graph_create(fixture)
  payload = if fixture.all_day?
              { "subject" => fixture.uid_key, "isAllDay" => true,
                "start" => { "dateTime" => "#{fixture.wall}T00:00:00", "timeZone" => "UTC" },
                "end"   => { "dateTime" => "#{(Date.parse(fixture.wall) + 1).strftime("%Y-%m-%d")}T00:00:00", "timeZone" => "UTC" } }
            else
              { "subject" => fixture.uid_key,
                "start" => { "dateTime" => fixture.wall, "timeZone" => fixture.timezone },
                "end"   => { "dateTime" => (fixture.instant + fixture.duration).strftime("%Y-%m-%dT%H:%M:%S"),
                             "timeZone" => fixture.timezone } }
            end
  status, body = request(:post, graph_url("/events"), payload)
  return puts("  FAIL #{status} #{graph_error(body)}") unless status == 201 || status == 200

  puts "  ok  id=#{body["id"][0, 16]}… uid=#{body["iCalUId"]} start=#{body.dig("start", "dateTime")} tz=#{body.dig("start", "timeZone")}"
  record_uid(fixture.uid_key, body["iCalUId"])
end

# $filter=startswith(subject,'sebas-live-') 在 Graph 上可用（events 集合支持 subject 过滤）
def graph_marked_events
  items = []
  url = graph_url("/events?$filter=#{URI.encode_www_form_component("startswith(subject,'#{UID_PREFIX}')")}&$top=100")
  while url
    status, body = request(:get, url)
    unless status == 200
      puts "FAIL 列出事件：#{status} #{graph_error(body)}"
      return items
    end

    items.concat(body["value"] || [])
    url = body["@odata.nextLink"]
  end
  items.select { |item| item["subject"].to_s.start_with?(UID_PREFIX) }
end

def graph_lookup(marker)
  graph_marked_events.find { |item| item["subject"] == marker }
end

def graph_error(body)
  body["error"].is_a?(Hash) ? body.dig("error", "message") : body
end

# ---- 两家共用的动作 ----

def marked_events
  PROVIDER == "graph" ? graph_marked_events : google_marked_events
end

def lookup(marker)
  PROVIDER == "graph" ? graph_lookup(marker) : google_lookup(marker)
end

def create(fixture)
  PROVIDER == "graph" ? graph_create(fixture) : google_create(fixture)
end

def record_uid(marker, uid)
  return if uid.nil? || uid.empty?

  FileUtils.mkdir_p(EVIDENCE_DIR)
  existing = File.file?(uid_map_path) ? JSON.parse(File.read(uid_map_path)) : {}
  existing[marker] = uid
  File.write(uid_map_path, JSON.pretty_generate(existing) + "\n")
end

def seed(apply)
  fixtures.each do |fixture|
    puts "CREATE #{describe(fixture)}"
    create(fixture) if apply
  end
  return puts("dry-run：加 --apply 才会写远端") unless apply

  puts "完成：夹具已写入 #{PROVIDER} #{calendar_id}；UID 映射在 #{uid_map_path}"
end

def mutate(apply)
  puts "PATCH  sebas-live-move   → 改到下一天 15:00（原时区）"
  puts "CANCEL sebas-live-cancel → 标记取消"
  puts "DELETE sebas-live-delete → 物理删除"
  return puts("dry-run：加 --apply 才会改远端") unless apply

  moved = lookup("sebas-live-move")
  if moved.nil?
    puts "  SKIP mark: 远端找不到 sebas-live-move"
  else
    start_text = moved.dig("start", "dateTime").to_s
    abort("事件 sebas-live-move 的结果没有 start.dateTime，无法算改期目标") if start_text.empty?

    timezone = moved.dig("start", "timeZone").to_s
    timezone = "Asia/Shanghai" if timezone.empty?
    # Google 回的是带偏移的 RFC3339（`2026-12-11T10:00:00+08:00`），Graph 回的是裸墙钟
    # （`2026-12-11T02:00:00.0000000`）。两家都取「墙钟的日期部分」再 +1 天，
    # 避免把 UTC 回显误当成原时区的日期。
    wall = start_text.sub(/\.\d+/, "").sub(/(?:Z|[+-]\d{2}:\d{2})\z/, "")
    offset = start_text[/(?:Z|[+-]\d{2}:\d{2})\z/] || ""
    target_date = Date.parse(wall[0, 10]) + 1
    wall_start = "#{target_date.strftime("%Y-%m-%d")}T15:00:00"
    wall_end = "#{(target_date + 1).strftime("%Y-%m-%d")}T15:00:00"

    # Google 的 PATCH 要 RFC3339（墙钟必须带偏移）；Graph 的 PATCH 要裸墙钟，偏移只放进 timeZone
    if PROVIDER == "graph"
      payload = { "start" => { "dateTime" => wall_start, "timeZone" => timezone },
                  "end"   => { "dateTime" => "#{target_date.strftime("%Y-%m-%d")}T16:00:00", "timeZone" => timezone } }
    else
      zone = offset.empty? || offset == "Z" ? "+08:00" : offset
      payload = { "start" => { "dateTime" => "#{wall_start}#{zone}", "timeZone" => timezone },
                  "end"   => { "dateTime" => "#{wall_end}#{zone}", "timeZone" => timezone } }
    end
    status, body = request(:patch, event_url(moved["id"]), payload)
    puts "  move: #{status} → #{body.dig("start", "dateTime")} tz=#{body.dig("start", "timeZone")}"
  end

  cancelled = lookup("sebas-live-cancel")
  if cancelled.nil?
    puts "  SKIP cancel: 远端找不到 sebas-live-cancel"
  elsif PROVIDER == "graph"
    status, body = request(:post, "#{event_url(cancelled["id"])}/cancel", { "comment" => "sebas-live-cancel" })
    puts "  cancel: #{status} #{graph_error(body)}"
  else
    status, body = request(:patch, event_url(cancelled["id"]), { "status" => "cancelled" })
    puts "  cancel: #{status} → status=#{body["status"]}"
  end

  deleted = lookup("sebas-live-delete")
  if deleted.nil?
    puts "  SKIP delete: 远端找不到 sebas-live-delete"
  else
    status, = request(:delete, event_url(deleted["id"]))
    puts "  delete: #{status}"
  end
end

def event_url(id)
  PROVIDER == "graph" ? graph_url("/events/#{URI.encode_www_form_component(id)}") : google_url("/events/#{id}")
end

def list
  items = marked_events
  puts "标记事件 #{items.size} 个（#{PROVIDER}）："
  items.each do |item|
    if PROVIDER == "graph"
      puts "  #{item["iCalUId"]}  #{item.dig("start", "dateTime")}  tz=#{item.dig("start", "timeZone")}  " \
           "isCancelled=#{item["isCancelled"]}  subject=#{item["subject"]}"
    else
      puts "  #{item["iCalUID"]}  #{item.dig("start", "dateTime") || item.dig("start", "date")}  status=#{item["status"]}"
    end
  end
end

def cleanup(apply)
  items = marked_events
  puts "将删除 #{items.size} 个标记事件（#{PROVIDER}）"
  return puts("dry-run：加 --apply 才会删") unless apply

  items.each do |item|
    code, = request(:delete, event_url(item["id"]))
    label = PROVIDER == "graph" ? item["subject"] : item["iCalUID"]
    puts "  delete #{label}: #{code}"
  end
  File.delete(uid_map_path) if File.file?(uid_map_path)
end

action = ARGV[0] || "list"
apply = ARGV.include?("--apply")

case action
when "seed"    then seed(apply)
when "mutate"  then mutate(apply)
when "list"    then list
when "cleanup" then cleanup(apply)
else
  abort("用法: ruby tools/live_calendar_fixtures.rb [seed|mutate|list|cleanup] [--apply]")
end
