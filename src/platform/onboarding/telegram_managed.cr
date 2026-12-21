# Telegram Managed Bots 扫码 Provider（M10.2-WP7 #881；
# weixin-qqbot-telegram-channel-onboarding.md §3/§4/§6.5）。
#
# 与 weixin iLink 同构：Provider 只做「深链生成 + attempt 状态查询 + 凭据
# 交付」，claim 与取 token 的工作在 manager listener（独立 fiber，见
# channels/telegram/manager_listener.cr）。两者经 TelegramManagerStore 通信：
#
#   begin   → attempt 入库（单活跃：同 manager+owner 已有活跃则拒绝）
#   深链     → https://t.me/newbot/<manager>/<username>?name=<display>
#             （manager username 由调用方经 manager_username= 注入；链接不写日志）
#   poll    → 查 attempt：waiting → Waiting；authorized → Authorized；
#             cancelled/expired → 对应终态
#   取 token → listener 用 manager token 调 getManagedBotToken(user.id)，
#             child token 走 getMe 校验 id == update.bot.id 后写 vault；
#             Provider.credentials 只在 Authorized 后返回形状
#
# 安全口径：深链含建议 username（非秘密），不进日志由调用方保证；child token
# 只经 listener 进 vault，Provider 不碰 token 值；username 仅作提示，claim
# 一律按 owner_user_id 关联（§6.5：不按 nonce 关联、username 仅提示）。
require "../store/telegram_manager_store"
require "./provider"

module Sebas
  module Platform
    module Onboarding
      module TelegramManaged
        # attempt 总时限与轮询节奏（本地策略，§6.5 不是平台承诺）。
        ATTEMPT_TTL_SECONDS   = 600
        POLL_INTERVAL_SECONDS =   2

        # Provider 侧初值：listener 与 Provider 共享的装配参数。
        record Setup, manager_account_id : String, owner_user_id : Int64,
          manager_username : String, store : Store::TelegramManagerStore

        class Provider < Onboarding::Provider
          getter platform : String

          @setup : Setup
          @last_credentials : Hash(String, String) = {} of String => String
          @creator_id : String? = nil

          def initialize(@setup : Setup)
            @platform = "telegram"
          end

          # manager bot 的公开 username（@ 后不带 @），由装配方注入——深链与
          # 回执展示用；不写日志。
          def manager_username : String
            @setup.manager_username
          end

          # onboarding 域的 device_code 通道承载 attempt id（扫码驱动回填进
          # PollState；listener 与 Provider 靠它定位同一行）。
          def begin_authorization(now : Int64) : BeginResult
            attempt_id = "tg-mb-#{now}-#{Random::Secure.hex(4)}"
            suggested = "sebas_#{Random::Secure.hex(3)}_bot"
            owner = @setup.owner_user_id
            attempt = @setup.store.attempt_create(attempt_id, @setup.manager_account_id,
              owner, suggested, "Sebas child bot")
            unless attempt
              raise Error.new("该 manager/owner 已有进行中的扫码创建 attempt（每 owner 单活跃）——先 cancel 旧 attempt 再重试")
            end
            deep_link = "https://t.me/newbot/#{@setup.manager_username}/#{suggested}?name=Sebas%20child%20bot"
            BeginResult.new(
              verification_url: deep_link,
              expires_in: ATTEMPT_TTL_SECONDS,
              interval: POLL_INTERVAL_SECONDS,
              domain: attempt_id)
          end

          # attempt 定位：PollState.device_code 即 attempt id（begin 写进 domain）。
          def poll(state : PollState) : PollOutcome
            @last_state_id = state.device_code
            attempt = @setup.store.attempt_find(state.device_code)
            return PollOutcome.new(status: PollStatus::Expired) unless attempt
            case attempt.status
            when "authorized"
              @creator_id = attempt.owner_user_id.to_s
              @last_credentials = {} of String => String # credentials 由 listener 侧注入（见 credentials=）
              PollOutcome.new(status: PollStatus::Authorized)
            when "cancelled"
              PollOutcome.new(status: PollStatus::Denied)
            when "failed", "expired"
              PollOutcome.new(status: PollStatus::Expired)
            else
              PollOutcome.new(status: PollStatus::Waiting)
            end
          end

          # listener claim 成功后把 child token 注入（vault 写入由落地服务完成，
          # Provider 不落盘）；Provider 只透传形状。
          def credentials=(hash : Hash(String, String)) : Nil
            @last_credentials = hash
          end

          def credentials : Hash(String, String)
            @last_credentials
          end

          # 扫码者 = manager 配置里的 owner（/start 配对一致性由 listener 校验）。
          def creator : String?
            @creator_id
          end

          # 非秘密元数据：Landing account_fields 白名单过滤后落账号结构字段。
          def platform_metadata : Hash(String, String)
            attempt = latest_attempt
            return {} of String => String unless attempt
            meta = {} of String => String
            if uname = attempt.bot_username.try(&.presence)
              meta["bot_username"] = uname
            end
            meta
          end

          def cancel(state : PollState) : Nil
            @setup.store.attempt_set_status(state.device_code, "cancelled")
          end

          @last_state_id : String? = nil

          private def latest_attempt
            state_id = @last_state_id
            return unless state_id
            @setup.store.attempt_find(state_id)
          end
        end
      end
    end
  end
end
