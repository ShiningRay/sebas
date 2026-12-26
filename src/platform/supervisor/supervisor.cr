require "digest/sha256"
require "../../log"
require "../../channels/base"
require "../../channels/registry"
require "../bus/bus"

# 账号监督体（M1-WP2）：fiber-per-account 生命周期监督（design.md §5.1）。
# 职责：健康观测与上报（AccountEvent 入总线）、重复凭据 park（不崩溃）、
# 断线退避由适配器自持（email 5s；autobot 无限重连惯用法）。
module Sebas
  module Platform
    module Supervisor
      Log = Sebas::Log.for("supervisor")

      record HealthState, account_id : String, channel_type : String, status : String

      # 账号运行态复合键（M8 #844）：跨渠道同名账号（如 email 与 lark 各一个
      # main）的 health、park 与移除互不串扰，运行态一律按 (channel_type, account_id) 存取。
      private alias AccountKey = Tuple(String, String)

      class Supervisor
        # 健康查询（双键）：指定账号当前健康态，未注册或已移除返回 nil
        def health_status(channel_type : String, account_id : String) : String?
          @mutex.synchronize { @health[{channel_type, account_id}]? }
        end

        def initialize(@bus : ::Sebas::Platform::Bus::Bus? = nil)
          @adapters = [] of Channels::ChannelAdapter
          @fingerprint_owner = Hash(String, AccountKey).new
          @parked = Set(AccountKey).new
          @health = {} of AccountKey => String
          @last_health = {} of AccountKey => String
          @mutex = Mutex.new
          @running = Atomic(Bool).new(false)
        end

        # 注册账号适配器；同渠道同凭据的第二个账号 park 拒启（Hermes 口径，不崩溃）
        def register(adapter : Channels::ChannelAdapter) : Symbol
          result = @mutex.synchronize do
            key = account_key(adapter)
            fingerprint = "#{adapter.channel_type}:#{adapter.credential_fingerprint}"
            if owner = @fingerprint_owner[fingerprint]?
              Log.warn { "duplicate credentials parked (account=#{adapter.channel_type}/#{adapter.account_id} duplicates=#{owner[0]}/#{owner[1]})" }
              @parked << key
              @health[key] = "parked"
              next :parked
            end
            @fingerprint_owner[fingerprint] = key
            @adapters << adapter
            @parked.delete(key) # 移除账号后同凭据重注册成功，清掉陈旧 parked 态（#844）
            @health[key] = "registered"
            :registered
          end
          # 运行态事件环（M8.8-WP2 #847）：注册/park 即连接生命周期事件。
          record_runtime_event(adapter, "connect", result == :registered,
            result == :registered ? nil : "parked (duplicate credentials)")
          result
        end

        # 账号删除：drain 停止（§11.3 账号删除行）；只摘目标渠道的账号，并释放其
        # 凭据指纹记录——不释放则同凭据重注册会被误 park（#844）
        def remove_account(channel_type : String, account_id : String) : Nil
          target = nil
          @mutex.synchronize do
            key = {channel_type, account_id}
            target = @adapters.find { |a| a.channel_type == channel_type && a.account_id == account_id }
            @adapters.reject! { |a| a.channel_type == channel_type && a.account_id == account_id }
            @health.delete(key)
            @last_health.delete(key)
            if target
              fingerprint = "#{target.channel_type}:#{target.credential_fingerprint}"
              @fingerprint_owner.delete(fingerprint) if @fingerprint_owner[fingerprint]? == key
            end
          end
          target.try(&.stop)
        end

        def parked?(channel_type : String, account_id : String) : Bool
          @mutex.synchronize { @parked.includes?({channel_type, account_id}) }
        end

        # 当前实例取用（M10.2-WP2 #876）：热换路径先锚定旧实例对象再做世代
        # 隔离的启停（replace_account），避免键控移除迟到时误伤新实例。
        def adapter_for(channel_type : String, account_id : String) : Channels::ChannelAdapter?
          @mutex.synchronize do
            @adapters.find { |a| a.channel_type == channel_type && a.account_id == account_id }
          end
        end

        # 单账号启动（M10.2-WP2 #876，契约 §7「Supervisor#register 不自动 start，
        # 热新增路径显式补齐启动调用」）：重复 start 由适配器自守卫
        # （@running.swap，email/telegram/slack/lark-ws/wecom-aibot 同口径）。
        def start_account(adapter : Channels::ChannelAdapter) : Nil
          adapter.start
          record_runtime_event(adapter, "start", true)
          Log.info { "account started (account=#{adapter.channel_type}/#{adapter.account_id})" }
        end

        # 世代隔离热换（M10.2-WP2 #876，契约 §7「停止旧实例 → 注册新实例 →
        # 启动新实例；旧 generation 的 stop 通知不作用于新实例」）：stop 锚定
        # 旧实例对象（迟到的旧代 stop 只作用于旧对象），摘除按对象身份清账，
        # 再注册并显式启动新实例。
        def replace_account(old_adapter : Channels::ChannelAdapter,
                            new_adapter : Channels::ChannelAdapter) : Symbol
          old_adapter.stop # 停止旧实例（对象锚定；stop 幂等，重复调用无害）
          @mutex.synchronize do
            key = account_key(old_adapter)
            @adapters.reject!(&.same?(old_adapter))
            @health.delete(key)
            @last_health.delete(key)
            fingerprint = "#{old_adapter.channel_type}:#{old_adapter.credential_fingerprint}"
            @fingerprint_owner.delete(fingerprint) if @fingerprint_owner[fingerprint]? == key
          end
          result = register(new_adapter)
          start_account(new_adapter) if result == :registered
          result
        end

        def start_all : Nil
          return if @running.swap(true)
          @mutex.synchronize { @adapters.each(&.start) }
          spawn(name: "sebas-supervisor") { watch_health }
        end

        def stop_all : Nil
          @running.set(false)
          @mutex.synchronize { @adapters.each(&.stop) }
        end

        def adapters : Array(Channels::ChannelAdapter)
          @mutex.synchronize { @adapters.dup }
        end

        # 健康观测：适配器 health 变化 → 上报（AccountEvent 入总线，管理面可见）
        private def watch_health : Nil
          while @running.get
            adapters.each do |adapter|
              status = adapter.health
              changed, previous = change_health_status(adapter, status)
              next unless changed
              @mutex.synchronize { @health[account_key(adapter)] = status }
              record_health_transition(adapter, status)
              publish_transition(adapter, status, previous)
            end
            sleep 2.seconds
          end
        end

        # 运行态事件环（M8.8-WP2 #847）：确定性的连接结局喂环——online 记成功，
        # offline/degraded/stopped/kicked 记失败；connecting 等中间态不记。
        CONNECT_OK     = %w[online registered connected]
        CONNECT_FAILED = %w[offline degraded stopped kicked]

        private def record_health_transition(adapter : Channels::ChannelAdapter, status : String) : Nil
          return unless CONNECT_OK.includes?(status) || CONNECT_FAILED.includes?(status)
          record_runtime_event(adapter, "connect", CONNECT_OK.includes?(status), status)
        end

        private def record_runtime_event(adapter : Channels::ChannelAdapter, operation : String,
                                         ok : Bool, message : String? = nil) : Nil
          Channels::Common::ACCOUNT_EVENTS.record(adapter.channel_type, adapter.account_id, operation, ok, message)
        end

        # 返回 {是否变化, 前一个 health 状态}；首次观测无前值（nil）→ 通知侧按 unknown。
        private def change_health_status(adapter : Channels::ChannelAdapter,
                                         status : String) : Tuple(Bool, String?)
          @mutex.synchronize do
            key = account_key(adapter)
            previous = @last_health[key]?
            changed = previous != status
            @last_health[key] = status
            {changed, changed ? previous : nil}
          end
        end

        private def account_key(adapter : Channels::ChannelAdapter) : AccountKey
          {adapter.channel_type, adapter.account_id}
        end

        private def publish_transition(adapter : Channels::ChannelAdapter, status : String,
                                       previous : String? = nil) : Nil
          Log.info { "account #{adapter.account_id} health: #{status}" }
          bus = @bus
          return unless bus
          bus.publish(Bus::AccountEvent.new(
            "supervisor:#{adapter.account_id}:#{Time.utc.to_unix_ms}",
            adapter.channel_type, adapter.account_id, "health.#{status}",
            previous_kind: previous
          ))
        rescue ::Exception
          nil # 总线满不阻塞监督循环
        end
      end
    end
  end
end
