require "./codes"

module Sebas
  module Platform
    module Update
      # 最小 SemVer（self-update.md §5.5）：`X.Y.Z` 必备，`-prerelease` 可选。
      # 只支持数字三段：清单 version 与 current 版本都由发布线产出，不含构建
      # 元数据；出现非数字段或缺段一律拒绝（bad_version），不做宽限猜测。
      # prerelease 语义只用于 §5.5 的默认拒绝判定，不做 prerelease 优先级排序
      # （首期渠道仅 stable，发布线不产 prerelease 到 stable 渠道）。
      struct SemVer
        getter major : Int32
        getter minor : Int32
        getter patch : Int32
        getter prerelease : String?

        def initialize(@major, @minor, @patch, @prerelease = nil)
        end

        class BadVersionError < UpdateError
          def initialize(raw : String)
            super("bad_version", "version '#{raw}' is not a numeric X.Y.Z semver")
          end
        end

        def self.parse(raw : String) : SemVer
          # 注意：Crystal 的多重赋值 `a, b = arr` 在数组长度不足时抛 IndexError
          # （与 Ruby 的 nil 填充不同），这里手工切分。
          dash = raw.index('-')
          core = dash ? raw[0...dash] : raw
          prerelease = dash ? raw[(dash + 1)..] : nil
          parts = core.split(".")
          raise BadVersionError.new(raw) unless parts.size == 3
          nums = parts.map do |part|
            raise BadVersionError.new(raw) unless part.match(/\A[0-9]+\z/)
            part.to_i
          end
          if pr = prerelease
            raise BadVersionError.new(raw) if pr.strip.empty?
            raise BadVersionError.new(raw) unless pr.match(/\A[0-9A-Za-z.-]+\z/)
          end
          SemVer.new(nums[0], nums[1], nums[2], prerelease)
        end

        # 比较 core 三段；prerelease 不参与排序（§5.5 只区分「是否 prerelease」）。
        def cmp(other : SemVer) : Int32
          m = major <=> other.major
          return m unless m.zero?
          mi = minor <=> other.minor
          return mi unless mi.zero?
          patch <=> other.patch
        end

        # 目标低于当前 = 隐式降级（§5.5 拒绝）；相同 = no-op。
        def downgrade_of?(current : SemVer) : Bool
          cmp(current) < 0
        end

        def same_as?(current : SemVer) : Bool
          cmp(current).zero?
        end

        # prerelease 判定按 SemVer 语义：带 `-prerelease` 后缀即算，
        # 与版本号数值无关。
        def prerelease?
          !@prerelease.nil?
        end

        # major 升级判定（§5.5：默认仅可手动确认）。
        def major_upgrade_of?(current : SemVer) : Bool
          major > current.major
        end
      end
    end
  end
end
