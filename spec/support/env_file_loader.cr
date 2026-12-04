# 仅供 spec 侧使用的 .env 加载器（#86 的最小方案）。
#
# 为什么不做全局自动加载：`crystal spec` 只把各 `*_spec.cr` 的 require 合成一份源码
# （`compiler/crystal/command/spec.cr`），**不会**自动 require `spec/spec_helper.cr`，
# 所以「放一个 helper 就全局生效」在这里不成立。需要真实凭据的 spec 显式 require 本文件
# 并在顶层调用 `SpecEnv.load_test`。
#
# 语义（三条都必须成立）：
# 1. 进程里已有的同名环境变量优先——命令行 `$env:SEBAS_LIVE_TOKEN=...` 永远压过文件；
# 2. `CI` 存在时整个跳过——避免有人误把 token 提交成 .env.test 后 CI 真去连 provider；
# 3. 只解析、不打印值：返回的是「装进去的键名」。
module SpecEnv
  ENV_FILE = ".env.test"

  # 把 `<root>/.env.test` 里的键值灌进 ENV（不覆盖已有变量）。
  # 返回实际写入的键名数组，便于断言与排查（不含值）。
  def self.load_test(root : String = Dir.current) : Array(String)
    return [] of String if ENV.has_key?("CI")

    path = File.join(root, ENV_FILE)
    return [] of String unless File.file?(path)

    loaded = [] of String
    File.each_line(path) do |line|
      entry = parse_line(line)
      next if entry.nil?

      key, value = entry
      next if ENV.has_key?(key)

      ENV[key] = value
      loaded << key
    end
    loaded
  end

  # 解析一行；注释、空行、非法键名返回 nil。
  # 支持 `KEY=VALUE`、`export KEY=VALUE`、值两侧单/双引号。
  def self.parse_line(line : String) : Tuple(String, String)?
    text = line.strip
    return if text.empty?
    return if text.starts_with?('#')

    text = text.lchop("export").lstrip if text.starts_with?("export ")

    key, separator, value = text.partition('=')
    return if separator.empty?

    key = key.strip
    return if key.empty?
    return unless key.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)

    {key, unquote(value.strip)}
  end

  private def self.unquote(value : String) : String
    return value if value.size < 2

    if (value.starts_with?('"') && value.ends_with?('"')) ||
       (value.starts_with?('\'') && value.ends_with?('\''))
      value[1..-2]
    else
      value
    end
  end
end
