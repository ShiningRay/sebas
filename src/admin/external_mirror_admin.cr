require "json"

# 外部镜像连接器可观测面（calendar-adapter-contract.md §9.13）：
#   读：external.collections.list —— 集合通道清单 + 同步驱动状态 + provider 验证标注；
#   写：external.sync.trigger    —— 手动唤醒同步驱动（异步受理，不阻塞请求等网络）。
#
# 并入 CommitmentAdmin（IPC 与 HTTP 双入口同一语义实现）。状态与唤醒闭包由 gateway
# 注入：未注入时读命令仍可用（只报镜像库现状），唤醒 503 fail-closed。
# 游标值（Graph deltaLink 等可带凭据）与 watch 订阅 id 一律不出管理面，只报有无与种类。
module Sebas
  module Admin
    module ExternalMirrorAdmin
      # 返回每条配置内连接器的状态快照；未注入时回空数组
      property mirror_status_provider : (-> Array(JSON::Any))? = nil
      # 手动唤醒同步驱动；返回 true = 已受理
      property mirror_sync_trigger : (-> Bool)? = nil

      private def external_collections_list(params : JSON::Any) : Tuple(Int32, String)
        rows = store.external_collections.map { |row| collection_json(row) }
        verification = ::Sebas::Orchestration::Calendar::PrivacyView.provider_verification(store)
        {200, {
          collections:           rows,
          connectors:            mirror_status_provider.try(&.call) || [] of JSON::Any,
          provider_verification: verification,
        }.to_json}
      end

      private def external_sync_trigger(params : JSON::Any) : Tuple(Int32, String)
        trigger = mirror_sync_trigger
        return {503, %({"error": "calendar sync runner not wired"})} unless trigger
        return {202, %({"triggered": true})} if trigger.call
        {409, %({"error": "同步驱动未运行：没有已装配的连接器，或正在停机"})}
      end

      private def collection_json(row : ::Sebas::Platform::Store::ExternalCollectionRow) : JSON::Any
        JSON.parse({
          provider:              row.provider,
          account_id:            row.account_id,
          collection_id:         row.collection_id,
          name:                  row.name,
          collection_type:       row.collection_type,
          access:                row.access,
          delta_mode:            row.delta_mode,
          privacy_profile:       row.privacy_profile,
          enabled:               row.enabled,
          last_reconcile_status: row.last_reconcile_status,
          last_reconciled_at:    row.last_reconciled_at,
          has_cursor:            !row.cursor_value.nil?,
          cursor_kind:           row.cursor_kind,
          auth_blocked:          row.auth_blocked,
          auth_failed_count:     row.auth_failed_count,
          last_auth_error:       row.last_auth_error,
          next_auth_probe_at:    row.next_auth_probe_at,
        }.to_json)
      end
    end
  end
end
