require "file_utils"
require "yaml"
require "digest/sha256"
require "./agents"

# 模板库（M10.5-WP2 #917，契约 agent-template-semantics.md §4.2）：
# 根 `<data_dir>/templates/`，与 agents/、skills/ 同构；根不存在视为空库不报错。
# 模板条目 = 子目录 + SOUL.md；`template.yml` 承载治理字段（template_version /
# description / deprecated），字段缺省容错、文件缺失整目录按缺省处理。
# 克隆基底双源解析单点：模板库优先，agents_root 现有目录回退（「以现有 agent
# 为原型」保留）；`clone_from_template`、`AgentAdmin` 与 `templates.clone` 共用。
module Sebas
  module Agents
    class TemplateLibrary
      record Entry, id : String, template_version : String, description : String,
        deprecated : Bool
      record Resolved, dir : Path, source : String

      getter root : Path
      getter agents_root : Path

      def initialize(templates_root : Path, @agents_root : Path)
        @root = templates_root
      end

      # 模板库 id 清单：子目录含 SOUL.md 即模板条目（与 agents_root 同构）。
      def ids : Array(String)
        return [] of String unless Dir.exists?(@root)
        ids = Dir.children(@root).select do |entry|
          dir_path = @root / entry
          File.directory?(dir_path) && File.exists?(dir_path / "SOUL.md")
        end
        ids.sort
      end

      # 治理字段视图（templates.list 回执）：按 id 排序，缺省字段容错。
      def entries : Array(Entry)
        ids.map do |id|
          meta = parse_meta(@root / id)
          Entry.new(id, meta[:version], meta[:description], meta[:deprecated])
        end
      end

      # 克隆基底双源解析：模板库优先，agents_root 现有目录回退；两处皆无返回 nil。
      def resolve(template_id : String) : Resolved?
        library_dir = @root / template_id
        return Resolved.new(library_dir, "library") if template_dir?(library_dir)
        directory_dir = @agents_root / template_id
        return Resolved.new(directory_dir, "directory") if template_dir?(directory_dir)
        nil
      end

      private def template_dir?(dir : Path) : Bool
        Dir.exists?(dir) && File.exists?(dir / "SOUL.md")
      end

      # 目录内容指纹（M10.5-WP3 #918 审计）：相对路径排序后拼接内容做 sha256——
      # 同一模板两处副本可判同源，账本载荷可追溯模板版本。
      def dir_sha256(dir : Path) : String
        files = [] of Path
        collect_files(dir, files)
        digest = Digest::SHA256.new
        files.sort_by! { |file| file.relative_to(dir).to_s.gsub("\\", "/") }.each do |file|
          digest.update(file.relative_to(dir).to_s.gsub("\\", "/"))
          digest.update(File.read(file))
        end
        digest.final.hexstring
      end

      private def collect_files(dir : Path, out_files : Array(Path)) : Nil
        Dir.children(dir).each do |entry|
          path = dir / entry
          File.directory?(path) ? collect_files(path, out_files) : (out_files << path)
        end
      end

      # template.yml 容错解析：缺省 version v0、无描述、非 deprecated。
      private def parse_meta(dir : Path) : {version: String, description: String, deprecated: Bool}
        version = "v0"
        description = ""
        deprecated = false
        meta_path = dir / "template.yml"
        if File.exists?(meta_path)
          begin
            doc = YAML.parse(File.read(meta_path))
            version = doc["template_version"]?.try(&.as_s?) || version
            description = doc["description"]?.try(&.as_s?) || description
            deprecated = doc["deprecated"]?.try(&.as_bool?) || deprecated
          rescue ex : YAML::ParseException
            Log.warn { "template.yml unparsable: #{meta_path} (#{ex.message}); defaults apply" }
          end
        end
        {version: version, description: description, deprecated: deprecated}
      end
    end
  end
end
