require "json"
require "uri"

# M6.8-WP3（#530）：请求形状基线。
#
# 回放载荷外置到 fixture 之后，桩只负责「回放响应」；请求形状（方法、路径、关键查询参数、
# 关键请求头）必须另有一份能被比较的基线，否则客户端把 `Prefer` 头写丢、把 `syncToken`
# 参数名改成 `sync_token`，回放照样绿——这正是本卡要堵的漏。
#
# `forbidden_query` 记录「**不许出现**的查询参数」：有些约束是「不发」，比如 Google
# 绝不传 `singleEvents=true`（会展开重复系列、拿不到稳定 syncToken）。这类约束用
# 「基线里有这个键」表达不出来，只能显式列成禁止项。
record ShapeExpectation,
  case_name : String,
  method : String,
  path : String,
  query : Hash(String, String),
  headers : Hash(String, String),
  forbidden_query : Array(String) = [] of String

# 从候选（请求方法、完整 URL、请求头）里挑出与基线不一致的地方。
def shape_problems(expectation : ShapeExpectation, method : String, url : String,
                   headers : Hash(String, String)) : Array(String)
  problems = [] of String
  problems << "方法 #{method} ≠ 基线 #{expectation.method}" if method != expectation.method

  uri = ::URI.parse(url)
  if uri.path != expectation.path
    problems << "路径 #{uri.path} ≠ 基线 #{expectation.path}"
  end

  actual_query = uri.query_params.to_h
  expectation.query.each do |key, value|
    if actual_query[key]? != value
      problems << "查询参数 #{key}=#{actual_query[key]? || "（缺失）"} ≠ 基线 #{value}"
    end
  end

  expectation.forbidden_query.each do |key|
    if actual_query.has_key?(key)
      problems << "查询参数 #{key}=#{actual_query[key]} 不该出现（基线禁止该参数）"
    end
  end

  expectation.headers.each do |key, value|
    if headers[key]? != value
      problems << "请求头 #{key}=#{headers[key]? || "（缺失）"} ≠ 基线 #{value}"
    end
  end

  problems
end

# 读取某个 provider 的形状基线（`_shapes.json`）。
def load_shape_baseline(provider : String) : Array(ShapeExpectation)
  dir = case provider
        when "google"    then GOOGLE_FIXTURE_DIR
        when "microsoft" then GRAPH_FIXTURE_DIR
        else                  raise "未知 provider：#{provider}"
        end
  path = dir / "_shapes.json"
  raise "缺少形状基线：#{path}" unless ::File.exists?(path)

  ::JSON.parse(::File.read(path, encoding: "UTF-8")).as_a.map do |entry|
    forbidden = entry["forbidden_query"]?.try(&.as_a.map(&.as_s)) || [] of String
    ShapeExpectation.new(
      case_name: entry["case"].as_s,
      method: entry["method"].as_s,
      path: entry["path"].as_s,
      query: entry["query"].as_h.transform_values(&.as_s),
      headers: entry["headers"].as_h.transform_values(&.as_s),
      forbidden_query: forbidden,
    )
  end
end
