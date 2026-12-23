module Sebas
  module Platform
    module Config
      # AMF 解析/映射错误。errors 保留逐条定位信息，message 以换行拼接。
      class AgentManifestError < ::Exception
        getter errors : Array(String)

        def initialize(@errors : Array(String))
          super(@errors.join("\n"))
        end
      end
    end
  end
end
