# 命令注册表（M10.1-WP2 #1021）：known/auth/call/IPC 与 HTTP 路由只读本表。
#
# 双索引：
#   name                 => CommandDefinition   （known? / auth_required? / call / IPC）
#   {http_method, path}  => CommandDefinition   （HTTP command_route）
#
# 构造期校验，失败即 raise（fail-loud）：
#   - 命令名重复；
#   - 路由冲突（同 {method, path} 两条 definition）；
#   - http_method 只允许 GET / POST。
# 构造后不可修改（只读视图）。
require "./command_definition"

module Sebas
  module Admin
    module Service
      class CommandRegistry
        ALLOWED_METHODS = %w[GET POST]

        @by_name : Hash(String, CommandDefinition)
        @by_route : Hash(String, CommandDefinition)

        def initialize(handlers : Array(CommandHandler))
          @by_name = {} of String => CommandDefinition
          @by_route = {} of String => CommandDefinition
          handlers.each do |handler|
            definition = handler.definition
            if @by_name.has_key?(definition.name)
              raise ArgumentError.new("duplicate command name: #{definition.name}")
            end
            unless ALLOWED_METHODS.includes?(definition.http_method)
              raise ArgumentError.new("invalid http_method #{definition.http_method} for #{definition.name} (GET/POST only)")
            end
            route_key = self.class.route_key(definition.http_method, definition.http_path)
            if @by_route.has_key?(route_key)
              raise ArgumentError.new("route conflict: #{route_key} (#{definition.name})")
            end
            @by_name[definition.name] = definition
            @by_route[route_key] = definition
          end
        end

        def self.route_key(http_method : String, path : String) : String
          "#{http_method} #{path}"
        end

        def find(name : String) : CommandDefinition?
          @by_name[name]?
        end

        def find_route(http_method : String, path : String) : CommandDefinition?
          @by_route[CommandRegistry.route_key(http_method, path)]?
        end

        def names : Array(String)
          @by_name.keys
        end

        def definitions : Array(CommandDefinition)
          @by_name.values
        end

        def size : Int32
          @by_name.size
        end

        # method+path 快照（表征基线与 HTTP 单源共用同一份事实）。
        def route_table : Hash(String, Array(String))
          table = {} of String => Array(String)
          @by_route.each do |key, definition|
            method, _, path = key.partition(" ")
            table[definition.name] = [method, path]
          end
          table
        end
      end
    end
  end
end
