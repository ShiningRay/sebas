module Sebas
  module Orchestration
    module Approvals
      # 命令级 hardline 前置判定（M8.4-WP1，契约 §5/§6）：只做归一化与规则，
      # 不启动进程、不触碰 Approvals::Center 规则链。任何解析失败 fail-closed。
      module CommandRules
        record Verdict, allowed : Bool, reason : String do
          def denied? : Bool
            !allowed
          end
        end

        # rm 的递归/强制短选项与长选项等价表。
        SHORT_FLAGS  = {"r" => "recursive", "R" => "recursive", "f" => "force"}
        LONG_FLAGS   = {"--recursive" => "recursive", "--force" => "force"}
        DENY_TARGETS = ["/", ".", "..", "~", "/*", "*"]

        # argv 形态：command 与参数已分离，直接判定。
        def self.evaluate(argv : Array(String)) : Verdict
          return Verdict.new(false, "空命令") if argv.empty? || argv[0].empty?
          return Verdict.new(true, "非 rm 命令") unless argv[0] == "rm"

          flags, targets, error = parse_args(argv[1..])
          return Verdict.new(false, error) if error
          return Verdict.new(true, "rm 无目标") if targets.empty?

          recursive = flags.includes?("recursive")
          force = flags.includes?("force")
          dangerous = targets.any? { |target| DENY_TARGETS.includes?(target) }
          if recursive && force && dangerous
            Verdict.new(false, "hardline：rm -r -f 作用于危险目标 #{targets.join(" ")}")
          elsif recursive && targets.any? { |target| target == "/" }
            Verdict.new(false, "hardline：递归删除根目录")
          else
            Verdict.new(true, "rm 目标受限但允许：#{targets.join(" ")}")
          end
        end

        # shell 形态：先做最小引号解析；不闭合、尾随转义、空 token 一律拒绝。
        def self.evaluate_shell(text : String) : Verdict
          tokens = begin
            tokenize(text)
          rescue ex : ArgumentError
            return Verdict.new(false, "shell 解析失败：#{ex.message}")
          end
          return Verdict.new(false, "空 token 序列") if tokens.empty?

          evaluate(tokens)
        end

        # 返回 {规范化 flag 集, 目标列表, 错误}；未知选项与短选项合并一并归一。
        private def self.parse_args(args : Array(String)) : {Set(String), Array(String), String?}
          flags = Set(String).new
          targets = [] of String
          args.each do |arg|
            if arg == "--"
              next
            elsif arg.starts_with?("--")
              mapped = LONG_FLAGS[arg]?
              return {flags, targets, "未知长选项：#{arg}"} if mapped.nil?

              flags << mapped
            elsif arg.starts_with?("-") && arg.size > 1
              arg[1..].each_char do |char|
                mapped = SHORT_FLAGS[char.to_s]?
                return {flags, targets, "未知短选项：-#{char}"} if mapped.nil?

                flags << mapped
              end
            else
              targets << arg
            end
          end
          {flags, targets, nil}
        end

        def self.tokenize(text : String) : Array(String)
          tokens = [] of String
          current = String::Builder.new
          quote : Char? = nil
          in_token = false
          index = 0
          while index < text.size
            char = text[index]
            if quote
              if char == quote
                quote = nil
              else
                current << char
              end
              in_token = true
            else
              case char
              when '\'', '"'
                quote = char
                in_token = true
              when '\\'
                index += 1
                raise ArgumentError.new("尾随转义") if index >= text.size

                current << text[index]
                in_token = true
              when ' ', '\t'
                if in_token
                  tokens << current.to_s
                  current = String::Builder.new
                  in_token = false
                end
              else
                current << char
                in_token = true
              end
            end
            index += 1
          end
          raise ArgumentError.new("引号未闭合") if quote

          tokens << current.to_s if in_token
          tokens
        end
      end
    end
  end
end
