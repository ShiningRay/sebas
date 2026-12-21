require "../keys/credential_ref"

# 渠道凭据引用解析（M4x-Setup-WP4 #560）。
#
# YAML 里只写 `keyring:<channel>/<account>/<name>` 指针；装配适配器之前把指针
# 解析进账号的 `credentials`（就地合并，解析值覆盖同名明文）。三条口径：
# - **装配前**解析：适配器拿到的一律是真值，不在收发路径上查 vault；
# - **fail-closed**：条目缺失/为空/引用指错账号时抛错，让 gateway 启动失败，
#   而不是带着空密钥半可用地跑起来；
# - **热更新重新解析**：`apply_config` 换 root 时对新 config 再跑一遍，于是
#   vault 里轮换过的值会在下一次重建适配器时生效。
module Sebas
  module Platform
    module CLI
      module GatewayChannelCredentials
        # 热更新前重开 vault：setup 可能在另一个进程里改了 secrets.vault，
        # 常驻实例的内存快照不会自动更新（不重开就永远读旧值）。
        private def reload_vault : Nil
          @vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(
            @data_dir / "secrets.vault", platform_keyring)
        end

        private def resolve_channel_credentials(config : ::Sebas::Platform::Config::Config) : Nil
          config.channels.email.try do |channel|
            channel.accounts.each do |account|
              resolve_account_credentials("email", account.id, account.credentials, account.credential_refs)
            end
          end
          config.channels.wecom.try do |channel|
            channel.accounts.each do |account|
              resolve_account_credentials("wecom", account.id, account.credentials, account.credential_refs)
            end
          end
          config.channels.lark.try do |channel|
            channel.accounts.each do |account|
              resolve_account_credentials("lark", account.id, account.credentials, account.credential_refs)
            end
          end
          # slack（M8.1-WP1 #235）：双 token 命名凭据集与 email/wecom/lark 同路——
          # credential_refs 在装配前解析进 credentials，适配器拿到的始终是真值。
          config.channels.slack.try do |channel|
            channel.accounts.each do |account|
              resolve_account_credentials("slack", account.id, account.credentials, account.credential_refs)
            end
          end
          # telegram（M10.2-WP6 #880）：凭据三形态后 bot_token 也走命名凭据集
          # ——credential_refs.bot_token 在装配前解析进 credentials（dual-read
          # 真值见 TelegramAccount#effective_bot_token）；旧 bot_token 直接字段
          # 与 deprecated token_ref 不经此处，兼容读路径不变。
          config.channels.telegram.try do |channel|
            channel.accounts.each do |account|
              resolve_account_credentials("telegram", account.id, account.credentials, account.credential_refs)
            end
          end
          # dingtalk（M10.3-WP4 #890）：client_id/client_secret 均只走 vault；
          # 装配前逐条解析验证（缺条目 fail-closed，启动失败不留半可用）。
          config.channels.dingtalk.try do |channel|
            channel.accounts.each do |account|
              resolve_dingtalk_credentials("dingtalk", account.id, account.credential_refs)
            end
          end
        end

        # DingtalkAccount 不设 credentials 字典（适配器运行期从 vault 取真值）：
        # 这里校验引用格式/归属并解析两键，确认 vault 条目存在且非空。
        private def resolve_dingtalk_credentials(channel_type : String, account_id : String,
                                                 refs : Hash(String, String)) : Nil
          refs.keys.sort!.each do |name|
            label = "channels.#{channel_type}.accounts[id=#{account_id}].credential_refs.#{name}"
            ::Sebas::Platform::Keys::CredentialRef.parse(refs[name])
              .check!(channel_type, account_id, label)
              .resolve(@vault)
          end
        end

        private def resolve_account_credentials(channel_type : String, account_id : String,
                                                credentials : Hash(String, String),
                                                refs : Hash(String, String)) : Nil
          ::Sebas::Platform::Keys::CredentialRef.merge!(credentials, refs, channel_type, account_id,
            "channels.#{channel_type}.accounts[id=#{account_id}]", @vault)
        end
      end
    end
  end
end
