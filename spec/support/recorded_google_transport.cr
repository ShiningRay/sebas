require "json"
require "../../src/orchestration/calendar/http_transport"

# 录制回放 HTTP 桩（记录请求方法/URL/请求头/请求体并按路由回放）。
#
# M6.8-WP3（#530）把它从 `spec/orchestration/calendar/google_calendar_adapter_spec.cr` 里
# 抽到 support，避免两份 spec 各自定义同名类；回放载荷也不再内联，统一走
# `spec/fixtures/calendar/google/` 下的 fixture 文件（`_meta.json` 记来源）。
class RecordedGoogleTransport < ::Sebas::Orchestration::Calendar::HttpTransport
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

# `spec/fixtures/calendar/google` 的绝对定位（编译期取自本文件所在目录）。
GOOGLE_FIXTURE_DIR = ::Path[__DIR__, "..", "fixtures", "calendar", "google"].expand

# 读一份回放载荷。
#
# 每次都做 JSON 解析校验：fixture 是纯数据（不含注释、不含 heredoc 残留），
# 坏文件必须在读取时立刻失败，而不是让适配器拿到半截字符串后报一个看不懂的错。
def google_fixture_json(name : String) : ::JSON::Any
  path = GOOGLE_FIXTURE_DIR / "#{name}.json"
  raise "缺少 Google fixture：#{path}（M6.8-WP3 要求回放载荷外置到 spec/fixtures/calendar/google）" unless ::File.exists?(path)
  ::JSON.parse(::File.read(path, encoding: "UTF-8"))
rescue ex : ::JSON::ParseException
  raise "Google fixture 不是合法 JSON：#{name}.json：#{ex.message}"
end

def google_fixture(name : String, vars : Hash(String, String) = {} of String => String) : String
  path = GOOGLE_FIXTURE_DIR / "#{name}.json"
  raise "缺少 Google fixture：#{path}（M6.8-WP3 要求回放载荷外置到 spec/fixtures/calendar/google）" unless ::File.exists?(path)
  text = ::File.read(path, encoding: "UTF-8").strip
  vars.each { |key, value| text = text.gsub("{{#{key}}}", value) }
  text
end
