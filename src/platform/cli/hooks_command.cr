require "./hooks_secret_command"

# `sebas hooks` 命令组（M12.2-WP1 #1026）：当前仅 `secret` 子命令组。
module Sebas
  module Platform
    module CLI
      module HooksCommand
        USAGE = <<-TEXT
          用法：
            sebas hooks secret <set|delete|rotate> <name>

          `sebas hooks secret` 管理 webhook per-hook vault secret（不依赖 gateway）；
          详细帮助：sebas hooks secret --help。
          TEXT
        CLI_HELP_LINE = "  sebas hooks secret <set|delete|rotate> <name>  Manage per-hook webhook secrets in vault"

        def self.run(args : Array(String), data_dir : Path,
                     vault : ::Sebas::Platform::Keys::Vault? = nil,
                     stdin : IO = STDIN, stdout : IO = STDOUT,
                     stderr : IO = STDERR) : Int32
          case args.first?
          when "secret"
            HooksSecretCommand.run(args[1..], data_dir, vault, stdin, stdout, stderr)
          when nil, "help", "--help", "-h"
            stdout.puts USAGE
            0
          else
            stderr.puts "未知 hooks 子命令：#{args.first?}"
            stderr.puts USAGE
            1
          end
        end
      end
    end
  end
end
