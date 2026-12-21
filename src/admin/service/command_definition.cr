# 命令元数据（M10.1-WP2 #1021；admin-command-auto-registry.md §Suggested approach §1）。
#
# definition 直接持有类型化的 CommandHandler（不经 Proc 闭包），name 与
# {http_method, path} 双索引由 CommandRegistry 构造期统一校验。
require "./command_handler"

module Sebas
  module Admin
    module Service
      record CommandDefinition,
        name : String,
        http_method : String,
        handler : CommandHandler,
        anonymous : Bool = false do
        # HTTP 暴露路径：由命令名派生（与 IPC 同名，不做 RESTful 资源化）。
        def http_path : String
          "/api/v1/#{name}"
        end
      end
    end
  end
end
