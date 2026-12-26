require "../agents/context/contract"

# 插件侧契约类型别名（M12.7-WP1 #1154）：显式扩展点契约唯一源在
# src/agents/context/contract.cr，插件层不复制类型。
module Sebas
  module Plugins
    alias Context = ::Sebas::Context
    alias ContextBuilder = ::Sebas::Context::ContextBuilder
    alias SessionCompactor = ::Sebas::Context::SessionCompactor
  end
end
