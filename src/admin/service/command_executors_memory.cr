# frozen_string_literal: true

# 记忆管理域执行体（M11.3-WP5 #960）：memory.list / read / write / status。
# 与其余域执行体同口径——handler 直调本 module 方法，语义单点在
# MemoryService（IPC 与 HTTP 经同一 Commands 实例复用）。
module Sebas
  module Admin
    module Service
      module CommandExecutorMemory
        # 网关注入带 live consolidator 的实例（memory.status 在途状态可见）；
        # 未注入时按 store + data_dir/agents 惰性构造，单命令可用。
        def memory_service : ::Sebas::Admin::Service::MemoryService
          @memory_service ||= ::Sebas::Admin::Service::MemoryService.new(@store, @data_dir / "agents")
        end

        def memory_list(params : Hash(String, JSON::Any)) : Result
          memory_service.list(params)
        end

        def memory_read(params : Hash(String, JSON::Any)) : Result
          memory_service.read(params)
        end

        def memory_write(params : Hash(String, JSON::Any)) : Result
          memory_service.write(params)
        end

        def memory_status(params : Hash(String, JSON::Any)) : Result
          memory_service.status(params)
        end
      end
    end
  end
end
