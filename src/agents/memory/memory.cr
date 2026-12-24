# frozen_string_literal: true

# 五层记忆文件原语（M11.3-WP1 #956，spec 13 A5 归属位置）：
# 层闭集与路径解析（layer.cr）、读取与原子写 / HISTORY 轮转（store.cr）、
# 敏感内容过滤（sensitive.cr）、配置继承链解析（settings.cr）、
# 启动注入三层组装（injection.cr，M11.3-WP2 #957）。
require "./layer"
require "./sensitive"
require "./settings"
require "./store"
require "./injection"
require "./history"
require "./notes"
require "./notes_watcher"
require "./consolidator"

module Sebas
  module Agents
    alias MemoryConsolidator = Memory::MemoryConsolidator
  end
end
