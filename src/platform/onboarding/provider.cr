# 渠道扫码 onboarding 的平台适配器契约（M8.7-WP2 #821）。
# 契约见 docs/design/proposals/channel-qr-onboarding.md §3.2：
#
#   每个平台实现三个纯 HTTP 动作，由状态机驱动；适配器不碰配置与 vault。
#
# 本文件只放抽象契约与轮询入参，平台实现见 feishu.cr / wecom.cr。
require "./state"

module Sebas
  module Platform
    module Onboarding
      # 一次 poll 的入参。`domain` 取自 attempt 的当前轮询域（飞书可能被
      # `tenant_brand` 切到 larksuite.com），`device_code` 由 begin 阶段持有。
      record PollState, domain : String, device_code : String

      # 平台适配器统一契约。
      abstract class Provider
        # 平台标识（写进账号配置的 `platform` 字段）：feishu.cn / larksuite.com。
        abstract def platform : String

        # 开始授权：拿验证 URL、过期时间与轮询间隔。
        abstract def begin_authorization(now : Int64) : BeginResult

        # 轮询一次。适配器不改 attempt 状态，只回 PollOutcome。
        abstract def poll(state : PollState) : PollOutcome

        # 授权成功后的凭据（形状由平台定，落地服务负责校验与写入）。
        abstract def credentials : Hash(String, String)

        # 当前设备码 / 扫码会话标识：扫码驱动把它与 attempt 的当前域一起回填进
        # `PollState`。开始授权时由适配器自己保存（飞书 device_code、企微 scode）。
        def device_code : String
          ""
        end

        # 平台返回的扫码者标识（飞书 `user_info.open_id`）。平台不给（如企微）
        # 时为 nil——落地服务据此决定是否生成「仅本人单聊」的默认访问绑定，
        # 不降级成全开放（提案 §4 Q4=A）。
        def creator : String?
          nil
        end

        # ---- 二次验证码能力（M10.2-WP1 #875，契约 §4；可选）----

        # 是否支持验证码二次验证。缺省 false：未实现的平台 poll 永不回
        # `PollStatus::VerificationRequired`，`verify` 调用不可达——现有
        # lark/wecom 行为不变。
        def verify_capable? : Bool
          false
        end

        # 提交验证码并回一次平台判定：受理（验证码正确、会话推进）回
        # `Waiting`/`Authorized`；平台判错误码回 `VerificationRequired`
        # （停留待重试，连错计数由状态机登记）。验证码只经本方法进平台
        # 请求，不进日志/回执/配置。
        def verify(code : String, state : PollState) : PollOutcome
          raise Error.new("#{platform} 不支持验证码验证")
        end

        # 平台返回的非秘密元数据（M10.2-WP1 #875 account_fields 内部扩展点，
        # M10.2-WP3 #877 接线）：经 LandingRequest.account_fields 过白名单后
        # 落账号结构字段；缺省空——secret 永不进此通道。
        def platform_metadata : Hash(String, String)
          {} of String => String
        end
      end

      # 平台返回凭据但这些字段不可用：禁止「看起来成功」，按失败处理。
      class CredentialMissingError < Error
      end
    end
  end
end
