require "../keys/vault"

module Sebas
  module Platform
    module CLI
      # `sebas mcp token`（M8.3-WP5 配套）：把 gateway `/mcp` 的 Bearer token 写进
      # vault。契约 §6 只规定 `token_ref`（`<channel_type>/<account_id>/<name>`），
      # 没规定怎么写入；缺了写入手段，`mcp.server` 配好了也起不来。
      #
      # 口径：
      # - token 只从标准输入读一行，命令行参数会留在 shell 历史里，不收；
      # - set/delete/status 都不回显秘密，status 只报 present/absent；
      # - vault 与 gateway 同一把钥匙（平台钥匙串；测试可注入）。
      module McpTokenCommand
        USAGE = <<-TEXT
          用法：sebas mcp token <set|delete|status> <channel_type>/<account_id>/<name>

            set     从标准输入读一行 token 写入 vault（不回显，仅限本机）
            delete  删除 vault 条目（幂等）
            status  只报 present/absent，不打印 token

          `token_ref` 与 `mcp.server.auth.token_ref` 同形，例如：
            sebas mcp token set mcp/server/token < token.txt
          TEXT

        def self.run(args : Array(String), data_dir : Path,
                     vault : ::Sebas::Platform::Keys::EncryptedFileVault? = nil) : Int32
          sub = args.first? || "help"
          case sub
          when "help", "--help", "-h"
            puts USAGE
            0
          when "set", "delete", "status"
            parts = split_ref(args[1]?)
            unless parts
              STDERR.puts "ref 形态应为 <channel_type>/<account_id>/<name>"
              return 1
            end
            store =
              begin
                vault || open_vault(data_dir)
              rescue ex : ::Sebas::Platform::Keys::VaultError
                STDERR.puts "vault 打不开：#{ex.message}"
                return 1
              end
            begin
              case sub
              when "set"    then run_set(store, parts)
              when "delete" then delete_token(store, parts)
              else               status_token(store, parts)
              end
            rescue ex : ::Sebas::Platform::Keys::VaultError
              STDERR.puts "vault 写入失败：#{ex.message}"
              1
            end
          else
            STDERR.puts USAGE
            1
          end
        end

        # 三段均非空才算合法 ref；多段名（含 `/`）按第三段整体保留。
        def self.split_ref(ref : String?) : {String, String, String}?
          return if ref.nil?
          parts = ref.split('/', 3)
          return unless parts.size == 3
          return if parts.any?(&.empty?)
          {parts[0], parts[1], parts[2]}
        end

        private def self.open_vault(data_dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
          ::Sebas::Platform::Keys::EncryptedFileVault.open(
            data_dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring)
        end

        private def self.run_set(store, parts : {String, String, String}) : Int32
          token = STDIN.gets(chomp: true)
          store_token(store, parts, token)
        end

        # 可测入口：token 由调用方给（CLI 走 STDIN）；空秘密一律拒写。
        def self.store_token(store, parts : {String, String, String}, token : String?) : Int32
          channel, account, name = parts
          if token.nil? || token.strip.empty?
            STDERR.puts "标准输入没有 token（拒绝写入空秘密）"
            return 1
          end
          store.set(channel, account, name, token.strip)
          puts "ok: token stored at #{channel}/#{account}/#{name}"
          0
        end

        def self.delete_token(store, parts : {String, String, String}) : Int32
          channel, account, name = parts
          store.delete(channel, account, name)
          puts "ok: deleted #{channel}/#{account}/#{name}"
          0
        end

        def self.status_token(store, parts : {String, String, String}) : Int32
          channel, account, name = parts
          if store.get(channel, account, name)
            puts "present: #{channel}/#{account}/#{name}"
            0
          else
            puts "absent: #{channel}/#{account}/#{name}"
            1
          end
        end
      end
    end
  end
end
