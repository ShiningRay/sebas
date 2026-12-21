require "./adapter"
require "./microsoft_graph_adapter"

# 只读镜像连接器（装配层的值对象）：把「一个外部账户」所需的适配器、作用域策略、
# 集合白名单与隐私档打成一包，交给 SyncRunner 周期驱动。
#
# 分层口径：引擎、仓储、重估器不得按 provider 名称分叉（adapter.cr 文件头）；
# provider 差异全部收敛在这里的作用域策略——这是装配层，天然知道自己在装谁。
module Sebas
  module Orchestration
    module Calendar
      # 每集合的同步作用域策略
      abstract class ScopePolicy
        abstract def scope_for(collection : CollectionDescriptor) : SyncScope
      end

      # 通用不透明作用域：CalDAV / Google 用。不带时间窗 = 全集合观测域（首次全量
      # 后走服务端游标增量）；带时间窗 = 窗口编进 cursor_scope，窗口一变引擎即清
      # 游标重建，不会拿旧窗口的游标去对账新窗口。
      class OpaqueScopePolicy < ScopePolicy
        def initialize(@provider : String, @from : Time? = nil, @to : Time? = nil)
        end

        def scope_for(collection : CollectionDescriptor) : SyncScope
          from = @from
          to = @to
          if from && to
            SyncScope.new(
              cursor_scope: "#{@provider}:#{collection.collection_id}:#{from.to_s("%Y-%m-%d")}..#{to.to_s("%Y-%m-%d")}",
              window_start: from.to_rfc3339,
              window_end: to.to_rfc3339
            )
          else
            SyncScope.new("#{@provider}:#{collection.collection_id}")
          end
        end
      end

      # Microsoft Graph：日历走 calendarView/delta（窗口由适配器编进 cursor_scope），
      # To Do 清单走与时间窗分离的独立作用域。
      class GraphScopePolicy < ScopePolicy
        def initialize(@adapter : MicrosoftGraphAdapter, @from : Time, @to : Time)
        end

        def scope_for(collection : CollectionDescriptor) : SyncScope
          if collection.collection_type == "todo_list"
            @adapter.todo_list_scope(collection.collection_id)
          else
            @adapter.calendar_view_scope(collection.collection_id, @from.to_rfc3339, @to.to_rfc3339)
          end
        end
      end

      record MirrorConnector,
        provider : String,
        account : String,
        adapter : ReadOnlyCalendarAdapter,
        scope_policy : ScopePolicy,
        collections : Array(String) = [] of String,
        privacy_profile : String = "busy_only" do
        # 白名单为空 = 全部集合
        def allowlisted?(collection_id : String) : Bool
          collections.empty? || collections.includes?(collection_id)
        end
      end

      # 连接器未能装配的原因（管理面可见；message 只含 vault 键路径，不含秘密）
      record ConnectorIssue,
        provider : String,
        account : String,
        code : String,
        message : String
    end
  end
end
