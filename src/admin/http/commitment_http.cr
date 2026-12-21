require "json"
require "http/server"
require "../commitment_admin"

# 承诺与提醒管理面 HTTP 入口（M5.3-WP2 #74）：与 IPC 共用 CommitmentAdmin
# 同一语义实现（scheduling_http 同款注入模式）。路由全部位于 /api/v1 token
# 闸之后（未授权 401 fail-closed，server.cr route 统一处理），本模块只做
# 路由转发与参数收集，不自带语义。
module Sebas
  module Admin
    module HTTP
      module CommitmentHTTPMethods
        # 命令路由表（卡面闭集）：GET 读 / POST 写；返回 true = 已处理
        # 纯路由表转发，分支即路由本身（同 route_api 口径）
        # ameba:disable Metrics/CyclomaticComplexity
        private def commitment_routes(ctx : ::HTTP::Server::Context) : Bool
          handled : Bool = case {ctx.request.method, ctx.request.path}
          when {"GET", "/api/v1/commitments.list"}
            commitment_admin_call(ctx, "commitments.list", query_json(ctx))
          when {"GET", "/api/v1/commitments.get"}
            commitment_admin_call(ctx, "commitments.get", query_json(ctx))
          when {"POST", "/api/v1/commitments.create"}
            commitment_admin_call(ctx, "commitments.create", body_json(ctx))
          when {"POST", "/api/v1/commitments.update"}
            commitment_admin_call(ctx, "commitments.update", body_json(ctx))
          when {"POST", "/api/v1/commitments.pause"}
            commitment_admin_call(ctx, "commitments.pause", body_json(ctx))
          when {"POST", "/api/v1/commitments.snooze"}
            commitment_admin_call(ctx, "commitments.snooze", body_json(ctx))
          when {"POST", "/api/v1/commitments.complete"}
            commitment_admin_call(ctx, "commitments.complete", body_json(ctx))
          when {"POST", "/api/v1/commitments.cancel"}
            commitment_admin_call(ctx, "commitments.cancel", body_json(ctx))
          when {"GET", "/api/v1/checkpoints.list"}
            commitment_admin_call(ctx, "checkpoints.list", query_json(ctx))
          when {"GET", "/api/v1/deliveries.list"}
            commitment_admin_call(ctx, "deliveries.list", query_json(ctx))
          when {"GET", "/api/v1/reminders.list"}
            commitment_admin_call(ctx, "reminders.list", query_json(ctx))
          when {"GET", "/api/v1/today.view"}
            commitment_admin_call(ctx, "today.view", query_json(ctx))
          when {"POST", "/api/v1/today.dayend"}
            commitment_admin_call(ctx, "today.dayend", body_json(ctx))
          when {"GET", "/api/v1/external.objects.list"}
            commitment_admin_call(ctx, "external.objects.list", query_json(ctx))
          when {"GET", "/api/v1/external.failures.list"}
            commitment_admin_call(ctx, "external.failures.list", query_json(ctx))
          when {"GET", "/api/v1/external.collections.list"}
            commitment_admin_call(ctx, "external.collections.list", query_json(ctx))
          when {"POST", "/api/v1/external.sync.trigger"}
            commitment_admin_call(ctx, "external.sync.trigger", body_json(ctx))
          when {"POST", "/api/v1/external.connectors.disable"}
            commitment_admin_call(ctx, "external.connectors.disable", body_json(ctx))
          when {"POST", "/api/v1/external.collections.restore"}
            commitment_admin_call(ctx, "external.collections.restore", body_json(ctx))
          else
            false
          end
          handled
        end

        private def commitment_admin_call(ctx : ::HTTP::Server::Context,
                                          command : String, params : ::JSON::Any) : Bool
          admin = @commitment_admin
          unless admin
            ctx.response.status_code = 503
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "commitment admin not wired"}))
            return false
          end
          code, body = admin.handle(command, params)
          ctx.response.status_code = code
          ctx.response.content_type = "application/json"
          ctx.response.print(body)
          true
        end

        private def query_json(ctx : ::HTTP::Server::Context) : ::JSON::Any
          h = Hash(String, ::JSON::Any).new
          ctx.request.query_params.each { |k, v| h[k] = ::JSON::Any.new(v) }
          ::JSON::Any.new(h)
        end

        private def body_json(ctx : ::HTTP::Server::Context) : ::JSON::Any
          body = ctx.request.body.try(&.gets_to_end)
          parsed = begin
            ::JSON.parse(body.to_s.empty? ? "{}" : body.to_s)
          rescue ::JSON::ParseException
            nil
          end
          parsed = parsed.try(&.as_h?) ? parsed : nil
          parsed || ::JSON::Any.new(Hash(String, ::JSON::Any).new)
        end
      end
    end
  end
end
