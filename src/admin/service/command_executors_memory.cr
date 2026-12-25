# frozen_string_literal: true

# 记忆管理域执行体（M11.3-WP5 #960）：memory.list / read / write / status /
# entries.list。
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

        # memory.entries.list（记忆索引条目列表/检索）与五层文件四命令分开：
        # 该命令无文件语义，只读 @store，不碰 memory 文件 / 账本 / consolidator。
        def memory_entries_service : ::Sebas::Admin::Service::MemoryEntriesService
          @memory_entries_service ||= ::Sebas::Admin::Service::MemoryEntriesService.new(@store)
        end

        def memory_entries_list(params : Hash(String, JSON::Any)) : Result
          memory_entries_service.list(params)
        end
      end
    end
  end
end
