require "json"

# CLI 核心错误与退出码契约（M12.5-WP1 #1055；Proposal #419 §3.4）。
#
# 退出码固定语义：0 成功 / 1 IPC 普通错误 / 2 参数错误（含 jq 缺失）/
# 3 连接或握手失败 / 4 未认证或 token 不匹配 / 5 显式登记的 not found /
# 6 超时。错误一律写 stderr 单行 JSON（示例键：error/exit/command/detail）。
module Sebas
  module Platform
    module CLI
      module ExitCodes
        OK         = 0
        IPC        = 1
        USAGE      = 2
        CONNECTION = 3
        AUTH       = 4
        NOT_FOUND  = 5
        TIMEOUT    = 6
      end

      class Error < ::Exception
        getter exit_code : Int32
        getter error : String
        getter detail : String
        property command : String

        def initialize(@exit_code : Int32, @error : String, command : String = "", detail : String = "")
          @command = command
          @detail = detail
          super(detail.empty? ? @error : "#{@error}: #{detail}")
        end

        def self.usage(error : String, command : String = "", detail : String = "") : Error
          new(ExitCodes::USAGE, error, command, detail)
        end

        def self.ipc(error : String, command : String = "", detail : String = "") : Error
          new(ExitCodes::IPC, error, command, detail)
        end

        def self.connection(error : String, command : String = "", detail : String = "") : Error
          new(ExitCodes::CONNECTION, error, command, detail)
        end

        def self.auth(error : String, command : String = "", detail : String = "") : Error
          new(ExitCodes::AUTH, error, command, detail)
        end

        def self.not_found(error : String, command : String = "", detail : String = "") : Error
          new(ExitCodes::NOT_FOUND, error, command, detail)
        end

        def self.timeout(error : String, command : String = "", detail : String = "") : Error
          new(ExitCodes::TIMEOUT, error, command, detail)
        end

        # stderr 契约：单行 JSON（JSON 会转义字符串内换行），键固定
        # error / exit / command / detail。
        def to_json_line : String
          JSON.build do |json|
            json.object do
              json.field "error", @error
              json.field "exit", @exit_code
              json.field "command", @command
              json.field "detail", @detail
            end
          end
        end

        def write(stderr : IO) : Nil
          stderr.puts to_json_line
          stderr.flush
        end
      end

      # 退出码 5 的显式登记表（Proposal §3.4）：只接受命令 + 完整错误文案的
      # 精确匹配；未登记命令/文案一律归 1，不做子串/启发式猜测。WP2 命令可
      # 在各自 CLI 模块登记，P1 有结构化 code 后 WP3 可切换单源。
      module NotFoundRegistry
        @@exact = Hash(String, Set(String)).new

        def self.register(command : String, message : String) : Nil
          @@exact[command] ||= Set(String).new
          @@exact[command] << message
        end

        def self.match?(command : String, message : String?) : Bool
          return false unless msg = message
          messages = @@exact[command]?
          messages ? messages.includes?(msg) : false
        end

        def self.messages(command : String) : Set(String)?
          @@exact[command]?
        end

        # 现有 IPC 中可确定 not-found 的显式映射（仅精确文案）。
        register("runs.get", "run not found")
        register("recoveries.get", "recovery not found")
      end
    end
  end
end
