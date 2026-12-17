# 账号运行态事件环（M8.8-WP2 #847，契约 accounts-admin-write.md §4.1）。
#
# 按 (channel_type, account_id) 双键记录「连接 / token 刷新 / 出站发送 / 探测」
# 的最近成功与失败，环形容量 20 条/账号，纯内存，不落 SQLite；`accounts.status`
# 从这里产出 last_error / last_success_at。
#
# 脱敏口径：喂入方只传简短的非敏感摘要（渠道层 typed 错误文本本就不含凭据，
# 见 lark/outbound 头注）；环内再做防线处理——压平空白、截断到 200 字符，
# 异常堆栈与原文 payload 不进环。
module Sebas
  module Channels
    module Common
      class AccountEventRing
        record Event, at : Time, operation : String, ok : Bool, message : String?

        CAPACITY = 20
        private alias AccountKey = Tuple(String, String)

        @rings = Hash(AccountKey, Deque(Event)).new
        @mutex = Mutex.new

        # 记录一条账号运行态事件；message 只收简短摘要，环内统一防线处理。
        def record(channel_type : String, account_id : String, operation : String,
                   ok : Bool, message : String? = nil) : Nil
          event = Event.new(Time.utc, operation, ok, sanitize(message))
          @mutex.synchronize do
            ring = (@rings[{channel_type, account_id}] ||= Deque(Event).new)
            ring << event
            ring.shift if ring.size > CAPACITY
          end
        end

        # 最近一次失败：{at, operation, message}；无失败返回 nil（status 输出 null）。
        def last_error(channel_type : String, account_id : String) : Event?
          @mutex.synchronize do
            ring(channel_type, account_id).reverse_each.find(&.ok.== false)
          end
        end

        # 最近一次成功时刻；无成功返回 nil。
        def last_success_at(channel_type : String, account_id : String) : Time?
          @mutex.synchronize do
            ring(channel_type, account_id).reverse_each.find(&.ok).try(&.at)
          end
        end

        # 账号注销（accounts.delete）后的条目回收：清空并移除该账号的环。
        def clear(channel_type : String, account_id : String) : Nil
          @mutex.synchronize { @rings.delete({channel_type, account_id}) }
        end

        # 跨渠道同名账号各自独立（验收口径）；spec 用。
        def size(channel_type : String, account_id : String) : Int32
          @mutex.synchronize { ring(channel_type, account_id).size }
        end

        private def ring(channel_type : String, account_id : String) : Deque(Event)
          @rings[{channel_type, account_id}]? || Deque(Event).new
        end

        # 防线脱敏：压平空白（堆栈/多行文本只留首行摘要）、截断；nil 直通。
        private def sanitize(message : String?) : String?
          return unless message
          compact = message.gsub(/\s+/, " ").strip
          compact.empty? ? nil : compact[0, 200]
        end
      end

      # 进程内单例：喂入点（适配器出站、TokenProvider 刷新、监督体连接、
      # 账号服务探测）与读出点（accounts.status）共用同一实例。
      ACCOUNT_EVENTS = AccountEventRing.new
    end
  end
end
