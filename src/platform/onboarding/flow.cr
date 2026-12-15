# 扫码流程驱动（M8.7-WP4 #823；提案 §3.1、§4）。
#
# 把一个平台适配器（Provider）接到状态机（Session / Attempt）上：渲染二维码或
# URL、按间隔轮询、到期刷新（≤3 次）、取消与终态回执。所有输入输出经注入的
# 打印函数 / 时钟 / 休眠函数，spec 用替身即可覆盖全部路径，不必联网或真等。
require "./state"
require "./provider"
require "./qr"

module Sebas
  module Platform
    module Onboarding
      # 扫码流程的终态（authorized / expired / denied / cancelled / failed）。
      enum FlowStatus
        Authorized
        Expired
        Denied
        Cancelled
        Failed
      end

      # 一次扫码流程的结果：授权成功时带凭据与创建者标识（可能为 nil），
      # 失败时为根因文案（不含秘密）。
      record FlowResult,
        status : FlowStatus,
        attempt : Attempt,
        credentials : Hash(String, String),
        platform : String,
        creator : String?,
        device_code : String,
        detail : String?

      class Flow
        getter session : Session
        getter attempt : Attempt?
        getter provider : Provider

        @cancel_requested = false

        def initialize(@provider : Provider,
                       @print : Proc(String, Nil),
                       @interactive : Bool = true,
                       @clock : Proc(Int64) = -> { Time.utc.to_unix },
                       @sleeper : Proc(Time::Span, Nil) = ->(span : Time::Span) { sleep span },
                       @session : Session = Session.new)
        end

        # 请求取消：下一轮循环起点生效；终态再取消为 no-op。
        def cancel(reason : String = "用户取消") : Nil
          @cancel_requested = true
          if attempt = @attempt
            @session.cancel(attempt.id, reason)
          end
        end

        # 完整流程：begin → 渲染 → 轮询（含刷新/取消）→ 终态。
        # `begin_authorization` 失败（网络/参数）直接向调用方抛出。
        def run : FlowResult
          now = @clock.call
          began = @provider.begin_authorization(now)
          attempt = @session.begin_attempt(began, now)
          @attempt = attempt
          present(attempt)
          @session.start_polling(attempt.id, now)
          poll_loop(attempt)
        end

        private def poll_loop(attempt : Attempt) : FlowResult
          loop do
            now = @clock.call
            if @cancel_requested
              @session.cancel(attempt.id)
              return finish(attempt)
            end
            if attempt.needs_refresh?(now)
              refresh(attempt, now)
              next if attempt.terminal?
            end
            if attempt.expire_if_exhausted!(now)
              return finish(attempt)
            end
            if attempt.poll_due?(now)
              poll_once(attempt, now)
            end
            case attempt.phase
            when Phase::Authorized, Phase::Expired, Phase::Denied,
                 Phase::Cancelled, Phase::Failed
              return finish(attempt)
            end
            wait(attempt)
          end
        end

        private def poll_once(attempt : Attempt, now : Int64) : Nil
          state = PollState.new(attempt.domain, @provider.device_code)
          outcome = @provider.poll(state)
          @session.poll(attempt.id, outcome, now)
          if outcome.status == PollStatus::DomainSwitch
            @print.call("  已切换轮询域：#{attempt.domain}")
          end
        rescue ex
          @session.current_attempt(attempt.id).try(&.fail!(ex.message || ex.class.name))
        end

        private def refresh(attempt : Attempt, now : Int64) : Nil
          refreshed = @provider.begin_authorization(now)
          @session.refresh(attempt.id, refreshed, now)
          present(attempt)
          @session.start_polling(attempt.id, now)
        rescue ex
          @session.current_attempt(attempt.id).try(&.fail!("刷新二维码失败：#{ex.message || ex.class.name}"))
        end

        private def wait(attempt : Attempt) : Nil
          now = @clock.call
          target = attempt.next_poll_at
          target = attempt.expires_at if attempt.expires_at < target
          delay = target - now
          return if delay <= 0

          @sleeper.call(delay.seconds)
        end

        private def present(attempt : Attempt) : Nil
          url = attempt.verification_url
          if @interactive
            @print.call("#{@provider.platform} 扫码创建：请扫描二维码，或在浏览器打开：")
            @print.call(url)
            begin
              @print.call(QR.render(QR.encode(url)).chomp)
            rescue ex
              @print.call("二维码渲染失败（#{ex.message}）；请直接复制上面的地址打开。")
            end
          else
            @print.call(Onboarding.non_interactive_notice(url, @provider.platform))
          end
        end

        private def finish(attempt : Attempt) : FlowResult
          status = status_for(attempt.phase)
          credentials = status == FlowStatus::Authorized ? @provider.credentials : ({} of String => String)
          print_finish(status, attempt.detail)
          FlowResult.new(status, attempt, credentials, @provider.platform,
            @provider.creator, @provider.device_code, attempt.detail)
        end

        private def status_for(phase : Phase) : FlowStatus
          case phase
          when Phase::Authorized then FlowStatus::Authorized
          when Phase::Expired    then FlowStatus::Expired
          when Phase::Denied     then FlowStatus::Denied
          when Phase::Cancelled  then FlowStatus::Cancelled
          else                        FlowStatus::Failed
          end
        end

        private def print_finish(status : FlowStatus, detail : String?) : Nil
          case status
          when FlowStatus::Authorized
            @print.call("  授权成功。#{@provider.platform}")
          when FlowStatus::Expired
            @print.call("  授权已过期：#{detail || "二维码已过期，请重新开始"}")
          when FlowStatus::Denied
            @print.call("  授权被拒绝：#{detail || "扫码方拒绝"}")
          when FlowStatus::Cancelled
            @print.call("  已取消扫码创建：#{detail || "用户取消"}")
          else
            @print.call("  扫码创建失败：#{detail || "未知错误"}")
          end
        end
      end
    end
  end
end
