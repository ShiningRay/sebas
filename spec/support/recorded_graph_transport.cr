require "json"
require "../../src/orchestration/calendar/http_transport"

# 录制回放 HTTP 桩（记录请求方法/URL/请求头/请求体并按路由回放）。
#
# M6.8-WP3（#530）把它从 `spec/orchestration/calendar/microsoft_graph_adapter_spec.cr` 里
# 抽到 support，回放载荷统一走 `spec/fixtures/calendar/microsoft/`。
class RecordedGraphTransport < ::Sebas::Orchestration::Calendar::HttpTransport
  record Call, method : String, url : String, headers : Hash(String, String), body : String?

  getter calls = [] of Call

  @handler : Proc(Call, ::Sebas::Orchestration::Calendar::HttpResponse)

  def initialize(&@handler : Call -> ::Sebas::Orchestration::Calendar::HttpResponse)
  end

  def request(method : String, url : String,
              headers : Hash(String, String), body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    call = Call.new(method, url, headers.dup, body)
    @calls << call
    @handler.call(call)
  end
end

GRAPH_FIXTURE_DIR = ::Path[__DIR__, "..", "fixtures", "calendar", "microsoft"].expand

# 读一份回放载荷。
#
# `vars` 用于替换 fixture 里的 `{{...}}` 占位符：录制载荷里的 `@odata.nextLink` 等链接与
# 各用例构造的基址同源，占位符让同一份 fixture 在基址变化时仍然自洽（而不是把某个
# 具体基址写死进数据）。替换之后立刻做 JSON 解析校验，缺文件或坏文件在这里失败。
def graph_fixture(name : String, vars : Hash(String, String) = {} of String => String,
                  record_hit : Bool = true) : String
  path = GRAPH_FIXTURE_DIR / "#{name}.json"
  raise "缺少 Graph fixture：#{path}（M6.8-WP3 要求回放载荷外置到 spec/fixtures/calendar/microsoft）" unless ::File.exists?(path)

  text = ::File.read(path, encoding: "UTF-8").strip
  vars.each { |key, value| text = text.gsub("{{#{key}}}", value) }
  begin
    ::JSON.parse(text)
  rescue ex : ::JSON::ParseException
    raise "Graph fixture 不是合法 JSON：#{name}.json（替换占位符之后）：#{ex.message}"
  end
  FIXTURE_HITS << "microsoft/#{name}" if record_hit
  text
end
