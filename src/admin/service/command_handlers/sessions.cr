# sessions 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class SessionsEnsureHandler < CommandHandler
          def name : String
            "sessions.ensure"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.tui_dispatch("sessions.ensure", params)
          end
        end

        class SessionsListHandler < CommandHandler
          # 唯一匿名命令（连接探针；Maintainer 收紧裁决延续，契约 §9.1）。
          def anonymous? : Bool
            true
          end

          def name : String
            "sessions.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.sessions_list(params)
          end
        end

        class SessionsReadHandler < CommandHandler
          def name : String
            "sessions.read"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.sessions_read(params)
          end
        end

        class SessionsSearchHandler < CommandHandler
          # 会话原文检索：结果与 sessions.read 同级，须 token（不进匿名白名单）。
          def name : String
            "sessions.search"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.sessions_search(params)
          end
        end

        # M12.10-WP1 #1168：段取数（sealed 段数组 + open 段标记）；默认要 token，
        # 不加入匿名白名单（仅 sessions.list 匿名）。
        class SessionsSegmentsHandler < CommandHandler
          def name : String
            "sessions.segments"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.sessions_segments(params)
          end
        end

        class TuiInputHandler < CommandHandler
          def name : String
            "tui.input"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.tui_dispatch("tui.input", params)
          end
        end

        class TuiSubmissionsGetHandler < CommandHandler
          def name : String
            "tui.submissions.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.tui_dispatch("tui.submissions.get", params)
          end
        end
      end
    end
  end
end
