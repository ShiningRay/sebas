require "http/server"
require "json"
require "./auth"
require "./facade"

module Sebas
  module Mcp
    module Server
      # `/mcp` 路由（契约 §9.1）：独立鉴权、仅 POST、请求体上限 1 MiB。
      # 401 = 凭据缺失/未知；403 = principal 越权（由 facade 返回）。
      class HttpHandler
        include ::HTTP::Handler
        MAX_BODY = 1_048_576

        def initialize(@auth : TokenAuth, @facade : Facade, @path : String = "/mcp")
        end

        def call(context : ::HTTP::Server::Context) : Nil
          request = context.request
          unless request.path == @path
            respond(context, 404, "not found")
            return
          end
          unless request.method == "POST"
            context.response.headers["Allow"] = "POST"
            respond(context, 405, "method not allowed")
            return
          end
          principal = @auth.authenticate(request.headers["Authorization"]?)
          unless principal
            respond(context, 401, %({"error":"unauthorized"}))
            return
          end
          body = request.body.try(&.gets_to_end) || ""
          if body.bytesize > MAX_BODY
            respond(context, 413, %({"error":"body too large"}))
            return
          end
          response = @facade.handle(body, principal)
          respond(context, response.status, response.body)
        rescue ::Exception
          respond(context, 500, %({"error":"internal error"}))
        end

        private def respond(context : ::HTTP::Server::Context, status : Int32, body : String) : Nil
          context.response.status_code = status
          context.response.content_type = "application/json"
          context.response.print(body)
        end
      end
    end
  end
end
