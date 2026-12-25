require "./errors"

# 外部 admission 回调的返回值（WP2 的 admit_notice 实现接线）。
# accepted 可带调度 batch_id；rejected 原因闭集固定 admission_rejected；
# skipped 原因闭集 unknown_agent / session_archived。
module Sebas
  module Orchestration
    module Notices
      record AdmissionOutcome,
        status : String,
        reason : String? = nil,
        batch_id : String? = nil do
        def self.accepted(batch_id : String? = nil) : self
          new("accepted", nil, batch_id)
        end

        def self.rejected(reason : String = ADMISSION_REJECTED_REASON,
                          batch_id : String? = nil) : self
          new("rejected", reason, batch_id)
        end

        def self.skipped(reason : String, batch_id : String? = nil) : self
          new("skipped", reason, batch_id)
        end

        def accepted? : Bool
          status == "accepted"
        end

        def rejected? : Bool
          status == "rejected"
        end

        def skipped? : Bool
          status == "skipped"
        end
      end

      alias AdmissionResult = AdmissionOutcome
    end
  end
end
