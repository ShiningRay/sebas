require "../web/assets"

module Sebas
  module Admin
    module HTTP
      # 静态资产与安全头（M9.1-WP2 #678）：同源同端口，不做 CORS，不改监听地址；
      # 资产编译期嵌入（`Sebas::Admin::Web::Assets`），运行时零目录依赖。
      module StaticRoutes
        # CSP 禁内联脚本、禁外部 CDN；connect-src 限同源（SSE 与 API 都走同源）。
        CSP = "default-src 'self'; script-src 'self'; style-src 'self'; " \
              "img-src 'self' data:; connect-src 'self'; font-src 'self'; " \
              "object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"

        STATIC_PATHS = %w[/ /index.html /assets/app.js /assets/app.css]

        private def static_path?(path : String) : Bool
          STATIC_PATHS.includes?(path)
        end

        # 静态资源响应：无条件安全头 + 白名单路径 + GET/HEAD。
        # 返回 false 表示不是静态路径，调用方继续既有分流。
        private def serve_static(ctx : ::HTTP::Server::Context) : Bool
          path = ctx.request.path
          return false unless static_path?(path)
          apply_security_headers(ctx)
          method = ctx.request.method
          unless method == "GET" || method == "HEAD"
            ctx.response.status_code = 405
            ctx.response.headers["Allow"] = "GET, HEAD"
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "method not allowed"}))
            return true
          end
          entry = ::Sebas::Admin::Web::Assets.lookup(path)
          unless entry
            ctx.response.status_code = 404
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "not found"}))
            return true
          end
          ctx.response.status_code = 200
          ctx.response.content_type = entry.content_type
          ctx.response.headers["Cache-Control"] = "no-store"
          ctx.response.print(entry.body) unless method == "HEAD"
          true
        end

        private def apply_security_headers(ctx : ::HTTP::Server::Context) : Nil
          headers = ctx.response.headers
          headers["Content-Security-Policy"] = CSP
          headers["X-Content-Type-Options"] = "nosniff"
          headers["Referrer-Policy"] = "no-referrer"
          headers["X-Frame-Options"] = "DENY"
        end
      end
    end
  end
end
