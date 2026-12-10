require "base64"
require "digest/sha256"
require "../calendar/http_transport"
require "./projection"

# CalDAV 条件写传输（M7 #643；契约 calendar-adapter-contract.md §9）。
#
# 为什么单独一个文件：`ReadOnlyCalendarAdapter` 的护栏（caldav_adapter.cr 顶部）
# 禁止读适配器发 PUT/POST/DELETE，而受控投影需要写与撤销。这里按 §9 的边界
# 另开写端口，只经 `ProjectionTransport` 暴露给 `ProjectionWriter` /
# `ProjectionRevoker`，读适配器接口保持只读。
#
# 三条语义：
# 1. 条件写：新建用 `If-None-Match: *`，更新用 `If-Match: <etag>`；服务端
#    412 一律折算成 `conflicted`，绝不重发覆盖。
# 2. 撤销：`DELETE` 带 `If-Match`；404/410 折算 `absent`（已经不存在，按已撤销
#    记账），412 折算 `conflicted`。
# 3. 能力探测：CalDAV 的条件写由 `If-Match` 语义保证，恒报 `supported`；
#    服务端不支持时会在写入时以 4xx 暴露，而不是在这里假装支持。
module Sebas
  module Orchestration
    module Calendar
      class CalDAVProjectionTransport < ProjectionTransport
        ICS_SUFFIX        = ".ics"
        @auth_header : String?
        CONDITIONAL_WRITE = "supported"

        def initialize(base_url : String, @collection_path : String,
                       username : String? = nil, password : String? = nil,
                       bearer_token : String? = nil,
                       @transport : HttpTransport = LiveHttpTransport.new)
          @base_url = base_url.rstrip('/')
          @collection_path = @collection_path.strip
          @auth_header = build_auth_header(username, password, bearer_token)
        end

        def probe(target : ProjectionTarget) : CapabilityProbe?
          CapabilityProbe.new(CONDITIONAL_WRITE)
        end

        def write(target : ProjectionTarget, member : WriteMember,
                  idempotency_key : String) : WriteOutcome
          url, uid = member_url(target, member, idempotency_key)
          headers = base_headers
          conditional_headers(headers, member)
          case member.operation
          when "delete"
            response = @transport.request("DELETE", url, headers)
            delete_outcome(response, url)
          else
            headers["Content-Type"] = "text/calendar; charset=utf-8"
            response = @transport.request("PUT", url, headers, member.payload)
            put_outcome(response, url, uid, member.operation)
          end
        end

        def revoke(target : ProjectionTarget, remote_ref : String,
                   etag : String?) : RevokeOutcome
          headers = base_headers
          headers["If-Match"] = etag if etag && !etag.empty?
          response = @transport.request("DELETE", resolve_url(remote_ref), headers)
          case response.status_code
          when 200, 204, 207
            RevokeOutcome.new("revoked", etag)
          when 404, 410
            RevokeOutcome.new("absent", nil, "absent")
          when 412
            RevokeOutcome.new("conflicted", response.header("ETag"), "conflicted")
          else
            RevokeOutcome.new("failed", nil, "http_#{response.status_code}")
          end
        end

        # 写请求的远端地址：优先用成员自带的 remote_ref（更新/删除），否则在集合
        # 下按主体派生一个稳定文件名，保证重放同一成员落在同一 UID。
        private def member_url(target : ProjectionTarget, member : WriteMember,
                               idempotency_key : String) : Tuple(String, String)
          if ref = member.remote_ref
            return {resolve_url(ref), uid_of(ref)}
          end
          leaf = "#{sanitize(member.subject_id)}-#{stable_token(member.subject_id, target, idempotency_key)}#{ICS_SUFFIX}"
          {resolve_url(member_path(leaf)), leaf}
        end

        # 集合路径与成员文件名拼成 POSIX 路径（#649）。
        #
        # 不用 `File.join`：Windows 上它产出反斜杠（服务器直接 400），且集合路径
        # 不带尾斜杠时 `File.join("/a/work", leaf)` 的结果取决于实现，容易拼出
        # `.../workxxx.ics`。这里只做一件事：去尾斜杠后补一个 `/`。
        private def member_path(leaf : String) : String
          base = @collection_path.strip.rstrip('/')
          base.empty? ? "/#{leaf}" : "#{base}/#{leaf}"
        end

        private def uid_of(ref : String) : String
          leaf = ref.split('/').last? || ref
          leaf.ends_with?(ICS_SUFFIX) ? leaf[0, leaf.size - ICS_SUFFIX.size] : leaf
        end

        private def stable_token(subject_id : String, target : ProjectionTarget,
                                 idempotency_key : String) : String
          digest = Digest::SHA256.hexdigest("#{target.key}\u0000#{subject_id}\u0000#{idempotency_key}")
          digest[0, 12]
        end

        private def sanitize(value : String) : String
          cleaned = value.gsub(/[^A-Za-z0-9_.-]/, "-")
          cleaned.empty? ? "entry" : cleaned[0, Math.min(64, cleaned.size)]
        end

        private def conditional_headers(headers : Hash(String, String), member : WriteMember) : Nil
          if etag = member.etag
            headers["If-Match"] = etag unless etag.empty?
          else
            headers["If-None-Match"] = "*"
          end
        end

        private def put_outcome(response : HttpResponse, url : String, uid : String,
                                operation : String) : WriteOutcome
          path = relative_path(url)
          case response.status_code
          when 201, 202
            WriteOutcome.new("created", path, etag_of(response, uid))
          when 200, 204, 207
            if operation == "update"
              WriteOutcome.new("updated", path, etag_of(response, uid))
            else
              WriteOutcome.new("created", path, etag_of(response, uid))
            end
          when 412
            WriteOutcome.new("conflicted", path, response.header("ETag"), "conflicted")
          when 409
            WriteOutcome.new("conflicted", path, response.header("ETag"), "conflicted")
          when 404
            WriteOutcome.new("absent", path, nil, "absent")
          else
            WriteOutcome.new("failed", nil, nil, "http_#{response.status_code}")
          end
        end

        private def delete_outcome(response : HttpResponse, url : String) : WriteOutcome
          path = relative_path(url)
          case response.status_code
          when 200, 204, 207
            WriteOutcome.new("deleted", path)
          when 404, 410
            WriteOutcome.new("absent", path, nil, "absent")
          when 412
            WriteOutcome.new("conflicted", path, response.header("ETag"), "conflicted")
          else
            WriteOutcome.new("failed", nil, nil, "http_#{response.status_code}")
          end
        end

        private def etag_of(response : HttpResponse, uid : String) : String?
          etag = response.header("ETag")
          return etag if etag && !etag.empty?

          # 有些服务端（含 iCloud 的部分路径）PUT 不回 ETag；用返回体里的
          # GETETAG 兜底，仍没有就留 nil，由 writer 记 unknown 而不是编造版本。
          match = response.body.match(/getetag>(?<etag>[^<]*)</i)
          match.try(&.["etag"])
        end

        private def relative_path(url : String) : String
          uri = ::URI.parse(url)
          uri.path.empty? ? url : uri.path
        end

        private def resolve_url(path_or_url : String) : String
          return path_or_url if path_or_url.starts_with?("http://") || path_or_url.starts_with?("https://")

          joined = path_or_url.starts_with?('/') ? path_or_url : "/#{path_or_url}"
          "#{@base_url}#{joined}"
        end

        private def base_headers : Hash(String, String)
          headers = {
            "Accept"     => "text/calendar",
            "User-Agent" => "Sebas/0.4 (caldav projection)",
          }
          if value = @auth_header
            headers["Authorization"] = value
          end
          headers
        end

        private def build_auth_header(username : String?, password : String?,
                                      bearer_token : String?) : String?
          if token = bearer_token
            return "Bearer #{token}"
          end
          if user = username
            return "Basic #{Base64.strict_encode("#{user}:#{password || ""}")}"
          end
          nil
        end
      end
    end
  end
end
