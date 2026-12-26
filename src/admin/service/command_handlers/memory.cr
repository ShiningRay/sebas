# frozen_string_literal: true

# memory 域命令 handler（M11.3-WP5 #960；补 memory.entries.list）：五命令经同一
# registry 暴露，IPC 与 HTTP 同形（读 GET、写 POST）；全部默认需要 token。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class MemoryListHandler < CommandHandler
          def name : String
            "memory.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.memory_list(params)
          end
        end

        class MemoryReadHandler < CommandHandler
          def name : String
            "memory.read"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.memory_read(params)
          end
        end

        class MemoryWriteHandler < CommandHandler
          def name : String
            "memory.write"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.memory_write(params)
          end
        end

        class MemoryStatusHandler < CommandHandler
          def name : String
            "memory.status"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.memory_status(params)
          end
        end

        class MemoryEntriesListHandler < CommandHandler
          def name : String
            "memory.entries.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.memory_entries_list(params)
          end
        end
      end
    end
  end
end
