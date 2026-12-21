# Telegram manager bot 独立 listener（M10.2-WP7 #881；
# weixin-qqbot-telegram-channel-onboarding.md §6.5/§7）。
#
# 职责边界（§6.5 硬约束）：不注册 Registry/Supervisor——受监督 fiber 由 gateway
# 装配层 spawn；独立 token（manager token）与独立 offset（本仓储持久化）；
# 只处理两类 update（原始 JSON 解析，不进既有 Update 收发语义——卡面非目标）：
#
#   message（/start）  —— owner 配对确认：from.id == manager owner_user_id 时记
#                        配对；非 owner 的 /start 忽略（隔离审计，不回复）；
#   managed_bot        —— 扫码创建 claim：同 owner 且有活跃 attempt 才 claim；
#                        username 仅作提示（claim 按 user.id，改 username 仍
#                        关联当前 attempt）；无 attempt、非 owner 一律隔离审计，
#                        不取 token、不建账号。
#
# claim 流程（全失败可回退，不写半套凭据）：
#   1. handled 去重（update id 重放丢弃）
#   2. owner 校验（managed_bot.user.id == manager owner_user_id）
#   3. 活跃 attempt 定位（无 → 隔离）
#   4. getManagedBotToken(user.id) 取 child token（失败 → attempt 置 failed +
#      隔离审计，不写 vault）
#   5. child token getMe 校验 id == managed_bot.bot.id（不一致 → failed 隔离）
#   6. attempt_claim 回填 bot 身份 + ClaimRegistry 登记子 token（进程内存单点，
#      Provider.credentials 经它交付落地服务写 vault——token 唯一家是 vault，
#      本文件与仓储都不落 token 明文）
#
# Bot API 9.6 形态按官方引用与 Hermes 实现交叉核实（契约 §13）；真机往返留
# WP9，spec 全替身零网络。
require "json"
require "digest/sha256"
require "../../platform/store/telegram_manager_store"
require "./bot_api"

module Sebas
  module Channels
    module Telegram
      Log = ::Sebas::Log.for("channels.telegram.manager")

      # claim 成果的进程内单点（attempt_id → child token）：listener 写入，
      # Provider.credentials 读取后即清除。token 永不进库/日志/配置文本。
      module ClaimRegistry
        @@claims = {} of String => String

        def self.record(attempt_id : String, token : String) : Nil
          @@claims[attempt_id] = token
        end

        def self.take(attempt_id : String) : String?
          @@claims.delete(attempt_id)
        end

        def self.reset : Nil
          @@claims.clear
        end
      end

      # Bot API 9.6 受管更新载荷（listener 侧局部解析形状）。
      record ManagedBotPayload, bot_id : Int64, bot_username : String?, user_id : Int64

      class ManagerListener
        # manager 在 attempt 表与深链装配里的固定标识（manager bot 不建
        # Channel Account，不进 Registry/Binding——§6.5）。
        MANAGER_ACCOUNT_ID = "manager"

        LONG_POLL_TIMEOUT_S = 35

        record Setup,
          manager_account_id : String,
          owner_user_id : Int64,
          manager_token : String,
          api_base_url : String?,
          store : ::Sebas::Platform::Store::TelegramManagerStore,
          # child token 校验 API 的构造口（spec 替身注入；缺省真实 BotApi）。
          child_api_factory : Proc(String, BotApi) = ->(t : String) { BotApi.new(t, nil) }

        @running = Atomic(Bool).new(false)
        @health = "offline"

        @api : BotApi

        def initialize(@setup : Setup, api : BotApi? = nil,
                       @sleeper : Proc(Int32, Nil) = ->(s : Int32) { sleep s.seconds })
          @api = api || BotApi.new(@setup.manager_token, @setup.api_base_url,
            poll_timeout: LONG_POLL_TIMEOUT_S)
          # manager token 指纹（热更判重用）：不存明文，不进日志。
          @token_fingerprint = Digest::SHA256.hexdigest(@setup.manager_token)[0, 16]
        end

        # 热更判重：owner 与 token 指纹都未变才复用旧 listener。
        def same_config?(owner_user_id : Int64, manager_token : String) : Bool
          @setup.owner_user_id == owner_user_id &&
            @token_fingerprint == Digest::SHA256.hexdigest(manager_token)[0, 16]
        end

        def health : String
          @health
        end

        def running? : Bool
          @running.get
        end

        def start : Nil
          return if @running.swap(true)
          ::Sebas::Platform::Store::TelegramManagerStore.ensure_runtime_schema(@setup.store.db)
          spawn(name: "sebas-tg-manager-listener") { run_loop }
        end

        def stop : Nil
          @running.set(false)
          @health = "stopped"
        end

        # 同步处理单条原始 update（spec 与 run_loop 共用入口）。
        def handle_raw(raw : ::JSON::Any) : Nil
          update_id = raw.dig?("update_id").try(&.as_i64?) || 0_i64
          return unless update_id > 0
          if mb_raw = raw["managed_bot"]?
            handle_managed_bot(update_id, mb_raw)
          elsif (raw["message"]?.try(&.dig?("text")).try(&.as_s?)) == "/start"
            handle_start(update_id, raw.dig?("message", "from", "id").try(&.as_i64?))
          end
        end

        private def run_loop : Nil
          @health = "online"
          offset : Int64 = @setup.store.offset_find(@setup.manager_account_id)
          while @running.get
            begin
              updates = @api.get_raw_updates(offset == 0 ? nil : offset)
              updates.each do |raw|
                handle_raw(raw)
                next_id = raw.dig?("update_id").try(&.as_i64?) || 0_i64
                offset = next_id + 1 if next_id > 0
                @setup.store.offset_save(@setup.manager_account_id, offset)
              end
              @health = "online"
              @sleeper.call(1)
            rescue ex
              # 单轮失败退避后由 while 自然重试（offset 持久化，重放安全）。
              Log.error(exception: ex) { "manager listener 轮询失败，退避重连" }
              @health = "degraded"
              @sleeper.call(5)
            end
          end
        end

        private def handle_start(update_id : Int64, from_id : Int64?) : Nil
          if from_id == @setup.owner_user_id
            Log.info { "manager owner /start 配对确认（owner=#{from_id}）" }
          else
            @setup.store.isolated_log(@setup.manager_account_id, update_id, from_id,
              "/start from non-owner ignored")
          end
        end

        private def handle_managed_bot(update_id : Int64, mb_raw : ::JSON::Any) : Nil
          mb = parse_payload(update_id, mb_raw)
          return unless mb

          # 1) 重放去重：已处理过的 update 直接丢弃。
          return unless @setup.store.handled_mark(@setup.manager_account_id, update_id)

          # 2) owner 校验：非 owner 的受管更新进隔离，不建账号。
          unless mb.user_id == @setup.owner_user_id
            @setup.store.isolated_log(@setup.manager_account_id, update_id, mb.user_id,
              "managed_bot from non-owner ignored")
            return
          end

          # 3) 活跃 attempt 定位：单活约束已在库层保证，无活跃即隔离。
          attempt = @setup.store.attempt_active_for(@setup.manager_account_id, mb.user_id)
          unless attempt
            @setup.store.isolated_log(@setup.manager_account_id, update_id, mb.user_id,
              "managed_bot without active attempt isolated")
            return
          end
          @setup.store.attempt_set_status(attempt.id, "claiming")

          # 4) 取 child token：失败不写半套凭据。
          token = fetch_child_token(mb.user_id)
          if token.nil? || token.empty?
            @setup.store.attempt_set_status(attempt.id, "failed")
            @setup.store.isolated_log(@setup.manager_account_id, update_id, mb.user_id,
              "getManagedBotToken failed; no credentials written")
            return
          end

          # 5) child getMe 身份校验：id 不一致不写凭据。
          child_api = @setup.child_api_factory.call(token)
          me = child_api.me
          child_id = me.try(&.dig?("result", "id").try(&.as_i64?)) ||
                     me.try(&.dig?("id").try(&.as_i64?))
          if child_id.nil? || child_id != mb.bot_id
            @setup.store.attempt_set_status(attempt.id, "failed")
            @setup.store.isolated_log(@setup.manager_account_id, update_id, mb.user_id,
              "child getMe identity mismatch; no credentials written")
            return
          end

          # 6) claim 落库 + 子 token 进进程内单点（落地服务经 Provider 交付）。
          @setup.store.attempt_claim(attempt.id, mb.bot_id.to_s, mb.bot_username || "")
          ClaimRegistry.record(attempt.id, token)
          Log.info { "managed bot claimed（attempt=#{attempt.id}）" }
        end

        private def parse_payload(update_id : Int64, mb_raw : ::JSON::Any) : ManagedBotPayload?
          bot_id = mb_raw.dig?("bot", "id").try(&.as_i64?)
          user_id = mb_raw.dig?("user", "id").try(&.as_i64?)
          unless bot_id && user_id
            @setup.store.isolated_log(@setup.manager_account_id, update_id, nil,
              "managed_bot payload malformed")
            return
          end
          username = mb_raw.dig?("bot", "username").try(&.as_s?)
          ManagedBotPayload.new(bot_id, username, user_id)
        end

        private def fetch_child_token(user_id : Int64) : String?
          @api.get_managed_bot_token(user_id)
        end
      end
    end
  end
end
