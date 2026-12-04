#!/usr/bin/env ruby
# frozen_string_literal: true

# 真机日历 round-trip 的测试夹具工具（M6.4-WP1 #86）。
#
# 为什么需要它：装置里的 7 个用例按 iCalUID 精确回读标记事件（`sebas-live-move` 等），
# 而 Google 网页版建不出指定 UID 的事件，只能通过 API 导入。本工具就是那一步。
#
# 用法（默认 dry-run，只打印计划不写远端）：
#   $env:SEBAS_LIVE_WRITE_TOKEN = "<calendar.events scope token>"
#   $env:SEBAS_LIVE_COLLECTION  = "<calendarId>"
#   ruby tools/live_calendar_fixtures.rb seed            # 看计划
#   ruby tools/live_calendar_fixtures.rb seed --apply    # 真建 6 个标记事件
#   ruby tools/live_calendar_fixtures.rb mutate --apply  # 改期 / 取消 / 物理删除
#   ruby tools/live_calendar_fixtures.rb list            # 回读当前夹具状态
#   ruby tools/live_calendar_fixtures.rb cleanup --apply # 删掉全部标记事件
#
# 说明：
# - 只写 VEVENT。Google 适配器的 vtodo_read_mirror 是 Unsupported（VTODO 走 Google Tasks，
#   不在日历 API 内），所以「完成」这一格在 Google 上按 Unsupported 记矩阵，不建夹具。
# - token 只从环境变量读，从不打印、不落盘。
# - 只碰 iCalUID 以 `sebas-live-` 开头的事件，删除前会先回读确认。

require "json"
require "net/http"
require "uri"
require "time"

API_ROOT = "https://www.googleapis.com/calendar/v3"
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

# 三条时间边界用固定时区与固定墙钟，便于跨机器复核
DST_GAP_UID   = "sebas-live-dst-gap"
FALL_BACK_UID = "sebas-live-fall-back"
ALL_DAY_UID   = "sebas-live-all-day"

Fixture = Struct.new(:uid, :summary, :payload, keyword_init: true) do
  def uid_key
    "#{UID_PREFIX}#{uid}"
  end
end

def bearer_token
  # 写权限 token 优先；没有就退回读 token（list 够用，写操作会被 Google 403 拒）
  token = ENV["SEBAS_LIVE_WRITE_TOKEN"] || ENV["SEBAS_LIVE_TOKEN"]
  if token.nil? || token.empty?
    abort("缺少环境变量 SEBAS_LIVE_WRITE_TOKEN（或 SEBAS_LIVE_TOKEN）；可写进仓库根的 .env.test")
  end
  token
end

def calendar_id
  ENV["SEBAS_LIVE_COLLECTION"].to_s.then { |v| v.empty? ? "primary" : v }
end

def request(method, path, body = nil)
  uri = URI("#{API_ROOT}/calendars/#{URI.encode_www_form_component(calendar_id)}#{path}")
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  http.open_timeout = 20
  http.read_timeout = 60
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
  parsed = begin
    JSON.parse(response.body.to_s)
  rescue JSON::ParserError
    { "raw" => response.body.to_s }
  end
  [response.code.to_i, parsed]
end

# 未来某个整点起的一小时事件，避免与其他真实事件混淆
def timed_event(uid, timezone, start_local)
  started = Time.parse(start_local)
  {
    "iCalUID" => "#{UID_PREFIX}#{uid}",
    "summary" => "#{UID_PREFIX}#{uid}",
    "status" => "confirmed",
    "start" => { "dateTime" => started.iso8601, "timeZone" => timezone },
    "end"   => { "dateTime" => (started + 3600).iso8601, "timeZone" => timezone }
  }
end

def all_day_event
  {
    "iCalUID" => ALL_DAY_UID,
    "summary" => ALL_DAY_UID,
    "status" => "confirmed",
    "start" => { "date" => "2026-12-20" },
    "end"   => { "date" => "2026-12-21" }
  }
end

# 六个夹具：三个用于改期/取消/物删除，三个用于时间边界
def fixtures
  soon = (Date.today + 7).strftime("%Y-%m-%dT10:00:00")
  [Fixture.new(uid: "sebas-live-move", summary: "改期用", payload: timed_event("move", "Asia/Shanghai", "#{soon}+08:00")),
   Fixture.new(uid: "sebas-live-delete", summary: "物删除用", payload: timed_event("delete", "Asia/Shanghai", "#{soon}+08:00")),
   Fixture.new(uid: "sebas-live-cancel", summary: "取消用", payload: timed_event("cancel", "Asia/Shanghai", "#{soon}+08:00")),
   # 2026-03-08 02:30 America/New_York 在 DST 缺口里（不存在）。这里按当地墙钟 + 显式偏移给出，
   # 由 provider 决定归一化还是拒绝——两种结果装置都接受，各留各的证据。
   Fixture.new(uid: "dst-gap", summary: "DST 缺口", payload: timed_event("dst-gap", "America/New_York", "2026-03-08T02:30:00-05:00")),
   # 2026-11-01 01:30 America/New_York 出现两次（EDT/EST），两轮同步必须映射到同一 UTC
   Fixture.new(uid: "fall-back", summary: "秋季重复", payload: timed_event("fall-back", "America/New_York", "2026-11-01T01:30:00-04:00")),
   Fixture.new(uid: ALL_DAY_UID, summary: "全天跨时区", payload: all_day_event)]
end

def describe_payload(fixture)
  payload = fixture.payload
  when_ = payload["start"]["dateTime"] || payload["start"]["date"]
  tz = payload["start"]["timeZone"] || "(date-only)"
  "#{payload["iCalUID"]}  #{when_}  #{tz}  #{fixture.summary}"
end

def seed(apply)
  fixtures.each do |fixture|
    puts "IMPORT #{describe_payload(fixture)}"
    next unless apply

    status, body = request(:post, "/events/import", fixture.payload)
    if status == 200
      puts "  ok  id=#{body["id"]} uid=#{body["iCalUID"]} start=#{body.dig("start", "dateTime") || body.dig("start", "date")}"
    else
      puts "  FAIL #{status} #{body["error"].is_a?(Hash) ? body.dig("error", "message") : body}"
    end
  end
  puts(apply ? "完成：上述 6 个夹具已写入 #{calendar_id}" : "dry-run：加 --apply 才会写远端")
end

def mutate(apply)
  puts "PATCH  sebas-live-move   → 改到下一天 15:00 Asia/Shanghai"
  puts "PATCH  sebas-live-cancel → status=cancelled"
  puts "DELETE sebas-live-delete → 物理删除"
  return puts("dry-run：加 --apply 才会改远端") unless apply

  find = ->(uid) { lookup(uid) }
  %w[sebas-live-move sebas-live-cancel sebas-live-delete].each { |uid| find.call(uid) }

  moved = lookup("sebas-live-move")
  unless moved.nil?
    started = Time.parse(moved.dig("start", "dateTime").to_s) + (24 * 3600)
    status, body = request(:patch, "/events/#{moved["id"]}",
                           { "start" => { "dateTime" => started.iso8601, "timeZone" => moved.dig("start", "timeZone") },
                             "end"   => { "dateTime" => (started + 3600).iso8601, "timeZone" => moved.dig("start", "timeZone") } })
    puts "  move: #{status} → #{body.dig("start", "dateTime")}"
  end

  cancelled = lookup("sebas-live-cancel")
  unless cancelled.nil?
    status, body = request(:patch, "/events/#{cancelled["id"]}", { "status" => "cancelled" })
    puts "  cancel: #{status} → status=#{body["status"]}"
  end

  deleted = lookup("sebas-live-delete")
  unless deleted.nil?
    status, = request(:delete, "/events/#{deleted["id"]}")
    puts "  delete: #{status}"
  end
end

def lookup(uid)
  status, body = request(:get, "/events?iCalUID=#{URI.encode_www_form_component(uid)}")
  unless status == 200
    puts "  FAIL lookup #{uid}: #{status}"
    return nil
  end
  items = body["items"] || []
  puts "  found #{uid}: #{items.size}" if items.any?
  items.first
end

def list
  status, body = request(:get, "/events?iCalUID=#{URI.encode_www_form_component(UID_PREFIX)}")
  if status != 200
    puts "FAIL #{status}"
    return
  end
  items = body["items"] || []
  puts "标记事件 #{items.size} 个："
  items.each do |item|
    start = item.dig("start", "dateTime") || item.dig("start", "date")
    puts "  #{item["iCalUID"]}  #{start}  status=#{item["status"]}"
  end
end

def cleanup(apply)
  status, body = request(:get, "/events?iCalUID=#{URI.encode_www_form_component(UID_PREFIX)}")
  items = status == 200 ? (body["items"] || []) : []
  puts "将删除 #{items.size} 个 sebas-live-* 事件"
  return puts("dry-run：加 --apply 才会删") unless apply

  items.each do |item|
    uid = item["iCalUID"].to_s
    next unless uid.start_with?(UID_PREFIX)

    code, = request(:delete, "/events/#{item["id"]}")
    puts "  delete #{uid}: #{code}"
  end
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
