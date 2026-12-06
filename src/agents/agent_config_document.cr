require "yaml"
require "file_utils"

# agent 配置文档的「最小结构化写」(#429 · tui-agent-view.md §4.3)。
#
# 为什么在 src/agents/ 而不是 src/platform/config/：配置写入核心（YAML AST
# 合并、staging、凭据事务）属 M4x-Setup-WP1（#557），尚未落地；本文件只服务
# agents.create / agents.update 两个管理面命令，范围限定在 `agents.<id>` 子树，
# 不碰顶层键、不碰 providers，避免与 #557 的正式写核心抢地盘。
#
# 已知取舍（随 #557 替换）：整文档 YAML::Any 往返会丢注释。这是临时实现的
# 明确代价，已登记在 #429 的 out-of-scope 说明里；键集合、值类型、相对路径
# 语义与注释无关，校验仍由 Config::Loader 在 reload 时兜底。
module Sebas
  module Agents
    # 读-改-写配置文档：写入走「同目录临时文件 + rename」，与
    # plugins/installer.cr、sessions/lifecycle 的原子发布同口径。
    class AgentConfigDocument
      class WriteError < ::Exception
      end

      getter path : Path

      def initialize(path : String | Path)
        @path = Path[path].expand
      end

      # 当前磁盘原文（回滚用）。文件不存在返回空串（写入时按空文档处理）。
      def raw : String
        File.exists?(@path) ? File.read(@path) : ""
      end

      # 读取 AST；空文件按空 Mapping 处理，非 Mapping 根显式报错（不静默重写）。
      def document : ::YAML::Any
        text = raw
        return ::YAML.parse("{}") if text.strip.empty?
        parsed = ::YAML.parse(text)
        unless parsed.as_h?
          raise WriteError.new("config root must be a YAML mapping (#{@path})")
        end
        parsed
      rescue ex : ::YAML::ParseException
        raise WriteError.new("config is not valid YAML (#{@path}): #{ex.message}")
      end

      # agents.<id> 的子树；create 为真时建出缺失的 agents / <id> 层。
      def agent_entry(doc : ::YAML::Any, id : String, create : Bool) : ::YAML::Any?
        agents = ensure_child(doc, "agents", create)
        return unless agents
        ensure_child(agents, id, create)
      end

      # 写入 AST：临时文件 + rename（同分区原子），保留文件其余键。
      def write(doc : ::YAML::Any) : Nil
        serialized = doc.to_yaml
        tmp = @path.parent / ".#{@path.basename}.tmp-#{::Random::Secure.hex(4)}"
        begin
          File.write(tmp, serialized)
          File.rename(tmp, @path)
        rescue ex
          File.delete(tmp) if File.exists?(tmp)
          raise WriteError.new("config write failed (#{@path}): #{ex.message}")
        end
      end

      # 回滚：整体覆盖回调用方保存的原文（reload 拒绝时用）。
      def restore(previous_raw : String) : Nil
        File.write(@path, previous_raw)
      end

      private def ensure_child(parent : ::YAML::Any, key : String, create : Bool) : ::YAML::Any?
        mapping = parent.as_h?
        raise WriteError.new("config node is not a mapping (#{@path})") unless mapping
        node = mapping[::YAML::Any.new(key)]?
        return node if node.try(&.as_h?)
        return unless create
        created = ::YAML.parse("{}")
        mapping[::YAML::Any.new(key)] = created
        created
      end
    end
  end
end
