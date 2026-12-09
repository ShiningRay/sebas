require "./adapter"

# 日历 provider 的**验证状态**（M6.4 门禁口径 / 日历提案 §9 第 6 条）。
#
# 规则：没有 L4 真机 round-trip 证据的 provider，产品面必须能看到「实验/未验证」，
# 不得让使用者读成「已与真实服务互通」（m6-gate 的三条红线，M6.8-WP1 #528）。
# 反过来，已有 L4 证据的 provider 也不该被一律标成实验——那会让「去实验化」
# 没有可见出口，用户无从判断哪家能用。
#
# 三值口径（单一事实源，三个适配器的 `verification_status` 都从这里取）：
#   verified_l4            有 L4 真机证据且无已登记缺口（Microsoft Graph）
#   l4_partial             有 L4 证据但存在已登记的待重测格（Google：全天跨时区 LA 侧）
#   experimental_unverified 无 L4 证据（CalDAV，顺延 v0.4.1，见 §15.1 第 15 条）
#
# 状态由门禁结论驱动，不由适配器自己声明：改这里等于改产品面对外的验证声称，
# 必须同时更新 `docs/design/review/m6-gate.md` 的 L4 证据表。
module Sebas
  module Orchestration
    module Calendar
      module Verification
        VERIFIED_L4             = "verified_l4"
        L4_PARTIAL              = "l4_partial"
        EXPERIMENTAL_UNVERIFIED = "experimental_unverified"

        STATUSES = [VERIFIED_L4, L4_PARTIAL, EXPERIMENTAL_UNVERIFIED]

        # 未知 provider 一律按「实验/未验证」处理：宁可标注不足，不许默认为已验证。
        def self.for_provider(provider : String) : String
          case provider
          when "microsoft" then VERIFIED_L4
          when "google"    then L4_PARTIAL
          else                  EXPERIMENTAL_UNVERIFIED
          end
        end

        def self.experimental?(provider : String) : Bool
          for_provider(provider) == EXPERIMENTAL_UNVERIFIED
        end

        # 写路径（投影批次、批次撤销）沿用的标注。
        #
        # 写路径不能只说「写入成功」：这些批次可能只在假 provider 上回放过
        # （M7 期门禁 #637）。标注与读路径共用同一三值口径，未知 provider
        # 仍按「实验/未验证」处理——宁可标注不足，不许默认为已验证。
        record Annotation, status : String, label : String, experimental : Bool do
          def experimental? : Bool
            experimental
          end
        end

        def self.write_annotation(provider : String) : Annotation
          status = for_provider(provider)
          Annotation.new(status, label(provider), status == EXPERIMENTAL_UNVERIFIED)
        end

        # 面向产品面的可读文案（管理面 / Today 风险段）。
        def self.label(provider : String) : String
          case for_provider(provider)
          when VERIFIED_L4
            "已验证（L4 真机 round-trip）"
          when L4_PARTIAL
            "部分验证（L4 真机，含待重测格）"
          else
            "实验/未验证（无 L4 真机证据）"
          end
        end
      end
    end
  end
end
