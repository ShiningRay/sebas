require "json"
require "http/server"
require "../projection_admin"

# 受控投影管理面 HTTP 入口（M7.1-WP2 #89）：与 IPC 共用 ProjectionAdmin
# 同一语义实现（commitment_http 同款注入模式）。路由位于 /api/v1 token 闸
# 之后（server.cr 统一 401），本模块只做路由转发与参数收集。
module Sebas
  module Admin
    module HTTP
      module ProjectionHTTPMethods
        # 命令路由表（卡面闭集）：GET 读 / POST 写；返回 true = 已处理
        private def projection_routes(ctx : ::HTTP::Server::Context) : Bool
          handled : Bool = case {ctx.request.method, ctx.request.path}
          when {"GET", "/api/v1/projections.list"}
            projection_admin_call(ctx, "projections.list", projection_query_json(ctx))
          when {"POST", "/api/v1/projections.revoke"}
            projection_admin_call(ctx, "projections.revoke", projection_body_json(ctx))
          else
            false
          end
          handled
        end

        private def projection_admin_call(ctx : ::HTTP::Server::Context,
                                          command : String, params : ::JSON::Any) : Bool
          admin = @projection_admin
          unless admin
            ctx.response.status_code = 503
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "projection admin not wired"}))
            return true
          end
          code, body = admin.handle(command, params)
          ctx.response.status_code = code
          ctx.response.content_type = "application/json"
          ctx.response.print(body)
          true
        end

        private def projection_query_json(ctx : ::HTTP::Server::Context) : ::JSON::Any
          h = Hash(String, ::JSON::Any).new
          ctx.request.query_params.each { |k, v| h[k] = ::JSON::Any.new(v) }
          ::JSON::Any.new(h)
        end

        private def projection_body_json(ctx : ::HTTP::Server::Context) : ::JSON::Any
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
