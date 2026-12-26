# frozen_string_literal: true

# M12.5-WP2 #1056：P0 CLI 命令模型（声明式 flag/位置参数 → IPC payload 映射）。
# 只描述命令与参数；解析/输出/传输复用 WP1（ArgParser / Output / Transport）。
module Sebas
  module Platform
    module CLI
      class P0Flag
        getter name : String
        getter key : String
        getter kind : Symbol
        getter? repeatable : Bool
        getter value_name : String
        getter description : String

        # kind: :string / :int / :bool_value（取值）、:flag（存在即 true）、
        # :strings（可重复值，聚合为字符串数组）、:csv_strings（可重复且逗号分隔，
        # 聚合为字符串数组；P1 agents.create tags/tools_allow 复用）。
        def initialize(@name : String, key : String? = nil, @kind : Symbol = :string,
                       @repeatable : Bool = false, @value_name : String = "VALUE",
                       @description : String = "")
          @key = key || @name.lchop("--").gsub('-', '_')
        end

        def takes_value? : Bool
          @kind == :string || @kind == :int || @kind == :bool_value || @kind == :strings || @kind == :csv_strings
        end
      end

      class P0Positional
        getter key : String
        getter name : String
        getter? required : Bool

        def initialize(@key : String, name : String? = nil, @required : Bool = true)
          @name = name || @key
        end
      end

      class P0Command
        getter group : String
        getter words : Array(String)
        getter ipc : String
        getter summary : String
        getter usage : String
        getter positionals : Array(P0Positional)
        getter flags : Array(P0Flag)
        getter required_keys : Array(String)

        def initialize(@group : String, @words : Array(String), @ipc : String,
                       @summary : String, usage : String? = nil,
                       @positionals : Array(P0Positional) = [] of P0Positional,
                       @flags : Array(P0Flag) = [] of P0Flag,
                       required_keys : Array(String)? = nil)
          @usage = usage || "sebas #{([@group] + @words).join(' ')} [options]"
          @required_keys = required_keys || @positionals.select(&.required?).map(&.key)
        end

        def cli_path : String
          ([@group] + @words).join(" ")
        end
      end
    end
  end
end
