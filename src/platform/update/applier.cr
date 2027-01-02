require "./codes"
require "./stager"

module Sebas
  module Platform
    module Update
      # 手动应用编排（self-update.md §9，M13-WP4 #1144）：复用 WP2 Stager 暂存，再经
      # 注入的 drainer 请求排空（受监督 gateway 可及时经认证 IPC；不可达/未受监督
      # 返回 false → 报告 staged，下次监督器启动生效）。CLI apply 消费本类。
      class Applier
        enum Status
          UpToDate
          Staged
          Draining
        end

        record Outcome, status : Status, target_version : String?

        def initialize(@stager : Stager, @drainer : Proc(Bool))
        end

        def apply(allow_major : Bool = false, allow_prerelease : Bool = false) : Outcome
          outcome = @stager.apply(allow_major: allow_major, allow_prerelease: allow_prerelease)
          if outcome.kind == :no_op
            return Outcome.new(Status::UpToDate, nil)
          end
          drained = @drainer.call
          Outcome.new(drained ? Status::Draining : Status::Staged, outcome.manifest.try(&.version))
        end
      end
    end
  end
end
