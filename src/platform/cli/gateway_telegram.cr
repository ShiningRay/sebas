# Telegram 接线（M3-WP8，自 gateway.cr 拆分——400 行回归闸）：
# 消费者确认置位 + 账号热换装配。本 module 由 Gateway include，
# 方法直接访问宿主的 @config/@channels/@supervisor/@store 实例变量
# （GatewayDispatch 同款拆分模式：只改代码组织，不改行为）。
#
# 契约：m8 提案 §4.2 Step 3——telegram_updates.dispatched 由消费者侧置位
# （Bus#publish 返回后生产者不置位）；record_intent 失败（无 intent 行）的
# 运行期恢复依赖调度器 failed 批次重试扩展（#252），本层不提前确认。
require "../../channels/telegram/adapter"

module Sebas
  module Platform
    module CLI
      module GatewayTelegram
        # 消费者确认：process_message 在 intent 落库后调用（含「已有 intent 提前
        # 返回」分支——否则该行每次启动被恢复扫描重投、又在此提前返回，永卡
        # dispatched=false）。replay 路径不置位，由 after_recovery 统一收敛。
        private def confirm_telegram_consumer(message : Bus::InboundMessage) : Nil
          @store.mark_telegram_dispatched(message.event_id) if message.channel_type == "telegram"
        end

        # replay_unfinished/recover_dispatch 完成后调用（Gateway#run）：对全部
        # dispatched=false 且非 dead_letter 行统一查 intents 状态（done/dispatched）
        # 补置位——record_intent 成功、消费者确认回调前崩溃（窗口 C）的存量行
        # 在此一次性收敛。
        def confirm_telegram_after_recovery : Nil
          confirmed = @store.confirm_telegram_dispatches
          Log.info { "telegram dispatch confirm scan settled #{confirmed} rows" } if confirmed.positive?
        end

        # 账号热换（apply_config 调用）：增删、启停（enabled）与凭据/反代变更
        # 经监督体启停或摘除；未变更且已在册的实例不重启，避免无关热更打断轮询。
        private def reapply_telegram_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.telegram.try(&.accounts) || [] of Config::TelegramAccount
          new_accounts = new_config.channels.telegram.try(&.accounts) || [] of Config::TelegramAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            detach_channel_account("telegram", old.id) unless new_ids.includes?(old.id)
          end
          new_accounts.each do |account|
            bound = @channels.find("telegram", account.id)
            unless account.enabled? && account.credentials_complete?
              detach_channel_account("telegram", account.id) if bound
              next
            end
            previous = old_accounts.find(&.id.==(account.id))
            next if previous && bound && telegram_same?(previous, account)
            detach_channel_account("telegram", account.id)
            register_telegram_adapter(account, start: true)
          end
        end

        # 适配器运行只依赖启用开关、有效 bot_token 与 api_base_url（其余字段变化不影响收信）。
        private def telegram_same?(old_account : Config::TelegramAccount, new_account : Config::TelegramAccount) : Bool
          old_account.enabled? == new_account.enabled? &&
            old_account.effective_bot_token == new_account.effective_bot_token &&
            old_account.api_base_url == new_account.api_base_url
        end
      end
    end
  end
end
