# onboarding 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class OnboardingBeginHandler < CommandHandler
          def name : String
            "onboarding.begin"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.onboarding_dispatch("onboarding.begin", params)
          end
        end

        class OnboardingCancelHandler < CommandHandler
          def name : String
            "onboarding.cancel"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.onboarding_dispatch("onboarding.cancel", params)
          end
        end

        class OnboardingPollHandler < CommandHandler
          def name : String
            "onboarding.poll"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.onboarding_dispatch("onboarding.poll", params)
          end
        end

        class OnboardingVerifyHandler < CommandHandler
          def name : String
            "onboarding.verify"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.onboarding_dispatch("onboarding.verify", params)
          end
        end
      end
    end
  end
end
