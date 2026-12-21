# 渠道扫码 onboarding 的统一状态机（M8.7-WP1 #820）。
# 契约见 docs/design/proposals/channel-qr-onboarding.md §3.1：
#
#   begin → qr_ready → polling → (slow_down | domain_switch) → authorized
#         → credential_store → config_commit → probe → done
#                               ↘ cancelled / expired / denied / failed
#
# 本文件是纯逻辑：不读时钟、不碰 IO、不写 vault 与配置。调用方每次传入
# `now`（epoch 秒），由平台适配器（WP2/WP3）负责真正的 HTTP 轮询。
require "random"

module Sebas
  module Platform
    module Onboarding
      # 单次 attempt 的阶段。Done 之前的三个阶段（credential_store /
      # config_commit / probe）由落地服务逐步推进，失败即停。
      # VerificationRequired（M10.2-WP1 #875）：平台要求二次验证码——暂停
      # 自动轮询，提交 verify（受理→回 Polling；连错达上限→Failed）。
      enum Phase
        QrReady
        Polling
        VerificationRequired
        Authorized
        CredentialStore
        ConfigCommit
        Probe
        Done
        Cancelled
        Expired
        Denied
        Failed
      end

      TERMINAL_PHASES = {
        Phase::Done,
        Phase::Cancelled,
        Phase::Expired,
        Phase::Denied,
        Phase::Failed,
      }

      class Error < Exception
      end

      # 非当前 attempt 的 poll/cancel：并发 `sebas setup` 互相吃结果的口子。
      class StaleAttemptError < Error
      end

      # 不在本阶段允许的迁移上。
      class InvalidTransitionError < Error
      end

      # 刷新已到上限，应转 expired。
      class RefreshLimitError < Error
      end

      # 平台给出的开始结果。`domain` 为初始轮询域（飞书 / 企微不同）。
      record BeginResult,
        verification_url : String,
        expires_in : Int32,
        interval : Int32,
        domain : String = ""

      enum PollStatus
        Waiting
        SlowDown
        DomainSwitch
        Authorized
        Expired
        Denied
        # 平台要求二次验证码（M10.2-WP1 #875）：仅实现了 `Provider#verify`
        # 能力的适配器会返回；未支持渠道保持现有行为（状态闭集向后兼容）。
        VerificationRequired
      end

      # 单次轮询结果。`slow_down` 的增量为平台要求（飞书 +5s），缺省 5 秒。
      # `detail` 是适配器给出的可读拒绝原因（钉钉 FAIL 的 fail_reason），只用于
      # 回执展示；适配器必须先脱敏，不得携带 nonce/device_code/凭据。
      record PollOutcome,
        status : PollStatus,
        interval_delta : Int32 = 0,
        domain : String? = nil,
        detail : String? = nil

      # 到期前最多刷新次数，与 Hermes 的 wx 实现同口径。
      MAX_REFRESHES = 3

      # 平台未给出 slow_down 增量时的兜底。
      DEFAULT_SLOW_DOWN_DELTA = 5

      # 二次验证码的 attempt 内提交上限（M10.2-WP1 #875）：连错达上限转
      # failed 且不写凭据——错误验证码不得无限重试。
      MAX_VERIFY_ATTEMPTS = 3

      # 同一 attempt 两次验证码提交的最小间隔秒（限速口径）；窗口内提交
      # 被拒且不消耗错误计数。
      MIN_VERIFY_INTERVAL = 5

      # 非 TTY 或 --non-interactive：不渲染二维码，只给 URL 并说明需人工扫码，
      # 不静默卡住（提案 §4）。
      def self.interactive_output?(tty : Bool, non_interactive : Bool) : Bool
        tty && !non_interactive
      end

      # 非交互回执：不画矩阵，直接把 URL 交出去。
      def self.non_interactive_notice(url : String, platform : String) : String
        <<-TEXT
          #{platform} 扫码建 Bot 需要在有浏览器的设备上完成，当前为非交互终端，未渲染二维码。
          请在手机或浏览器打开下面的地址，扫码/登录完成后回到这里继续：
            #{url}
          TEXT
      end

      class Attempt
        getter id : String
        getter phase : Phase
        getter result : BeginResult
        getter interval : Int32
        getter next_poll_at : Int64
        getter expires_at : Int64
        getter refresh_count : Int32
        getter domain : String
        getter detail : String?

        # 域切换只允许一次：飞书扫码人属 Lark 租户时整体切到
        # accounts.larksuite.com，之后再切即为异常。
        getter? domain_switched : Bool

        # 二次验证码簿记（M10.2-WP1 #875）：attempt 内连错计数与上次提交
        # 时刻（限速窗口）。
        getter verify_failures : Int32
        getter last_verify_at : Int64

        def initialize(@id : String, @result : BeginResult, now : Int64)
          @phase = Phase::QrReady
          @interval = result.interval
          @expires_at = now + result.expires_in
          @next_poll_at = now
          @refresh_count = 0
          @domain_switched = false
          @domain = result.domain
          @detail = nil
          @verify_failures = 0
          @last_verify_at = 0
        end

        def verification_url : String
          @result.verification_url
        end

        def terminal? : Bool
          TERMINAL_PHASES.includes?(@phase)
        end

        def cancelled? : Bool
          @phase == Phase::Cancelled
        end

        # 到点该轮询了（未到期且已过下个轮询时刻）。
        def poll_due?(now : Int64) : Bool
          return false if terminal?
          return false unless {Phase::QrReady, Phase::Polling}.includes?(@phase)
          now >= @next_poll_at
        end

        # 过期且仍可刷新：调用方应重新 begin 拿新的二维码。
        def needs_refresh?(now : Int64) : Bool
          return false if terminal?
          return false unless {Phase::QrReady, Phase::Polling}.includes?(@phase)
          now >= @expires_at && @refresh_count < MAX_REFRESHES
        end

        # 开始轮询：qr_ready → polling。已过期的二维码不得进入轮询。
        def start_polling(now : Int64) : Nil
          ensure_phase!(Phase::QrReady)
          raise RefreshLimitError.new("二维码已过期，需刷新后重新进入 polling") if now >= @expires_at
          @phase = Phase::Polling
          @next_poll_at = now
        end

        # 应用一次轮询结果。终态 reject 一切后续输入。
        def apply(outcome : PollOutcome, now : Int64) : Nil
          raise InvalidTransitionError.new("attempt 已终止（#{@phase}）") if terminal?

          case outcome.status
          when PollStatus::Waiting, PollStatus::SlowDown, PollStatus::DomainSwitch
            apply_poll_advance(outcome, now)
          when PollStatus::Authorized
            @phase = Phase::Authorized
            @next_poll_at = 0
          when PollStatus::VerificationRequired
            @phase = Phase::VerificationRequired
            @next_poll_at = 0 # 暂停自动轮询，等 verify 提交
            @detail = "平台要求二次验证码"
          when PollStatus::Expired
            @phase = Phase::Expired
            @detail = "平台返回设备码过期"
          when PollStatus::Denied
            @phase = Phase::Denied
            @detail = outcome.detail.presence || "扫码方拒绝授权"
          end
        end

        # 推进轮询组（waiting / slow_down / domain_switch）：统一回 Polling
        # 并按间隔排下次轮询；域切换的一次性限制在此守门。
        private def apply_poll_advance(outcome : PollOutcome, now : Int64) : Nil
          if outcome.status.domain_switch?
            raise InvalidTransitionError.new("域切换只允许一次") if @domain_switched
            next_domain = outcome.domain.try(&.strip)
            raise InvalidTransitionError.new("域切换缺少目标域") if next_domain.nil? || next_domain.empty?
            @domain = next_domain
            @domain_switched = true
          elsif outcome.status.slow_down?
            delta = outcome.interval_delta
            delta = DEFAULT_SLOW_DOWN_DELTA if delta <= 0
            @interval += delta
          end
          @phase = Phase::Polling
          @next_poll_at = now + @interval
        end

        # 到期刷新：换新的二维码与新的过期时间，刷新计数 +1。
        def refresh!(result : BeginResult, now : Int64) : Nil
          ensure_phase!(Phase::QrReady, Phase::Polling)
          unless @refresh_count < MAX_REFRESHES
            raise RefreshLimitError.new("刷新次数已达上限 #{MAX_REFRESHES}")
          end
          @result = result
          @expires_at = now + result.expires_in
          @interval = result.interval
          @next_poll_at = now
          @refresh_count += 1
          @phase = Phase::QrReady
        end

        # 到期且刷新到上限：转 expired，由调用方给出「重新开始」路径。
        def expire_if_exhausted!(now : Int64) : Bool
          return false if terminal?
          return false unless {Phase::QrReady, Phase::Polling}.includes?(@phase)
          unless now >= @expires_at && @refresh_count >= MAX_REFRESHES
            return false
          end
          @phase = Phase::Expired
          @detail = "二维码已过期且刷新达上限"
          true
        end

        # 限速闸（M10.2-WP1 #875）：距上次验证码提交不足 MIN_VERIFY_INTERVAL
        # 秒时为 true——调用方拒收，不调用平台、不消耗错误计数。
        def verify_rate_limited?(now : Int64) : Bool
          return false if @last_verify_at.zero?
          now - @last_verify_at < MIN_VERIFY_INTERVAL
        end

        # 应用一次验证码提交结果（M10.2-WP1 #875）：受理（平台回 waiting/
        # authorized）→ 回 Polling 继续轮询并复位连错计数；平台判错误 →
        # 停留 verification_required 并计数，连错达 MAX_VERIFY_ATTEMPTS 转
        # failed（不写凭据）。last_verify_at 两种结果都记录（限速口径）。
        def apply_verify!(accepted : Bool, now : Int64, reason : String = "") : Nil
          ensure_phase!(Phase::VerificationRequired)
          @last_verify_at = now
          if accepted
            @verify_failures = 0
            @phase = Phase::Polling
            @next_poll_at = now
            @detail = nil
          else
            @verify_failures += 1
            if @verify_failures >= MAX_VERIFY_ATTEMPTS
              @phase = Phase::Failed
              @detail = "验证码连续错误达上限 #{MAX_VERIFY_ATTEMPTS} 次#{reason.empty? ? "" : "：#{reason}"}"
            else
              @detail = reason
            end
          end
        end

        # 落地链：authorized → credential_store → config_commit → probe → done。
        # 每步单独推进，失败即停（调用 fail!）。
        def advance(now : Int64) : Nil
          if terminal?
            raise InvalidTransitionError.new("attempt 已终止（#{@phase}）")
          end

          case @phase
          when Phase::Authorized
            @phase = Phase::CredentialStore
          when Phase::CredentialStore
            @phase = Phase::ConfigCommit
          when Phase::ConfigCommit
            @phase = Phase::Probe
          when Phase::Probe
            @phase = Phase::Done
          else
            raise InvalidTransitionError.new("#{@phase} 阶段无可推进的下一步")
          end
          @next_poll_at = now + @interval if @phase == Phase::CredentialStore
        end

        def fail!(reason : String) : Nil
          return if terminal?
          @phase = Phase::Failed
          @detail = reason
        end

        # 取消幂等：终态再取消为 no-op。取消后不得再写 vault 或配置——
        # advance 在终态一律抛错，落地服务据此断链。
        def cancel(reason : String = "用户取消") : Nil
          return if terminal?
          @phase = Phase::Cancelled
          @detail = reason
        end

        private def ensure_phase!(*allowed : Phase) : Nil
          raise InvalidTransitionError.new("attempt 已终止（#{@phase}）") if terminal?
          unless allowed.includes?(@phase)
            raise InvalidTransitionError.new("当前阶段 #{@phase} 不允许该操作")
          end
        end
      end

      # 进程内单活会话：同一时刻只保留一个 attempt，新 begin 自动取消旧的。
      class Session
        getter current : Attempt?
        getter history : Array(Attempt)

        def initialize
          @history = [] of Attempt
        end

        def begin_attempt(result : BeginResult, now : Int64) : Attempt
          @current.try(&.cancel("被新的 onboarding 取代"))
          attempt = Attempt.new(Session.next_id, result, now)
          @history << attempt
          @current = attempt
        end

        # 只有当前 attempt 的 id 能驱动它；旧 attempt 一律拒绝。
        def poll(attempt_id : String, outcome : PollOutcome, now : Int64) : Attempt
          attempt = current_attempt!(attempt_id, "poll")
          attempt.apply(outcome, now)
          attempt
        end

        def start_polling(attempt_id : String, now : Int64) : Attempt
          attempt = current_attempt!(attempt_id, "poll")
          attempt.start_polling(now)
          attempt
        end

        def refresh(attempt_id : String, result : BeginResult, now : Int64) : Attempt
          attempt = current_attempt!(attempt_id, "refresh")
          attempt.refresh!(result, now)
          attempt
        end

        # 取消幂等：同一 id 重复调用返回同一 attempt，状态不变。
        def cancel(attempt_id : String, reason : String = "用户取消") : Attempt
          attempt = current_attempt!(attempt_id, "cancel")
          attempt.cancel(reason)
          attempt
        end

        # 验证码提交结果落地（M10.2-WP1 #875）：跨 attempt 一律 StaleAttempt
        # 拒绝——并发 `sebas setup` / Web 面板互吃验证码结果的口子。
        def verify(attempt_id : String, accepted : Bool, now : Int64,
                   reason : String = "") : Attempt
          attempt = current_attempt!(attempt_id, "verify")
          attempt.apply_verify!(accepted, now, reason)
          attempt
        end

        def current_attempt(attempt_id : String) : Attempt?
          attempt = @current
          return unless attempt
          attempt.id == attempt_id ? attempt : nil
        end

        private def current_attempt!(attempt_id : String, action : String) : Attempt
          attempt = @current
          if attempt.nil?
            raise StaleAttemptError.new("#{action} 被拒：当前没有进行中的 onboarding")
          end
          unless attempt.id == attempt_id
            raise StaleAttemptError.new(
              "#{action} 被拒：attempt #{attempt_id} 已不是当前 attempt（当前 #{attempt.id}）")
          end
          attempt
        end

        def self.next_id : String
          Random::Secure.hex(8)
        end
      end
    end
  end
end
