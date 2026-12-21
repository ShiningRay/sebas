# handler 基类（M10.1-WP2 #1021）：只约束发现接口——name/http_method/anonymous
# 元数据 + 统一执行入口 call。基类不要求中央清单登记；`CommandHandler.all_subclasses`
# 由 CommandRegistry 构造时枚举（过滤 abstract），新增 handler 文件即被发现。
#
# 过渡期口径（§Suggested approach §2）：未迁移真实逻辑的命令由 LegacyHandler
# 变体承载，call 委托 Commands#call_legacy；WP3/WP4 逐域把委托换成真实现。
require "./command_params"

module Sebas
  module Admin
    module Service
      abstract class CommandHandler
        abstract def name : String

        abstract def http_method : String

        # 返回 nil = 命令未知（传输层映射 unknown command）；legacy 委托期的
        # call 经 Commands#call_legacy 转发，签名同为 Result?。
        abstract def call(commands : Commands, params : Params) : Result?

        def anonymous? : Bool
          false
        end

        def definition : CommandDefinition
          CommandDefinition.new(name, http_method, self, anonymous?)
        end
      end
    end
  end
end
