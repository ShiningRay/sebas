# 凭据 keyring / 静态加密（design.md §10.2；M1-WP7 承载）
module Sebas
  module Platform
    module Keys
      # 平台 keyring 装配（与 `CLI::Gateway#platform_keyring` 同源）：Windows
      # Credential Manager，非 Windows 返回 nil → `EncryptedFileVault` 主密钥走
      # 0600 主密钥文件降级。
      #
      # 抽到本模块是为了让 setup（#557）与 gateway 取**同一个**主密钥来源：
      # 两边各写一份宏很容易漂移，一旦漂移，setup 写的密文 gateway 解不开。
      def self.platform_keyring
        {% if flag?(:windows) %}
          WinCredentialStore.new
        {% else %}
          nil
        {% end %}
      end
    end
  end
end
