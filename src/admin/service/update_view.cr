require "../../platform/update/status_projection"
require "./result"

module Sebas
  module Admin
    module Service
      # update.status 只读视图（self-update.md §9，M13-WP4 #1144）：投影由
      # platform/update/StatusProjection 单点提供；IPC 与 HTTP 共用本服务。未注入
      # 受管根（非受管安装）回 503，不伪造空状态；损坏状态按 state_corrupt 报错。
      class UpdateView
        def initialize(@root_provider : Proc(Path?))
        end

        def status : Result
          root = @root_provider.call
          unless root
            return Result.failure("update.status unavailable: managed install not detected",
              503, code: "unmanaged_install")
          end
          begin
            payload = ::Sebas::Platform::Update::StatusProjection.project(root)
            Result.ok(payload)
          rescue ex : ::Sebas::Platform::Update::UpdateError
            Result.failure(ex.message.to_s, 503, code: ex.code)
          end
        end
      end
    end
  end
end
