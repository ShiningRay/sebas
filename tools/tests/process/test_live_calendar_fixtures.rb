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
    # 夹具工具会把「标记名 → 服务端 UID」写进证据目录；不隔离的话，跑契约就会
    # 覆盖开发者 tmp/live-calendar 里真机采集的 graph-uid-map.json，让已采集的
    # 证据事后无法复核（2026-12-04 实际发生过）。
    @evidence_dir = Dir.mktmpdir("sebas-live-fixtures-")
  end

  def teardown
    @server.close
    @thread.join(2)
    FileUtils.remove_entry(@evidence_dir) if @evidence_dir && File.exist?(@evidence_dir)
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
    elsif method == "POST" && path.match?(%r{/me(/[^/]+)?/events(\?|\z)})
      # Graph：POST /me/events（mailbox 缺省即 me）。调用方给的 subject 是标记名，
      # iCalUId 由服务端重生成——夹具只能靠 subject 认。
      data = JSON.parse(body.to_s)
      id = "graph-#{@payloads.size + 1}"
      stored = data.merge(
        "id" => id,
        "iCalUId" => "040000008200E000#{@payloads.size}",
        "subject" => data["subject"].to_s
      )
      @payloads[id] = stored
      ["201 Created", stored]
    elsif method == "POST" && path.match?(%r{/events/[^/]+/cancel\z})
      id = path[%r{/events/([^/]+)/cancel}, 1]
      @payloads.delete(id)
      ["202 Accepted", { "@odata.context" => "cancel" }]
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
      ["200 OK", { "items" => matching_items(path), "value" => matching_items(path) }]
    else
      ["404 Not Found", { "error" => "unexpected #{method} #{path}" }]
    end
  end

  # 与真实 Google 一致：自由文本 `q=` 只搜 summary/description/location，
  # **不索引 iCalUID**。桩必须复刻这一点，否则「q= 搜不到 → 退回宽时间窗扫描」
  # 这条兜底逻辑在契约里永远触发不到。
  def matching_items(path)
    query = URI.decode_www_form(path[/\?(.*)\z/, 1].to_s).to_h
    term = query["q"]
    return items if term.nil? || term.empty?

    items.select do |item|
      [item["summary"], item["description"], item["location"]]
        .compact.any? { |text| text.to_s.downcase.include?(term.downcase) }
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

  def run_tool(*args, provider: "google")
    env = {
      "SEBAS_LIVE_API_ROOT" => "http://127.0.0.1:#{@port}",
      "SEBAS_LIVE_TOKEN" => "stub-token",
      "SEBAS_LIVE_COLLECTION" => "stub-calendar",
      # 必须显式钉住 provider：脚本会读仓库根的 .env.test，而开发机上那个文件
      # 往往正指向真实 provider（例如 microsoft）。不钉住的话断言会被本机配置带偏，
      # 表现成「Google 用例突然跑在 Graph 后端的请求形状上」。
      "SEBAS_LIVE_PROVIDER" => provider,
      # 证据目录必须隔离到临时目录，绝不许写进真实的 tmp/live-calendar。
      "SEBAS_LIVE_EVIDENCE_DIR" => @evidence_dir,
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

  # Google 的 `q=` 不索引 iCalUID：标记名只写在 iCalUID 里的夹具永远搜不到，
  # list 报「0 个」、cleanup 静默不删（2026-12-04 真机上就是这样留下四个残留）。
  # 所以标记名必须同时进 summary。
  def test_google_seed_puts_the_marker_into_the_summary
    output, code, requests = run_tool("seed", "--apply")

    assert_equal 0, code, output
    imports = requests.select { |r| r[:path]&.include?("/events/import") }
    assert_equal 6, imports.size, output
    imports.each do |req|
      payload = JSON.parse(req[:body])
      assert payload["summary"].start_with?(PREFIX),
             "summary 必须带标记名，否则 q= 搜不到：#{payload["summary"].inspect}"
      assert_equal payload["iCalUID"], payload["summary"].split(" ").first
    end
  end

  # 早期版本的夹具 summary 里没有标记名。cleanup 必须靠「宽时间窗扫描 + 客户端前缀过滤」
  # 把它们也找出来，否则残留会一直躺在维护者的真实日历里。
  def test_google_list_falls_back_to_wide_window_when_q_misses
    @payloads["ev-legacy"] = { "id" => "ev-legacy", "iCalUID" => "#{PREFIX}legacy", "summary" => "旧夹具" }
    output, code, requests = run_tool("list")

    assert_equal 0, code, output
    listings = requests.select { |r| r[:method] == "GET" && r[:path].include?("/events") }
    assert_equal 2, listings.size, "q= 搜不到时应再扫一次宽时间窗：#{listings.map { |r| r[:path] }}"
    assert_includes listings[0][:path], "q=#{PREFIX}"
    assert_includes URI.decode_www_form_component(listings[1][:path]), "timeMin=2000-01-01T00:00:00Z"
    assert_includes output, "标记事件 1 个"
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

  # Graph 后端的请求形状与 Google 有三处硬差异，写错就会在真机上静默失效：
  #   1. 建事件走 POST /me/events，且不能传 iCalUId（服务端重生成），只能靠 subject 认夹具；
  #   2. 列出必须用 $filter=startswith(subject,...)（iCalUID 前缀匹配是 Google 专属）；
  #   3. 取消走 POST /events/{id}/cancel（202），不是 PATCH status=cancelled。
  def test_graph_seed_posts_to_me_events_without_icaluid
    output, code, requests = run_tool("seed", "--apply", provider: "graph")

    assert_equal 0, code, output
    posts = requests.select { |r| r[:method] == "POST" }
    assert_equal 6, posts.size, output
    posts.each do |req|
      assert_match(%r{/me/events\z}, req[:path], "Graph 建事件必须是 POST /me/events")
      payload = JSON.parse(req[:body])
      refute payload.key?("iCalUId"), "Graph 不接受调用方指定 iCalUId"
      assert payload["subject"].start_with?(PREFIX), "必须靠 subject 标记夹具"
    end

    # 证据目录必须落在临时目录里：这条断言钉住 run_tool 注入的 SEBAS_LIVE_EVIDENCE_DIR。
    # 少了它，把注入删掉也不会红——工具会静默改写仓库里的 tmp/live-calendar（2026-12-04
    # 就是这样把真机采到的 uid-map 覆盖成桩值的）。
    uid_map_path = File.join(@evidence_dir, "graph-uid-map.json")
    assert File.exist?(uid_map_path), "seed 必须把 uid 映射写进隔离的证据目录：#{uid_map_path}"
    recorded = JSON.parse(File.read(uid_map_path))
    assert_equal 6, recorded.size, "六个夹具都应记录到服务端返回的 iCalUId"
  end

  def test_graph_list_uses_startswith_filter
    run_tool("seed", "--apply", provider: "graph")
    output, code, requests = run_tool("list", provider: "graph")

    assert_equal 0, code, output
    listing = requests.find { |r| r[:method] == "GET" && r[:path].include?("/events") }
    refute_nil listing
    assert_includes URI.decode_www_form_component(listing[:path]), "startswith(subject,'#{PREFIX}')"
    assert_includes output, "标记事件 6 个"
  end

  def test_graph_mutate_cancels_via_cancel_endpoint
    run_tool("seed", "--apply", provider: "graph")
    output, code, requests = run_tool("mutate", "--apply", provider: "graph")

    assert_equal 0, code, output
    cancels = requests.select { |r| r[:method] == "POST" && r[:path].include?("/cancel") }
    assert_equal 1, cancels.size, "Graph 取消必须走 POST /events/{id}/cancel"
    assert_equal 1, requests.count { |r| r[:method] == "PATCH" }, "只有改期用 PATCH"
    assert_equal 1, requests.count { |r| r[:method] == "DELETE" }
  end
end
