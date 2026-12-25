require "json"
require "mutex"
require "random"
require "../../log"
require "../../platform/onboarding/feishu"
require "../../platform/onboarding/dingtalk"
require "../../platform/onboarding/landing"
require "../../platform/onboarding/qr"
require "../../platform/onboarding/probe"
require "../../platform/onboarding/qqbot"
require "../../platform/onboarding/wecom"
require "../../platform/onboarding/weixin"
require "../../platform/onboarding/telegram_managed"
require "../../platform/store/telegram_manager_store"
require "../../channels/telegram/bot_api"
require "../../channels/telegram/manager_listener"

require "../../platform/setup/lock"
require "../../platform/setup/staging"
require "../../platform/config/reload"
require "../../platform/config/loader"
require "./result"

# onboarding.begin / poll / cancel（Web 扫码接线，#867）：网关注入。
#
# 会话与 device_code 全程驻网关内存，凭据不出网关——web 只拿 verification_url
# （非机密）、轮询态与 Landing 五态回执（对齐 im-qr-bot-onboarding.md §4 的
# 宿主态状态机口径）。落地复用 #823 `Landing`（唯一扫码写路径，#692 §7 不新增
# 写机制），经 Setup::Lock 与 CLI setup / `accounts create --qr` 互斥；落地成功
# 后经注入的 reload 通道热生效。provider 异常按 failed 收会话，与 CLI Flow 的
# fail-fast 同语义。同渠道单活：新 begin 使旧 attempt 失效。
#
# 安全口径：device_code、client_secret/credentials、vault 命名空间不进任何
# 回执；错误消息只含状态码/错误码，不含秘密。
module Sebas
  module Admin
    module Service
      class OnboardingService
        SUPPORTED_CHANNELS = %w[lark wecom weixin qqbot telegram dingtalk]

        # 与 setup / `accounts create --qr` 同口径（#866）。
        DEFAULT_AGENT_ID = ::Sebas::Platform::Config::DEFAULT_AGENT_ID

        ACCOUNT_ID_RE = /\A[a-z0-9][a-z0-9_-]{0,63}\z/

        # 二次验证码口径（M10.2-WP1 #875，契约 §4）：4–8 位数字；attempt 内
        # 连错上限与提交限速窗口（与状态机常量同源——ONBOARDING 命名空间引用
        # 避免双写漂移）。
        VERIFY_CODE_RE      = /\A\d{4,8}\z/
        MAX_VERIFY_ATTEMPTS = ::Sebas::Platform::Onboarding::MAX_VERIFY_ATTEMPTS
        MIN_VERIFY_INTERVAL = ::Sebas::Platform::Onboarding::MIN_VERIFY_INTERVAL

        record Session,
          id : String,
          channel : String,
          account_id : String,
          agent_id : String,
          provider : ::Sebas::Platform::Onboarding::Provider,
          domain : String,
          interval : Int32,
          expires_at : Int64,
          # 会话态簿记（M10.2-WP1 #875）：qr_ready / polling /
          # verification_required / verifying——verify 的相位闸与并发单次
          # 生效靠它；验证码连错计数与上次提交时刻（限速窗口）。
          phase : String = "qr_ready",
          verify_failures : Int32 = 0,
          last_verify_at : Int64 = 0

        record LandOutcome,
          receipt : ::Sebas::Platform::Onboarding::Receipt,
          restart_required : Array(String),
          degraded : Array(String),
          # 环境性失败（如 setup 锁占用）可原会话重试；落地真失败则收会话
          retryable : Bool = false,
          # 落地后热生效结果（M10.2-WP2 #876，契约 §7「ReloadFailed」）：nil =
          # 未触发（落地失败/无 reload 钩子）；accepted=false = 配置已写盘但
          # 运行态未生效——错误摘要保留，不被 Receipt#ok? 吞掉
          reload : ::Sebas::Platform::Config::ReloadResult? = nil

        @sessions = {} of String => Session
        @mutex = Mutex.new

        @config_path : Path
        @data_dir : Path
        @vault : ::Sebas::Platform::Keys::EncryptedFileVault?
        @reload : (String -> ::Sebas::Platform::Config::ReloadResult)?
        @prober : ::Sebas::Platform::Onboarding::Prober?
        @provider_factory : Proc(String, ::Sebas::Platform::Onboarding::Provider?)?
        @clock : Proc(Int64)?
        @id_gen : Proc(String)?
        # 钉钉 provider 的 transport 注入（spec 用假 transport 验证默认
        # resolve_provider 的 dingtalk 分支，不联网；线上缺省走 HttpTransport）。
        @dingtalk_transport : ::Sebas::Platform::Onboarding::Dingtalk::Transport?

        def initialize(@config_path : Path, @data_dir : Path,
                       @vault : ::Sebas::Platform::Keys::EncryptedFileVault?,
                       @reload : (String -> ::Sebas::Platform::Config::ReloadResult)? = nil,
                       @prober : ::Sebas::Platform::Onboarding::Prober? = nil,
                       @provider_factory : Proc(String, ::Sebas::Platform::Onboarding::Provider?)? = nil,
                       @clock : Proc(Int64)? = nil,
                       @id_gen : Proc(String)? = nil,
                       @dingtalk_transport : ::Sebas::Platform::Onboarding::Dingtalk::Transport? = nil)
        end

        record BeginInput, channel : String, account_id : String, agent_id : String

        # begin：建会话并取验证 URL。同渠道旧会话即刻失效（单活）。
        def begin_session(params : JSON::Any) : Result
          input = begin_input(params)
          return input if input.is_a?(Result)

          now = clock_now
          provider = resolve_provider(input.channel)
          return Result.invalid("当前平台不支持 #{input.channel} 扫码创建") unless provider
          began = provider.begin_authorization(now)

          id_gen = @id_gen
          id = id_gen ? id_gen.call : Random::Secure.hex(8)
          domain = began.domain.presence || ""
          interval = began.interval
          expires_at = now + began.expires_in
          @mutex.synchronize do
            purge_expired(now)
            @sessions.reject! { |_, existing| existing.channel == input.channel }
            @sessions[id] = Session.new(id, input.channel, input.account_id, input.agent_id,
              provider, domain, interval, expires_at)
          end
          Result.ok({
            "attempt_id"       => jstr(id),
            "channel"          => jstr(input.channel),
            "platform"         => jstr(provider.platform),
            "verification_url" => jstr(began.verification_url),
            # 渲染辅助：01 矩阵（无静区，前端画 SVG 时自加 padding）。URL 才是
            # 规范事实，长 URL 时矩阵尺寸随之增大。
            "qr_matrix"  => JSON::Any.new(begin_qr_matrix(began.verification_url)),
            "interval"   => jint(interval),
            "expires_in" => jint(began.expires_in),
          })
        rescue ex : ::Sebas::Platform::Onboarding::Error
          Result.failure("onboarding begin failed: #{ex.message}", 502)
        rescue ex
          Result.failure("onboarding begin failed: #{ex.message || ex.class.name}", 502)
        end

        # 省略 agent_id 时读取本服务目标配置文件（不读进程全局 CURRENT，避免多实例/测试串扰）：
        # solo 取合并 agents.d 后的唯一 agent，非 solo 保持 main。
        private def default_agent_for_target : String
          config = ::Sebas::Platform::Config::Loader.load(@config_path, config_dir: @config_path.parent)
          config.solo_agent_id || DEFAULT_AGENT_ID
        rescue ::Sebas::Platform::Config::ConfigError | ::File::Error
          DEFAULT_AGENT_ID
        end

        # 验证 URL 的二维码 01 行矩阵（QR.encode 已有 spec 覆盖编码正确性）。
        private def begin_qr_matrix(url : String) : Array(JSON::Any)
          matrix = ::Sebas::Platform::Onboarding::QR.encode(url)
          matrix.modules.map { |line| jstr(line.map { |cell| cell ? "1" : "0" }.join) }
        end

        private def begin_input(params : JSON::Any) : BeginInput | Result
          channel = string_param(params, "channel")
          account_id = string_param(params, "account_id")
          agent_id = string_param(params, "agent_id") || default_agent_for_target
          return Result.invalid("channel is required") unless channel
          return Result.invalid("account_id is required") unless account_id
          unless SUPPORTED_CHANNELS.includes?(channel)
            return Result.invalid("channel '#{channel}' does not support QR onboarding (supported: #{SUPPORTED_CHANNELS.join("/")})")
          end
          unless ACCOUNT_ID_RE.matches?(account_id)
            return Result.invalid("invalid account_id '#{account_id}': must match #{ACCOUNT_ID_RE.inspect}")
          end
          unless ACCOUNT_ID_RE.matches?(agent_id)
            return Result.invalid("invalid agent_id '#{agent_id}': must match #{ACCOUNT_ID_RE.inspect}")
          end
          BeginInput.new(channel, account_id, agent_id)
        end

        # poll：推进一步。authorized 时同步落地并回五态回执（会话即收）。
        # verification_required（M10.2-WP1 #875）：仅 verify_capable? 的渠道
        # 会出现——回执含 verify 限次口径，等 onboarding.verify 提交。
        def poll(params : JSON::Any) : Result
          attempt_id = string_param(params, "attempt_id")
          return Result.invalid("attempt_id is required") unless attempt_id
          # 直读目标会话；过期在下方显式判定（purge 只在 begin 时惰性清理，
          # 避免把「过期」吞成 not_found 丢语义）。
          session = poll_session(attempt_id)
          return session if session.is_a?(Result)

          # 扫码已授权但账号已存在且凭据不同：授权结果留在 provider，等用户
          # 确认后带 overwrite=true 再 poll；不能重复向平台 poll 丢授权。
          if session.phase == "overwrite_required"
            return poll_overwrite(session, attempt_id, params)
          end

          begin
            outcome = session.provider.poll(
              ::Sebas::Platform::Onboarding::PollState.new(session.domain, session.provider.device_code))
            poll_outcome(session, attempt_id, outcome)
          rescue ex
            drop(attempt_id)
            Result.ok({
              "status"     => jstr("failed"),
              "attempt_id" => jstr(session.id),
              "message"    => jstr(ex.message || ex.class.name),
            })
          end
        end

        private def poll_outcome(session : Session, attempt_id : String,
                                 outcome : ::Sebas::Platform::Onboarding::PollOutcome) : Result
          status = outcome.status
          if status.waiting?
            set_phase(attempt_id, "polling")
            return poll_ok(session, "waiting")
          end
          if status.verification_required?
            return poll_verification_required(session, attempt_id)
          end
          if status.slow_down?
            return apply_slow_down(session, attempt_id, outcome)
          end
          if status.domain_switch?
            return apply_domain_switch(session, attempt_id, outcome)
          end
          if status.denied? || status.expired?
            drop(attempt_id)
            return terminal(session, status.denied? ? "denied" : "expired")
          end
          # authorized：同步落地并收会话
          poll_authorized(session, attempt_id)
        end

        # 会话直读与过期判定（poll/verify 共用入口形状）：not_found 404 与
        # 过期收会话语义单点。
        private def poll_session(attempt_id : String) : Session | Result
          session = @mutex.synchronize { @sessions[attempt_id]? }
          return Result.failure("not_found: attempt '#{attempt_id}'", 404) unless session
          if clock_now > session.expires_at
            drop(attempt_id)
            return terminal(session, "expired")
          end
          session
        end

        # verification_required 回执（M10.2-WP1 #875）：附 verify 限次/限速
        # 口径与当前连错计数，等 onboarding.verify 提交。
        private def poll_verification_required(session : Session, attempt_id : String) : Result
          set_phase(attempt_id, "verification_required")
          Result.ok({
            "status"         => jstr("verification_required"),
            "attempt_id"     => jstr(session.id),
            "interval"       => jint(session.interval),
            "verify_max"     => jint(MAX_VERIFY_ATTEMPTS),
            "verify_window"  => jint(MIN_VERIFY_INTERVAL),
            "verify_failure" => jint(session.verify_failures),
          })
        end

        # authorized：同步落地并收会话（retryable 环境失败保留会话可重试）。
        private def poll_authorized(session : Session, attempt_id : String,
                                    overwrite : Bool = false) : Result
          landed = land(session, overwrite)
          if landed.receipt.overwrite_conflict?
            set_phase(attempt_id, "overwrite_required")
            return overwrite_required_result(session)
          end
          drop(attempt_id) unless landed.retryable
          land_result(session, landed)
        end

        private def poll_overwrite(session : Session, attempt_id : String,
                                   params : JSON::Any) : Result
          unless params["overwrite"]?.try(&.as_bool?)
            return overwrite_required_result(session)
          end
          poll_authorized(session, attempt_id, overwrite: true)
        end

        private def overwrite_required_result(session : Session) : Result
          Result.ok({
            "status"             => jstr("overwrite_required"),
            "attempt_id"         => jstr(session.id),
            "channel"            => jstr(session.channel),
            "account_id"         => jstr(session.account_id),
            "ok"                 => jbool(false),
            "overwrite_required" => jbool(true),
            "message"            => jstr(
              "账号 #{session.channel}/#{session.account_id} 已存在且凭据不同；是否覆盖原有配置？"),
          })
        end

        private def apply_slow_down(session : Session, attempt_id : String,
                                    outcome : ::Sebas::Platform::Onboarding::PollOutcome) : Result
          delta = outcome.interval_delta > 0 ? outcome.interval_delta : ::Sebas::Platform::Onboarding::DEFAULT_SLOW_DOWN_DELTA
          interval = session.interval + delta
          @mutex.synchronize do
            @sessions[attempt_id].try do |entry|
              @sessions[attempt_id] = with_interval(entry, interval)
            end
          end
          Result.ok({
            "status"     => jstr("slow_down"),
            "attempt_id" => jstr(session.id),
            "interval"   => jint(interval),
          })
        end

        private def apply_domain_switch(session : Session, attempt_id : String,
                                        outcome : ::Sebas::Platform::Onboarding::PollOutcome) : Result
          domain = outcome.domain
          if domain
            @mutex.synchronize do
              @sessions[attempt_id].try do |entry|
                @sessions[attempt_id] = with_domain(entry, domain)
              end
            end
          end
          poll_ok(session, "waiting")
        end

        # cancel：主动收会话（web 侧关闭面板 / 重选渠道时调用）。
        def cancel(params : JSON::Any) : Result
          attempt_id = string_param(params, "attempt_id")
          return Result.invalid("attempt_id is required") unless attempt_id
          return Result.failure("not_found: attempt '#{attempt_id}'", 404) unless drop(attempt_id)
          Result.ok({"status" => jstr("cancelled"), "attempt_id" => jstr(attempt_id)})
        end

        # onboarding.verify（M10.2-WP1 #875，契约 §4）：二次验证码提交。
        # 复用 attempt 单活（@sessions 直读+互斥改写）与现有鉴权（命令面
        # token 闸）；验证码只在进程内存校验路径流转，不进日志/回执/配置。
        # 语义：错误验证码停留 verification_required 并计数（平台回执复位），
        # 连错达上限转 failed 且不写凭据（会话收口）；窗口内重复提交 429
        # 不计数；并发提交靠相位预留（verifying）单次生效。
        def verify(params : JSON::Any) : Result
          attempt_id = string_param(params, "attempt_id")
          code = string_param(params, "code")
          return Result.invalid("attempt_id is required") unless attempt_id
          return Result.invalid("code is required") unless code
          return Result.invalid("code must be 4-8 digits") unless VERIFY_CODE_RE.matches?(code)

          now = clock_now
          session = @mutex.synchronize { @sessions[attempt_id]? }
          return Result.failure("not_found: attempt '#{attempt_id}'", 404) unless session
          unless session.provider.verify_capable?
            return Result.invalid("渠道 #{session.channel} 不支持验证码验证")
          end
          reserved = reserve_verify(attempt_id, session, now)
          return reserved if reserved.is_a?(Result)

          begin
            outcome = session.provider.verify(code,
              ::Sebas::Platform::Onboarding::PollState.new(session.domain, session.provider.device_code))
          rescue ex
            # 平台/网络异常不是「错误验证码」：不计连错，复位相位回待验证
            set_phase(attempt_id, "verification_required")
            return Result.failure("onboarding verify failed: #{ex.message || ex.class.name}", 502)
          end
          accepted = outcome.status.waiting? || outcome.status.authorized?
          if accepted
            finish_verify(attempt_id, "polling", 0, now)
            return Result.ok({
              "status"     => jstr("polling"),
              "attempt_id" => jstr(attempt_id),
              "interval"   => jint(session.interval),
            })
          end
          failures = session.verify_failures + 1
          if failures >= MAX_VERIFY_ATTEMPTS
            drop(attempt_id)
            return Result.ok({
              "status"     => jstr("failed"),
              "attempt_id" => jstr(attempt_id),
              "message"    => jstr("验证码连续错误达上限 #{MAX_VERIFY_ATTEMPTS} 次，未写凭据"),
            })
          end
          finish_verify(attempt_id, "verification_required", failures, now)
          Result.ok({
            "status"         => jstr("verification_required"),
            "attempt_id"     => jstr(attempt_id),
            "verify_max"     => jint(MAX_VERIFY_ATTEMPTS),
            "verify_window"  => jint(MIN_VERIFY_INTERVAL),
            "verify_failure" => jint(failures),
          })
        end

        # 相位闸 + 限速 + 并发预留：verification_required → verifying（持锁
        # 原子迁移）；窗口内提交或非待验证相位在此拒绝（不触平台、不计数）。
        private def reserve_verify(attempt_id : String, session : Session,
                                   now : Int64) : Result?
          @mutex.synchronize do
            current = @sessions[attempt_id]?
            return Result.failure("not_found: attempt '#{attempt_id}'", 404) unless current
            unless current.phase == "verification_required"
              return Result.invalid("attempt #{attempt_id} 处于 #{current.phase}：无待验证的验证码")
            end
            if current.last_verify_at > 0 && now - current.last_verify_at < MIN_VERIFY_INTERVAL
              return Result.failure("verify rate limited：每 #{MIN_VERIFY_INTERVAL}s 至多提交一次", 429)
            end
            @sessions[attempt_id] = with_verify(current, "verifying", current.verify_failures, now)
          end
          nil
        end

        private def finish_verify(attempt_id : String, phase : String,
                                  failures : Int32, now : Int64) : Nil
          @mutex.synchronize do
            @sessions[attempt_id].try do |entry|
              @sessions[attempt_id] = with_verify(entry, phase, failures, now)
            end
          end
        end

        # ---- 落地（唯一扫码写路径：#823 Landing）----

        private def land(session : Session, overwrite : Bool = false) : LandOutcome
          vault = @vault
          unless vault
            raise ::Sebas::Platform::Onboarding::Error.new("onboarding service 未装配 vault")
          end
          begin
            lock = ::Sebas::Platform::Setup::Lock.acquire(@data_dir,
              ::Sebas::Platform::Setup::Staging.marker_path(@config_path.parent), wait: 0.seconds)
          rescue ::Sebas::Platform::Setup::LockHeld
            return LandOutcome.new(failed_receipt(session, "已有 setup 正在运行或残留锁；确认没有其它 setup 进程后再重试"),
              [] of String, [] of String, true)
          end

          begin
            # 平台非秘密元数据（M10.2-WP3 #877）：weixin 的 bot_id/api_base_url
            # 经 account_fields 白名单（Landing.ACCOUNT_FIELD_KEYS）落账号结构
            # 字段；缺省空——lark/wecom 行为不变。
            request = ::Sebas::Platform::Onboarding::LandingRequest.new(
              channel: session.channel, account_id: session.account_id,
              platform: session.provider.platform, credentials: session.provider.credentials,
              creator: session.provider.creator, agent_id: session.agent_id,
              account_fields: session.provider.platform_metadata)
            landing = ::Sebas::Platform::Onboarding::Landing.new(@config_path, vault,
              prober: @prober || ::Sebas::Platform::Onboarding::NetworkProber.new)
            receipt = landing.land(request, overwrite)
            reloaded = reload_after_landing(receipt)
            LandOutcome.new(receipt,
              reloaded ? reloaded.restart_required : [] of String,
              reloaded ? reloaded.degraded : [] of String,
              reload: reloaded)
          ensure
            lock.release(prune: true)
          end
        end

        # 落地成功（Accepted/Unverified/Duplicate）后热生效；失败态配置未变，
        # 不触发 reload。reload 结果整体保留（M10.2-WP2 #876 ReloadFailed）：
        # accepted=false（配置被拒/适配器装配失败）连同 errors 回传调用方，
        # 区分「配置已保存」与「运行态已生效」；reload 本身抛异常也归一为
        # failed ReloadResult，不再只留日志。
        private def reload_after_landing(receipt : ::Sebas::Platform::Onboarding::Receipt) : ::Sebas::Platform::Config::ReloadResult?
          return unless receipt.ok?
          reload = @reload
          return unless reload
          begin
            reload.call(File.read(@config_path))
          rescue ex
            Log.error { "onboarding post-landing reload failed: #{ex.message}" }
            ::Sebas::Platform::Config::ReloadResult.new(
              false, ["reload failed: #{ex.message}"], [] of String, [] of String)
          end
        end

        private def land_result(session : Session, outcome : LandOutcome) : Result
          receipt = outcome.receipt
          # reload 三态（M10.2-WP2 #876）：applied=运行态已生效；failed=配置已
          # 写盘但热更新未接受（含适配器装配失败），错误摘要随回执透出；
          # skipped=落地失败或无 reload 钩子（此时不得宣称账号已上线）。
          reload_status, reload_errors =
            if (reloaded = outcome.reload).nil?
              {"skipped", [] of String}
            elsif reloaded.accepted
              {"applied", [] of String}
            else
              {"failed", reloaded.errors}
            end
          Result.ok({
            "status"           => jstr(receipt.status.to_s.downcase),
            "attempt_id"       => jstr(session.id),
            "channel"          => jstr(receipt.channel),
            "account_id"       => jstr(receipt.account_id),
            "ok"               => jbool(receipt.ok?),
            "message"          => jstr(receipt.message),
            "notes"            => JSON::Any.new(receipt.notes.map { |note| JSON::Any.new(note) }),
            "restart_required" => JSON::Any.new(outcome.restart_required.map { |item| JSON::Any.new(item) }),
            "degraded"         => JSON::Any.new(outcome.degraded.map { |item| JSON::Any.new(item) }),
            "reload"           => jstr(reload_status),
            "reload_errors"    => JSON::Any.new(reload_errors.map { |item| JSON::Any.new(item) }),
            "retryable"        => jbool(outcome.retryable),
          })
        end

        private def failed_receipt(session : Session, message : String) : ::Sebas::Platform::Onboarding::Receipt
          ::Sebas::Platform::Onboarding::Receipt.new(
            ::Sebas::Platform::Onboarding::ReceiptStatus::Failed,
            session.channel, session.account_id, message)
        end

        # ---- 会话簿记 ----

        private def resolve_provider(channel : String) : ::Sebas::Platform::Onboarding::Provider?
          if factory = @provider_factory
            return factory.call(channel)
          end
          case channel
          when "lark"   then ::Sebas::Platform::Onboarding::Feishu::Provider.new
          when "wecom"  then ::Sebas::Platform::Onboarding::Wecom::Provider.new
          when "weixin" then ::Sebas::Platform::Onboarding::Weixin::Provider.new
          when "qqbot"  then ::Sebas::Platform::Onboarding::Qqbot::Provider.new
          when "dingtalk"
            ::Sebas::Platform::Onboarding::Dingtalk::Provider.new(
              @dingtalk_transport || ::Sebas::Platform::Onboarding::Dingtalk::HttpTransport.new)
          when "telegram" then telegram_managed_provider
          end
        end

        # Telegram Managed（M10.2-WP7 #881，契约 §6.5/Q12=A）：provider 只在
        # gateway 进程构造（listener 同进程 claim；CLI 侧经 IPC 委托本服务）。
        # manager token 经 token_ref 解析 vault（不落日志）；manager username
        # 由 getMe 探测（顺带验证 token 有效性）；attempt 状态落
        # TelegramManagerStore（data_dir/sebas.db）。
        private def telegram_managed_provider : ::Sebas::Platform::Onboarding::Provider?
          config = ::Sebas::Platform::Config::Loader.from_content(File.read(@config_path), @config_path.parent)
          manager = config.channels.telegram.try(&.manager_bot)
          unless manager && manager.owner_user_id
            raise ::Sebas::Platform::Onboarding::Error.new(
              "telegram 扫码创建需要 channels.telegram.manager_bot 配置（token_ref + owner_user_id）；gateway 未配置时请用手工 bot_token 路径")
          end
          vault = @vault
          unless vault
            raise ::Sebas::Platform::Onboarding::Error.new("onboarding service 未装配 vault")
          end
          ref = ::Sebas::Platform::Keys::CredentialRef.parse(manager.token_ref)
          token = vault.get(ref.channel_type, ref.account_id, ref.name)
          if token.nil? || token.strip.empty?
            raise ::Sebas::Platform::Onboarding::Error.new("manager token_ref 在 vault 中无值（#{ref.channel_type}/#{ref.account_id}/#{ref.name}）")
          end
          api = ::Sebas::Channels::Telegram::BotApi.new(token, nil, poll_timeout: 10)
          me = api.me
          username = me.try(&.dig?("result", "username")).try(&.as_s?) ||
                     me.try(&.dig?("username")).try(&.as_s?)
          owner = manager.owner_user_id
          unless owner
            raise ::Sebas::Platform::Onboarding::Error.new("manager_bot.owner_user_id 必须为正整数")
          end
          store = ::Sebas::Platform::Store::TelegramManagerStore.new(::Sebas::Platform::Store::Store.new(@data_dir / "sebas.db").db)
          ::Sebas::Platform::Store::TelegramManagerStore.ensure_runtime_schema(store.db)
          ::Sebas::Platform::Onboarding::TelegramManaged::Provider.new(
            ::Sebas::Platform::Onboarding::TelegramManaged::Setup.new(
              ::Sebas::Channels::Telegram::ManagerListener::MANAGER_ACCOUNT_ID,
              owner,
              username || "manager",
              store))
        end

        private def clock_now : Int64
          clock = @clock
          clock ? clock.call : Time.utc.to_unix
        end

        private def purge_expired(now : Int64) : Nil
          @sessions.reject! { |_, session| session.expires_at < now }
        end

        private def drop(attempt_id : String) : Bool
          @mutex.synchronize { @sessions.delete(attempt_id) } != nil
        end

        private def poll_ok(session : Session, status : String) : Result
          Result.ok({"status" => jstr(status), "attempt_id" => jstr(session.id),
                     "interval" => jint(session.interval)})
        end

        private def terminal(session : Session, status : String) : Result
          Result.ok({"status" => jstr(status), "attempt_id" => jstr(session.id)})
        end

        private def with_interval(session : Session, interval : Int32) : Session
          Session.new(session.id, session.channel, session.account_id, session.agent_id,
            session.provider, session.domain, interval, session.expires_at,
            session.phase, session.verify_failures, session.last_verify_at)
        end

        private def with_domain(session : Session, domain : String) : Session
          Session.new(session.id, session.channel, session.account_id, session.agent_id,
            session.provider, domain, session.interval, session.expires_at,
            session.phase, session.verify_failures, session.last_verify_at)
        end

        # 会话态簿记（M10.2-WP1 #875）：相位迁移与验证码簿记（互斥内改写）。
        private def set_phase(attempt_id : String, phase : String) : Nil
          @mutex.synchronize do
            @sessions[attempt_id].try do |entry|
              @sessions[attempt_id] = with_verify(entry, phase, entry.verify_failures, entry.last_verify_at)
            end
          end
        end

        private def with_verify(session : Session, phase : String, failures : Int32,
                                last_verify_at : Int64) : Session
          Session.new(session.id, session.channel, session.account_id, session.agent_id,
            session.provider, session.domain, session.interval, session.expires_at,
            phase, failures, last_verify_at)
        end

        private def string_param(params : JSON::Any, key : String) : String?
          value = params.as_h?.try(&.[key]?)
          return unless value
          text = value.as_s?
          return unless text
          text.strip.presence
        end

        private def jstr(value : String) : JSON::Any
          JSON::Any.new(value)
        end

        private def jint(value : Int32) : JSON::Any
          JSON::Any.new(value.to_i64)
        end

        private def jbool(value : Bool) : JSON::Any
          JSON::Any.new(value)
        end
      end
    end
  end
end
