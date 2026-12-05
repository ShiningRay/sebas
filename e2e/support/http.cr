# e2e 传输薄封装（M6.9-WP3 #535）
#
# 真机用例共享同一条传输：按 `limits.max_api_calls` 计数、对幂等读请求做一次有限重试，
# 并给 PUT / PROPFIND 这类写路径与 ETag 读取一个统一入口。
# 它只管传输层——不解析 ICAL/XML（ETag 除外），也不把远端错误吞成「通过」。
require "http/client"
require "xml"
require "../../src/orchestration/calendar/http_transport"

# 与适配器共用命名空间；整个 e2e 用例树只在这里定义一次 Cal。
alias Cal = Sebas::Orchestration::Calendar

module E2E
  # 超过 `limits.max_api_calls` 立即失败：e2e 面对真实账号，写错循环不能把配额刷爆。
  class ApiBudgetExceeded < Exception
  end

  # 真实 HTTP 传输：包一层 `Cal::LiveHttpTransport`，计数 + 幂等读重试。
  class Http < Cal::HttpTransport
    IDEMPOTENT_METHODS = {"GET", "HEAD", "PROPFIND", "REPORT", "OPTIONS"}
    RETRYABLE_STATUS   = {408, 425, 429, 500, 502, 503, 504}
    MAX_ATTEMPTS       = 2

    getter calls : Int32 = 0
    getter limit : Int32

    def initialize(@limit : Int32 = 300, @inner : Cal::HttpTransport = Cal::LiveHttpTransport.new)
    end

    def request(method : String, url : String, headers : Hash(String, String),
                body : String? = nil) : Cal::HttpResponse
      attempt = 0
      loop do
        attempt += 1
        count_call!(method)
        response = @inner.request(method, url, headers, body)
        return response unless retry?(method, response.status_code, attempt)
        sleep 1.second
      end
    end

    def get(url : String, headers : Hash(String, String) = {} of String => String) : Cal::HttpResponse
      request("GET", url, headers)
    end

    def post(url : String, headers : Hash(String, String), body : String) : Cal::HttpResponse
      request("POST", url, headers, body)
    end

    def put(url : String, headers : Hash(String, String), body : String) : Cal::HttpResponse
      request("PUT", url, headers, body)
    end

    def delete(url : String, headers : Hash(String, String) = {} of String => String) : Cal::HttpResponse
      request("DELETE", url, headers)
    end

    def propfind(url : String, headers : Hash(String, String), body : String) : Cal::HttpResponse
      request("PROPFIND", url, headers.merge({"Content-Type" => "application/xml; charset=utf-8"}), body)
    end

    # 读单资源 ETag。CalDAV 服务端对 GET 的 ETag 头支持参差，PROPFIND 更稳。
    def propfind_etag(url : String, headers : Hash(String, String) = {} of String => String,
                      depth : String = "0") : String?
      response = propfind(url, headers.merge({"Depth" => depth}), ETAG_PROPFIND_BODY)
      return unless {200, 207}.includes?(response.status_code)
      etag_from_xml(response.body)
    end

    ETAG_PROPFIND_BODY = <<-XML
      <?xml version="1.0" encoding="utf-8"?>
      <D:propfind xmlns:D="DAV:"><D:prop><D:getetag/></D:prop></D:propfind>
      XML

    private def count_call!(method : String) : Nil
      @calls += 1
      return if @calls <= @limit
      raise ApiBudgetExceeded.new("e2e API 调用次数超限（#{@calls} > #{@limit}，最近一次 #{method}）")
    end

    private def retry?(method : String, status_code : Int32, attempt : Int32) : Bool
      attempt < MAX_ATTEMPTS &&
        IDEMPOTENT_METHODS.includes?(method.upcase) &&
        RETRYABLE_STATUS.includes?(status_code)
    end

    private def etag_from_xml(body : String) : String?
      doc = XML.parse(body)
      text = first_element_text(doc, "getetag")
      text.try(&.strip)
    rescue XML::Error
      nil
    end

    private def first_element_text(node : XML::Node, local_name : String) : String?
      return node.content if node.element? && node.name.split(':').last == local_name
      node.children.each do |child|
        if found = first_element_text(child, local_name)
          return found
        end
      end
      nil
    end
  end
end
