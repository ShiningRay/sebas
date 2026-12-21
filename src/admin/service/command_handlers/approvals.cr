# approvals 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class ApprovalsApproveHandler < CommandHandler
          def name : String
            "approvals.approve"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.approvals_decide("approvals.approve", params)
          end
        end

        class ApprovalsDenyHandler < CommandHandler
          def name : String
            "approvals.deny"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.approvals_decide("approvals.deny", params)
          end
        end

        class ApprovalsPendingHandler < CommandHandler
          def name : String
            "approvals.pending"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.approvals_pending
          end
        end
      end
    end
  end
end
