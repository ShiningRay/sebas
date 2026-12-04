# frozen_string_literal: true

# tools/live_calendar_fixtures.rb 的离线契约。
#
# 这个脚本会往真实日历写数据（导入/改期/取消/删除），一旦请求形状错了，
# 代价是维护者的真实日历被写脏，而且只在发版门禁时才被发现。所以这里用本地桩
# 把四条动作的请求形状固定下来，不进网络。
#
# 重点回归两条历史缺陷：
#   1. 列出标记事件曾经用 `?iCalUID=sebas-live-` —— Google 的 iCalUID 只支持精确匹配，
#      前缀筛选会被当成一个不存在的 UID，结果永远「0 个事件」，cleanup 静默什么都没删；
#   2. 改期一度只加 24 小时，与文档承诺的「下一天 15:00」不符。

require_relative "../support/boot"
require "socket"
require "json"
require "uri"
require "open3"

class LiveCalendarFixturesTest < Minitest::Test
  SCRIPT = RepoPaths.join("tools", "live_calendar_fixtures.rb")
  PREFIX = "sebas-live-"

  def setup
    @requests = []
    @payloads = {}
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @thread = Thread.new { serve }
    @thread.abort_on_exception = true
  end

  def teardown
    @server.close
    @thread.join(2)
  end

  def serve
    loop do
      client = @server.accept
      request_line = client.gets
      break if request_line.nil?

      method, path, = request_line.split(" ")
      headers = {}
      while (line = client.gets) && line.strip != ""
        key, value = line.split(":", 2)
        headers[key.downcase] = value.strip
      end
      body = headers["content-length"] ? client.read(headers["content-length"].to_i) : nil
      @requests << { method: method, path: path, body: body }

      status, payload = respond(method, path, body)
      write_response(client, status, payload)
    end
  rescue IOError, Errno::EBADF
    # 关停
  end

  def respond(method, path, body)
    if path.include?("/events/import")
      data = JSON.parse(body.to_s)
      id = "ev-#{data["iCalUID"]}"
      @payloads[id] = data
      ["200 OK", data.merge("id" => id)]
    elsif (id = path[%r{/events/([^/?]+)}, 1]) && method == "DELETE"
      @payloads.delete(id)
      ["204 No Content", nil]
    elsif (id = path[%r{/events/([^/?]+)}, 1]) && method == "PATCH"
      @payloads[id] = @payloads[id].merge(JSON.parse(body.to_s))
      ["200 OK", @payloads[id]]
    elsif path.include?("/events") && path.include?("iCalUID=")
      wanted = URI.decode_www_form_component(path[/iCalUID=([^&]+)/, 1].to_s)
      ["200 OK", { "items" => items.select { |item| item["iCalUID"] == wanted } }]
    elsif path.include?("/events")
      ["200 OK", { "items" => items }]
    else
      ["404 Not Found", { "error" => "unexpected #{method} #{path}" }]
    end
  end

  def items
    @payloads.map { |id, data| data.merge("id" => id) }
  end

  def write_response(client, status, payload)
    text = payload ? JSON.generate(payload) : ""
    client.print("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\n" \
                 "Content-Length: #{text.bytesize}\r\nConnection: close\r\n\r\n#{text}")
    client.close
  end

  def run_tool(*args)
    env = {
      "SEBAS_LIVE_API_ROOT" => "http://127.0.0.1:#{@port}",
      "SEBAS_LIVE_TOKEN" => "stub-token",
      "SEBAS_LIVE_COLLECTION" => "stub-calendar",
    }
    before = @requests.size
    output, status = Open3.capture2e(env, RbConfig.ruby, SCRIPT, *args)
    [output, status.exitstatus, @requests[before..] || []]
  end

  def test_seed_imports_six_fixtures
    output, code, requests = run_tool("seed", "--apply")

    assert_equal 0, code, output
    assert_equal 6, requests.count { |r| r[:path]&.include?("/events/import") }
    assert_includes output, "sebas-live-dst-gap"
    assert_includes output, "sebas-live-all-day"
  end

  def test_list_filters_by_q_not_by_icaluid_prefix
    run_tool("seed", "--apply")
    output, code, requests = run_tool("list")

    assert_equal 0, code, output
    listing = requests.find { |r| r[:path]&.include?("/events") }
    refute_nil listing
    assert_includes listing[:path], "q=#{PREFIX}"
    refute_match(/iCalUID=#{Regexp.escape(PREFIX)}/, listing[:path])
    assert_includes output, "标记事件 6 个"
  end

  def test_mutate_moves_to_next_day_1500_cancels_and_deletes
    run_tool("seed", "--apply")
    output, code, requests = run_tool("mutate", "--apply")

    assert_equal 0, code, output
    patches = requests.select { |r| r[:method] == "PATCH" }
    assert_equal 2, patches.size, "改期 + 取消各一次"

    moved = patches.find { |r| r[:path].include?("ev-sebas-live-move") }
    refute_nil moved
    start = JSON.parse(moved[:body])["start"]["dateTime"]
    assert_match(/T15:00:00/, start, "文档承诺改到「下一天 15:00」，不是仅 +24 小时")
    assert_equal 1, requests.count { |r| r[:method] == "DELETE" }
  end

  def test_cleanup_deletes_every_marked_event
    run_tool("seed", "--apply")
    output, code, requests = run_tool("cleanup", "--apply")

    assert_equal 0, code, output
    assert_equal 6, requests.count { |r| r[:method] == "DELETE" }
  end

  def test_dry_run_touches_nothing
    output, code, requests = run_tool("seed")

    assert_equal 0, code, output
    assert_empty requests, "dry-run 不能发任何请求"
    assert_includes output, "dry-run"
  end
end
