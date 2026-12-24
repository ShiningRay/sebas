require "file_utils"
require "digest/sha256"
require "./agents"
require "../platform/config/agent_manifest_parser"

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

      # 模板库 id 清单：只返回解析通过的模板条目，保持排序。
      def ids : Array(String)
        scan_entries(emit_warnings: false).map(&.id)
      end

      # 治理字段视图（templates.list 回执）：按 id 排序；缺省字段容错，
      # 非法条目剔除并记 warn（#939，契约 agent-manifest-format.md §4.5）。
      def entries : Array(Entry)
        scan_entries(emit_warnings: true)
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
        files.sort_by!(&.relative_to(dir).to_s.gsub("\\", "/")).each do |file|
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

      private def scan_entries(emit_warnings : Bool) : Array(Entry)
        return [] of Entry unless Dir.exists?(@root)
        entries = [] of Entry
        Dir.children(@root).sort.each do |id|
          dir = @root / id
          next unless template_dir?(dir)
          if entry = parse_entry(dir, id, emit_warnings)
            entries << entry
          end
        end
        entries
      end

      # template.yml 折回 AMF（模板容错档）：缺省治理字段 v0 / 空串 / false；
      # 文件缺失整目录按缺省处理，非法条目返回 nil 并由 entries 记一条 warn。
      private def parse_entry(dir : Path, id : String, emit_warnings : Bool) : Entry?
        meta_path = dir / "template.yml"
        return Entry.new(id, "v0", "", false) unless File.exists?(meta_path)
        manifest = Platform::Config::AgentManifestParser.parse(
          File.read(meta_path),
          source: meta_path.to_s,
          filename_id: id,
          strictness: Platform::Config::AgentManifest::Strictness::Template,
        )
        if manifest.persona.default?
          Entry.new(
            id,
            manifest.template_version || "v0",
            manifest.description || "",
            manifest.deprecated || false,
          )
        else
          warn_invalid(meta_path, "persona must be defined in SOUL.md", emit_warnings)
          nil
        end
      rescue ex : Platform::Config::AgentManifestError
        warn_invalid(dir / "template.yml", ex.errors.join("; "), emit_warnings)
        nil
      end

      private def warn_invalid(meta_path : Path, reason : String, emit : Bool) : Nil
        return unless emit
        Log.warn { "template.yml invalid: #{meta_path} (#{reason}); entry skipped" }
      end
    end
  end
end
