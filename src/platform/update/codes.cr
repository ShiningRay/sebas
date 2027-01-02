module Sebas
  module Platform
    module Update
      # 自更新域错误（self-update.md §4.1 拒绝码 + §5.4/§5.5 清单拒绝）。
      # code 是机器可判定的拒绝码，契约 E1/E2/E3 按码断言；message 供日志与
      # 管理面展示，不携带凭据或环境变量值（§9 日志脱敏口径）。
      class UpdateError < ::Exception
        getter code : String

        # message 以拒绝码开头：E1/E2/E3 按 code 断言，日志/管理面按全文展示。
        def initialize(@code : String, message : String? = nil)
          super(message ? "#{@code}: #{message}" : @code)
        end
      end

      # 受管资格拒绝码（§4.1 闭集，E1 断言用）。
      module RejectionCode
        UNMANAGED_INSTALL    = "unmanaged_install"
        UNSUPPORTED_INSTALL  = "unsupported_install"
        INSECURE_PERMISSIONS = "insecure_permissions"
        STATE_CORRUPT        = "state_corrupt"
        UNSUPPORTED_PLATFORM = "unsupported_platform"
        UNSUPPORTED_CHANNEL  = "unsupported_channel"
      end

      # 清单与更新判定拒绝码（§5.4/§5.5，E2/E3 断言用）。
      module ManifestCode
        UNSIGNED               = "unsigned"
        UNKNOWN_KEY_ID         = "unknown_key_id"
        BAD_SIGNATURE          = "bad_signature"
        TAMPERED               = "tampered"
        UNKNOWN_FIELD          = "unknown_field"
        MISSING_FIELD          = "missing_field"
        UNKNOWN_PROTOCOL       = "unknown_protocol"
        BAD_VERSION            = "bad_version"
        UNSUPPORTED_CHANNEL    = RejectionCode::UNSUPPORTED_CHANNEL
        UNSUPPORTED_PLATFORM   = RejectionCode::UNSUPPORTED_PLATFORM
        DOWNGRADE_NOT_ALLOWED  = "downgrade_not_allowed"
        PRERELEASE_NOT_ALLOWED = "prerelease_not_allowed"
        MAJOR_NOT_CONFIRMED    = "major_upgrade_requires_confirmation"
        NO_OP                  = "no_op"
      end

      # 获取与暂存拒绝码（self-update.md §6，M13-WP2，E4/E5 断言用）。
      module StageCode
        INVALID_URL           = "invalid_url"
        INSECURE_SCHEME       = "insecure_scheme"
        TOO_MANY_REDIRECTS    = "too_many_redirects"
        REDIRECT_DOWNGRADE    = "redirect_downgrade"
        RESPONSE_TOO_LARGE    = "response_too_large"
        TRUNCATED_DOWNLOAD    = "truncated_download"
        HTTP_STATUS           = "http_status"
        TIMEOUT               = "timeout"
        TRANSPORT_ERROR       = "transport_error"
        SIZE_MISMATCH         = "size_mismatch"
        SHA256_MISMATCH       = "sha256_mismatch"
        UNSUPPORTED_ARCHIVE   = "unsupported_archive"
        UNSAFE_ARCHIVE_PATH   = "unsafe_archive_path"
        ARCHIVE_LINK_REJECTED = "archive_link_rejected"
        ARCHIVE_DUPLICATE     = "archive_duplicate"
        ARCHIVE_LIMIT         = "archive_limit"
        ARCHIVE_ROOT_MISSING  = "archive_root_missing"
        SMOKE_MISMATCH        = "smoke_mismatch"
        SMOKE_FAILED          = "smoke_failed"
        VERSION_CONFLICT      = "version_conflict"
        UPDATE_IN_PROGRESS    = "update_in_progress"
      end

      # 监督器与受控重启拒绝码（self-update.md §7–§8，M13-WP3 #1143）。
      module SupervisorCode
        UNSUPPORTED_ARGUMENTS = "unsupported_arguments"
        NOT_SUPERVISED        = "not_supervised"
        NO_STAGED_UPDATE      = "no_staged_update"
      end

      # 平台矩阵（§4.2）：首期仅 linux_x86_64 与 windows_x86_64；macOS 与未知
      # 架构一律 unsupported_platform，不寻找替代资产、不做近似回退。
      # macOS 也是 unix，必须先于 linux 判定，否则 Intel Mac 会误报 linux_x86_64。
      def self.platform_id(target : String? = nil) : String
        t = target ||
            ({% if flag?(:windows) %} "windows" {% elsif flag?(:darwin) %} "macos" {% elsif flag?(:unix) %} "linux" {% else %} "unknown" {% end %}) + "_" +
            ({% if flag?(:x86_64) %} "x86_64" {% elsif flag?(:aarch64) %} "aarch64" {% else %} "unknown" {% end %})
        t
      end

      def self.supported_platform?(platform : String) : Bool
        {"linux_x86_64", "windows_x86_64"}.includes?(platform)
      end

      # 首渠道闭集（§5.6）：首期仅 stable。
      SUPPORTED_CHANNELS = ["stable"]
    end
  end
end
