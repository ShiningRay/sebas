require "json"
require "./state_store"

module Sebas
  module Platform
    module Update
      # 本地状态只读投影（self-update.md §9，M13-WP4 #1144）：current / pending
      # 阶段与错误 / 上次检查结果。不联网、不写盘；损坏状态 fail-closed（StateStore
      # strict 读取抛 state_corrupt），不猜测恢复。
      module StatusProjection
        extend self

        def project(root : Path) : Hash(String, JSON::Any)
          current = StateStore.read_current(root)
          pending = StateStore.read_pending(root)
          last_check = StateStore.read_last_check(root)
          {
            "managed_root" => JSON::Any.new(root.to_s),
            "current"      => nullable(current),
            "pending"      => nullable(pending),
            "last_check"   => nullable(last_check),
          }
        end

        private def nullable(value : JSON::Serializable?) : JSON::Any
          value ? JSON.parse(value.to_json) : JSON.parse("null")
        end
      end
    end
  end
end
