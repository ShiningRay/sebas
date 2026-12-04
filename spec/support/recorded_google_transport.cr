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

# 回放命中登记表：只有「handler 真的读到并回放了某个载荷」才会写进来。
#
# 这是「回放空转」的唯一可信证据——文本扫描只能证明名字被人写下，证明不了那条
# 路径被执行。`spec/support/fixture_hits.cr` 在整套 spec 收尾时用它和清单对账。
FIXTURE_HITS = ::Set(String).new

# 读一份回放载荷。
#
# 读的时候就把「替换占位符之后」的文本喂给 JSON 解析器：fixture 是纯数据
# （不含注释、不含 heredoc 残留），缺文件或坏文件必须在这里立刻失败，而不是
# 让适配器拿到半截字符串后报一个看不懂的远端错误。
#
# `record_hit: false` 供「清单完整性检查」使用：那是检查工具在读文件，不是回放，
# 记进命中表会把从未回放的载荷伪装成已回放。
def google_fixture(name : String, vars : Hash(String, String) = {} of String => String,
                   record_hit : Bool = true) : String
  path = GOOGLE_FIXTURE_DIR / "#{name}.json"
  raise "缺少 Google fixture：#{path}（M6.8-WP3 要求回放载荷外置到 spec/fixtures/calendar/google）" unless ::File.exists?(path)

  text = ::File.read(path, encoding: "UTF-8").strip
  vars.each { |key, value| text = text.gsub("{{#{key}}}", value) }
  begin
    ::JSON.parse(text)
  rescue ex : ::JSON::ParseException
    raise "Google fixture 不是合法 JSON：#{name}.json（替换占位符之后）：#{ex.message}"
  end
  FIXTURE_HITS << "google/#{name}" if record_hit
  text
end
