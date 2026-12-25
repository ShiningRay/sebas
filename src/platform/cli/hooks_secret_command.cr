require "../keys/hook_secret_store"

# `sebas hooks secret set|delete|rotate <name>`（M12.2-WP1 #1026，契约
# webhook-ingress-security.md §4.2）。只读写本机 data_dir/secrets.vault，
# 不依赖 gateway 运行；secret 只从标准输入读一行，不接受 argv 传入，
# 不回显到 stdout/stderr/日志，成功回执只含 hook 名与动作。
module Sebas
  module Platform
    module CLI
      module HooksSecretCommand
        USAGE = <<-TEXT
          用法：sebas hooks secret <set|delete|rotate> <name>

            set     从标准输入读一行 secret 新建（已存在则失败并提示使用 rotate）
            delete  删除 hook secret（幂等，不存在也成功）
            rotate  从标准输入读新值覆盖已有 secret（即时失效、无宽限窗）

          secret 不接受命令行参数；空或纯空白 stdin 拒绝；不打印 secret。
          vault 命名空间：hooks/<name>/secret（<name> 取 workflow trigger.source 原文）。
          TEXT

        ACTIONS              = ["set", "delete", "rotate"]
        UNKNOWN_ACTION_MSG   = "未知 hooks secret 子命令：%s"
        OPERATION_FAILED_MSG = "hook secret 操作失败：%s"
        ALREADY_EXISTS_MSG   = "hook secret already exists for '%s'; use rotate to replace"
        NOT_FOUND_MSG        = "hook secret not found for '%s'; use set to create first"
        EMPTY_SET_MSG        = "stdin secret is empty (refusing to store)"
        EMPTY_ROTATE_MSG     = "stdin secret is empty (refusing to rotate)"
        OK_SET_MSG           = "ok: hooks secret set %s"
        OK_ROTATE_MSG        = "ok: hooks secret rotate %s"
        OK_DELETE_MSG        = "ok: hooks secret delete %s"

        def self.run(args : Array(String), data_dir : Path,
                     vault : ::Sebas::Platform::Keys::Vault? = nil,
                     stdin : IO = STDIN, stdout : IO = STDOUT,
                     stderr : IO = STDERR) : Int32
          args = args[1..] if args.first? == "secret"
          action = args.first?
          case action
          when nil, "help", "--help", "-h"
            stdout.puts USAGE
            return 0
          end
          unless ACTIONS.includes?(action)
            stderr.puts UNKNOWN_ACTION_MSG % action
            stderr.puts USAGE
            return 1
          end
          if args.size != 2
            stderr.puts USAGE
            return 1
          end
          name = args[1]
          begin
            ::Sebas::Platform::Keys::HookSecretStore.validate_name!(name)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts ex.message
            return 1
          end
          store =
            begin
              ::Sebas::Platform::Keys::HookSecretStore.new(vault || open_vault(data_dir))
            rescue ex : ::Sebas::Platform::Keys::VaultError
              stderr.puts "vault 打不开：#{ex.message}"
              return 1
            end
          begin
            case action
            when "set"    then run_set(store, name, stdin, stdout, stderr)
            when "delete" then run_delete(store, name, stdout, stderr)
            else               run_rotate(store, name, stdin, stdout, stderr)
            end
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts OPERATION_FAILED_MSG % ex.message
            1
          end
        end

        # 可测/可复用入口：secret 由调用方给出（CLI 走 stdin）；空或纯空白拒绝。
        def self.store_secret(store : ::Sebas::Platform::Keys::HookSecretStore,
                              name : String, secret : String?,
                              stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
          begin
            ::Sebas::Platform::Keys::HookSecretStore.validate_name!(name)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts ex.message
            return 1
          end
          if store.exists?(name)
            stderr.puts ALREADY_EXISTS_MSG % name
            return 1
          end
          value = normalized_secret(secret)
          if value.nil?
            stderr.puts EMPTY_SET_MSG
            return 1
          end
          store.set(name, value)
          stdout.puts OK_SET_MSG % name
          0
        end

        def self.rotate_secret(store : ::Sebas::Platform::Keys::HookSecretStore,
                               name : String, secret : String?,
                               stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
          begin
            ::Sebas::Platform::Keys::HookSecretStore.validate_name!(name)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts ex.message
            return 1
          end
          unless store.exists?(name)
            stderr.puts NOT_FOUND_MSG % name
            return 1
          end
          value = normalized_secret(secret)
          if value.nil?
            stderr.puts EMPTY_ROTATE_MSG
            return 1
          end
          store.rotate(name, value)
          stdout.puts OK_ROTATE_MSG % name
          0
        end

        def self.delete_secret(store : ::Sebas::Platform::Keys::HookSecretStore,
                               name : String, stdout : IO = STDOUT,
                               stderr : IO = STDERR) : Int32
          begin
            ::Sebas::Platform::Keys::HookSecretStore.validate_name!(name)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts ex.message
            return 1
          end
          store.delete(name)
          stdout.puts OK_DELETE_MSG % name
          0
        end

        private def self.run_set(store, name : String, stdin : IO, stdout : IO, stderr : IO) : Int32
          # set 已存在时先拒绝（不读 stdin、不覆盖）；再读一行新建。
          begin
            ::Sebas::Platform::Keys::HookSecretStore.validate_name!(name)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts ex.message
            return 1
          end
          if store.exists?(name)
            stderr.puts ALREADY_EXISTS_MSG % name
            return 1
          end
          store_secret(store, name, stdin.gets(chomp: true), stdout, stderr)
        end

        private def self.run_rotate(store, name : String, stdin : IO, stdout : IO, stderr : IO) : Int32
          begin
            ::Sebas::Platform::Keys::HookSecretStore.validate_name!(name)
          rescue ex : ::Sebas::Platform::Keys::VaultError
            stderr.puts ex.message
            return 1
          end
          unless store.exists?(name)
            stderr.puts NOT_FOUND_MSG % name
            return 1
          end
          rotate_secret(store, name, stdin.gets(chomp: true), stdout, stderr)
        end

        private def self.run_delete(store, name : String, stdout : IO, stderr : IO) : Int32
          delete_secret(store, name, stdout, stderr)
        end

        private def self.normalized_secret(secret : String?) : String?
          return unless secret
          value = secret.strip
          value.empty? ? nil : value
        end

        private def self.open_vault(data_dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
          ::Sebas::Platform::Keys::EncryptedFileVault.open(
            data_dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring)
        end
      end
    end
  end
end
