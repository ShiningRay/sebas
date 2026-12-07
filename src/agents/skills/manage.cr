require "json"
require "digest"
require "file_utils"
require "log"
require "./skills"
require "../../log"

# 技能库写侧（M7.4-WP2，#445；契约 skill-sedimentation.md §5、§9）。
#
# 职责边界：本类只做「以受控方式改动 `<SEBAS_HOME>/skills/`」，不判定谁有权
# 调用——那是工具面（`src/tools/skills_tools.cr`）与审批链的事。这样拆开是因为
# 校验逻辑必须能被 spec 直接喂敌意输入，而审批/工具上下文的噪声会掩盖它。
#
# 三条硬约束（契约 §5）：
# 1. **路径**：技能名走 `Skills.name_error` 同一判据；技能目录与 `references/`
#    文件解析后必须仍在库根 realpath 内——拒路径穿越、绝对路径逃逸与 symlink 逃逸。
# 2. **原子**：一批操作先全量校验再落盘；任一落盘失败按逆序回滚已落的步骤，
#    回滚不了的显式报「残留」，不谎称干净。
# 3. **可审计**：每次成功提交追加一条 ledger 记录（`.ledger.jsonl`），带操作者、
#    动作、目标与前后摘要。ledger 是旁路证据，写失败只 WARN，不回滚业务写入
#    （回滚正文去保住日志是本末倒置）。
#
# 不做的事：不执行 `scripts/`、不下载安装远端技能、不改 artifact 之外的元数据
# （usage/pin/stale 归 WP4 #444）。
module Sebas
  module Agents
    module Skills
      # 单次管理动作。`content` 的含义按 `op` 解释（见 Manager#apply_one）。
      record Op, op : String, name : String, body : String? = nil,
        description : String? = nil, role : String? = nil,
        path : String? = nil, content : String? = nil, force : Bool = false

      record OpResult, op : String, name : String, detail : String

      class ManageError < ::Exception
      end

      class Manager
        Log = Sebas::Log.for("agents.skills")

        # references/ 下单文件上限：知识附件比 SKILL.md 放宽，但仍必须有界
        # （内容会被 read_file 读进上下文）。
        MAX_REFERENCE_BYTES = 256 * 1024
        # 归档目录：`archive` 只移动不删除；恢复必须校验目标不存在（契约 §9）。
        ARCHIVE_DIR = ".archive"
        LEDGER_FILE = ".ledger.jsonl"

        # 明显凭据外传模式（契约 §5「扫描明显注入/凭据外传」）。这是**粗筛**：
        # 宁可漏报也不要把正常文档误判——真正的审批在工具面，不指望正则兜底。
        CREDENTIAL_PATTERNS = {
          /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
          /\bAKIA[0-9A-Z]{16}\b/,
          /\bgh[pousr]_[A-Za-z0-9]{20,}\b/,
          /\bsk-[A-Za-z0-9]{20,}\b/,
          /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/,
        }

        getter root : Path

        def initialize(root : String | Path)
          @root = Path[root]
        end

        # ── 读取面 ──────────────────────────────────────────────────────

        # 紧凑索引（契约 §5：只给名称/描述/角色/路径，不给正文）。
        def index : Array(IndexEntry)
          skills, _errors = Skills.load_dir(@root)
          skills.map { |skill| IndexEntry.new(skill.name, skill.description, skill.role, skill.path, skill.locked) }
        end

        record IndexEntry, name : String, description : String, role : String?, path : String, locked : Bool

        # 按名称取正文；`file` 非空时读该技能目录下 `references/` 的指定文件。
        # 两条路径都过同一套逃逸校验——读侧同样不能穿越。
        def view(name : String, file : String? = nil) : String
          dir = skill_dir(name)
          raise ManageError.new("skill '#{name}' does not exist") unless Dir.exists?(dir)
          if file
            target = reference_path(dir, file)
            raise ManageError.new("reference '#{file}' does not exist") unless File.file?(target)
            raise ManageError.new("reference '#{file}' is too large") if File.size(target) > MAX_REFERENCE_BYTES
            return File.read(target)
          end
          skill_file = dir / "SKILL.md"
          raise ManageError.new("skill '#{name}' has no SKILL.md") unless File.file?(skill_file)
          File.read(skill_file)
        end

        # ── 写入面 ──────────────────────────────────────────────────────

        # 原子提交一批操作。全量前置校验 → 逐条落盘 → 失败逆序回滚。
        # 返回已成功的操作明细；抛 ManageError 表示整批未生效（回滚成功）
        # 或回滚残留（错误消息里显式列出残留项）。
        def commit(ops : Array(Op), actor : String) : Array(OpResult)
          # 预校验失败同样要留审计：用户看到「操作被拒」后，需要能查到
          # 「谁在什么时候试过什么」——没有这条，被拒的批量在链路上就是空白。
          ops = begin
            validate_batch(ops)
          rescue ex : ManageError
            ledger(actor, "rejected", ops.map(&.name), ex.message || "rejected")
            raise ex
          end
          applied = [] of {String, String, Proc(Nil)}
          results = [] of OpResult

          begin
            ops.each do |op|
              label, detail, undo = apply_one(op)
              applied << {label, detail, undo}
              results << OpResult.new(op.op, op.name, detail)
            end
          rescue ex : ::Exception
            residue = rollback(applied)
            ledger(actor, "rollback", ops.map(&.name), "failed: #{ex.message}; residues: #{residue.size}")
            if residue.empty?
              raise ManageError.new("batch aborted and rolled back: #{ex.message}")
            else
              raise ManageError.new("batch aborted; rolled back except #{residue.join(", ")}: #{ex.message}")
            end
          end

          ledger(actor, ops.map(&.op).join("+"), ops.map(&.name), "ok (#{ops.size} op(s))")
          results
        end

        # 批量级校验 = 逐条校验 + **批内自洽性**。
        #
        # 逐条校验只能看见「落盘前」的库状态，看不见同批更早的操作：一批里
        # `create a` 再 `create a` 时，第二条在逐条视角下仍看到空库，会一路走到
        # 落盘阶段才炸——那时第一条已经写完，得靠回滚兜。批内预检把这类冲突
        # 提前到「一条都没落盘」的阶段，回滚就只有防守意义，不再承担常规路径。
        private def validate_batch(ops : Array(Op)) : Array(Op)
          ops = ops.map { |op| validate(op) }

          seen = Set(String).new
          ops.each do |op|
            if op.op == "create"
              unless seen.add?(op.name)
                raise ManageError.new("batch creates skill '#{op.name}' more than once")
              end
            end
          end

          # 批内「先 create 后 patch/archive 同一条」是自相矛盾的：第二条要么
          # 依赖第一条的产物（可接受，按顺序执行）要么写错名字。这里只拦
          # 「同一批里 create 后又 archive 同一条」这种明显的自我抵消。
          created = ops.select { |op| op.op == "create" }.map(&.name).to_set
          ops.each_with_index do |op, index|
            next unless op.op == "archive" && created.includes?(op.name)
            next if ops[0...index].any? { |prev| prev.op == "create" && prev.name == op.name }
            raise ManageError.new("batch archives '#{op.name}' before creating it")
          end
          ops
        end

        # ── 前置校验（全部在落盘前完成，保证「要么全做要么全不做」）────────

        private def validate(op : Op) : Op
          validate_op(op)
          op
        end

        # 按 op 分派到各自的校验组：单一 case 承担五种动作会把圈复杂度顶到
        # 阈值以上（ameba 14/12），拆成小方法后每条路径都能单独读。
        private def validate_op(op : Op) : Nil
          case op.op
          when "create"      then validate_create(op)
          when "patch"       then validate_patch(op)
          when "write_file"  then validate_write_file(op)
          when "remove_file" then validate_remove_file(op)
          when "archive"     then validate_archive(op)
          else
            raise ManageError.new("unknown op '#{op.op}' (create/patch/write_file/remove_file/archive)")
          end
        end

        private def validate_create(op : Op) : Nil
          require_absent(op)
          ensure_name(op.name)
          ensure_body(op)
          ensure_safe_content(op.body)
          ensure_description(op)
        end

        private def validate_patch(op : Op) : Nil
          require_exists(op)
          ensure_unlocked(op.name)
          ensure_body(op)
          ensure_safe_content(op.body)
          ensure_description(op) if op.description
        end

        private def validate_write_file(op : Op) : Nil
          require_exists(op)
          ensure_unlocked(op.name)
          path = op.path || raise ManageError.new("write_file requires path")
          # 解析层校验在这里先做一次（抛错即整批不落盘），落盘时再算一次。
          reference_path(skill_dir(op.name), path)
          content = op.content || raise ManageError.new("write_file requires content")
          ensure_reference_size(content)
          ensure_safe_content(content)
        end

        private def validate_remove_file(op : Op) : Nil
          require_exists(op)
          ensure_unlocked(op.name)
          path = op.path || raise ManageError.new("remove_file requires path")
          target = reference_path(skill_dir(op.name), path)
          raise ManageError.new("reference '#{path}' does not exist") unless File.file?(target)
        end

        private def validate_archive(op : Op) : Nil
          require_exists(op)
          ensure_unlocked(op.name)
          dest = @root / ARCHIVE_DIR / op.name
          raise ManageError.new("archive target '#{op.name}' already exists") if Dir.exists?(dest) || File.exists?(dest)
        end

        private def ensure_reference_size(content : String) : Nil
          return if content.bytesize <= MAX_REFERENCE_BYTES
          raise ManageError.new("reference too large (#{content.bytesize} > #{MAX_REFERENCE_BYTES} bytes)")
        end

        private def ensure_name(name : String) : Nil
          if error = Skills.name_error(name)
            raise ManageError.new("invalid skill name: #{error}")
          end
        end

        private def ensure_description(op : Op) : Nil
          description = op.description
          if description.nil? || description.strip.empty?
            raise ManageError.new("#{op.op} requires a non-empty description")
          end
        end

        private def ensure_body(op : Op) : Nil
          body = op.body
          raise ManageError.new("#{op.op} requires a non-empty body") if body.nil? || body.strip.empty?
          if body.bytesize > Skills::MAX_SKILL_BYTES
            raise ManageError.new("body too large (#{body.bytesize} > #{Skills::MAX_SKILL_BYTES} bytes)")
          end
        end

        # 凭据外传粗筛（契约 §5）。命中即拒，不落盘——技能正文会进 system prompt，
        # 让它带着密钥进去等于把密钥写进每一次请求。
        private def ensure_safe_content(content : String?) : Nil
          return if content.nil?
          CREDENTIAL_PATTERNS.each do |pattern|
            if content.matches?(pattern)
              raise ManageError.new("content rejected: looks like it contains a credential or private key")
            end
          end
        end

        private def require_absent(op : Op) : Nil
          ensure_name(op.name)
          dir = @root / op.name
          # 契约 §4.1「同名技能拒绝覆盖」：创建已存在的名称必须显式报错。
          raise ManageError.new("skill '#{op.name}' already exists") if Dir.exists?(dir) || File.exists?(dir)
        end

        private def require_exists(op : Op) : Nil
          ensure_name(op.name)
          dir = @root / op.name
          raise ManageError.new("skill '#{op.name}' does not exist") unless Dir.exists?(dir)
        end

        # lock（契约 §9）：锁定的技能对所有 Agent 写路径生效——包括 archive。
        private def ensure_unlocked(name : String) : Nil
          skill_file = @root / name / "SKILL.md"
          return unless File.file?(skill_file)
          parsed = Skills.parse(skill_file)
          return unless parsed.is_a?(Skill)
          raise ManageError.new("skill '#{name}' is locked (frontmatter lock: true)") if parsed.locked
        end

        # ── 落盘与回滚 ──────────────────────────────────────────────────

        private def apply_one(op : Op) : Tuple(String, String, Proc(Nil))
          case op.op
          when "create"      then create_skill(op)
          when "patch"       then patch_skill(op)
          when "write_file"  then write_reference(op)
          when "remove_file" then remove_reference(op)
          when "archive"     then archive_skill(op)
          else                    raise ManageError.new("unknown op '#{op.op}'")
          end
        end

        private def create_skill(op : Op) : Tuple(String, String, Proc(Nil))
          dir = skill_dir(op.name)
          Dir.mkdir_p(dir)
          path = dir / "SKILL.md"
          File.write(path, render_skill(op, nil))
          verify_parse!(path, op.name)
          {"create", "#{op.name}/SKILL.md", -> { FileUtils.rm_rf(dir) }}
        end

        private def patch_skill(op : Op) : Tuple(String, String, Proc(Nil))
          dir = skill_dir(op.name)
          path = dir / "SKILL.md"
          previous = File.read(path)
          # patch 保留未提及的 frontmatter 字段（role/lock 不因改正文而丢失）
          parsed = Skills.parse(path)
          current = parsed.is_a?(Skill) ? parsed : nil
          File.write(path, render_skill(op, current))
          verify_parse!(path, op.name)
          {"patch", "#{op.name}/SKILL.md", -> { File.write(path, previous) }}
        end

        private def write_reference(op : Op) : Tuple(String, String, Proc(Nil))
          dir = skill_dir(op.name)
          # 预校验已保证 path/content 非 nil；这里用显式 raise 而不是 not_nil!，
          # 好在将来某条路径绕过预校验时给出可读错误而不是 panic。
          relative = op.path || raise ManageError.new("write_file requires path")
          content = op.content || raise ManageError.new("write_file requires content")
          target = reference_path(dir, relative)
          Dir.mkdir_p(target.parent)
          existed = File.file?(target)
          previous = existed ? File.read(target) : nil
          File.write(target, content)
          undo = -> do
            if previous
              File.write(target, previous)
            elsif File.file?(target)
              File.delete(target)
            end
          end
          {"write_file", "#{op.name}/#{op.path}", undo}
        end

        private def remove_reference(op : Op) : Tuple(String, String, Proc(Nil))
          dir = skill_dir(op.name)
          relative = op.path || raise ManageError.new("remove_file requires path")
          target = reference_path(dir, relative)
          previous = File.read(target)
          File.delete(target)
          {"remove_file", "#{op.name}/#{op.path}", -> { File.write(target, previous) }}
        end

        private def archive_skill(op : Op) : Tuple(String, String, Proc(Nil))
          source = skill_dir(op.name)
          dest = @root / ARCHIVE_DIR / op.name
          Dir.mkdir_p(dest.parent)
          FileUtils.mv(source.to_s, dest.to_s)
          {"archive", "#{ARCHIVE_DIR}/#{op.name}", -> { FileUtils.mv(dest.to_s, source.to_s) }}
        end

        # 逆序回滚；返回回滚不掉的条目（显式上报，不静默）。
        private def rollback(applied : Array({String, String, Proc(Nil)})) : Array(String)
          residue = [] of String
          applied.reverse_each do |(label, detail, undo)|
            undo.call
          rescue ex : ::Exception
            Log.error(exception: ex) { "skills rollback failed (#{label} #{detail})" }
            residue << "#{label}:#{detail}"
          end
          residue
        end

        # 落盘后立刻回读校验：写入的正文必须能被 loader 解析通过，否则回滚。
        # 这是「写进去的东西一定是合法技能」的最后一道闸——手写 YAML 拼错在
        # 预校验阶段发现不了（预校验只看字段是否为空）。
        private def verify_parse!(path : Path, expected_name : String) : Nil
          parsed = Skills.parse(path, expected_name: expected_name)
          return if parsed.is_a?(Skill)
          message = parsed.is_a?(SkillError) ? parsed.message : "unreadable"
          raise ManageError.new("written SKILL.md is invalid: #{message}")
        end

        private def render_skill(op : Op, current : Skill?) : String
          description = op.description || current.try(&.description) || ""
          body = op.body || current.try(&.instructions) || ""
          role = op.role || current.try(&.role)
          locked = current.try(&.locked) || false
          String.build do |io|
            io << "---\n"
            io << "name: " << yaml_scalar(op.name) << "\n"
            io << "description: " << yaml_scalar(description) << "\n"
            io << "role: " << yaml_scalar(role) << "\n" if role
            io << "lock: true\n" if locked
            io << "---\n\n"
            io << body.strip << "\n"
          end
        end

        # 最小 YAML 标量转义：正文里的引号/冒号不该破坏 frontmatter。
        private def yaml_scalar(value : String) : String
          JSON::Any.new(value).to_json # JSON 字符串是合法 YAML 双引号标量
        end

        # ── 路径 ────────────────────────────────────────────────────────

        # 技能目录：名称已过 name_error（不含分隔符/上跳），再解析层复核一次。
        private def skill_dir(name : String) : Path
          ensure_name(name)
          dir = @root / name
          assert_within_root(dir)
          dir
        end

        # `references/` 下的目标文件：必须相对、不带 `..`、只允许 references/ 前缀，
        # 且解析后（含父目录 realpath）仍在技能目录内。
        private def reference_path(dir : Path, relative : String) : Path
          raise ManageError.new("reference path must be relative") if relative.starts_with?("/") || relative.starts_with?("\\")
          raise ManageError.new("reference path must not contain '..'") if relative.split(%r{[/\\]}).includes?("..")
          raise ManageError.new("reference path must be a Windows drive path") if relative =~ /^[a-zA-Z]:/
          normalized = relative.lstrip('/')
          unless normalized.starts_with?("references/")
            raise ManageError.new("reference path must live under references/ (got '#{relative}')")
          end
          target = dir / normalized
          assert_within(dir, target)
          target
        end

        private def assert_within_root(path : Path) : Nil
          assert_within(@root, path)
        end

        # 解析层校验：目标必须落在 base 内。父目录存在时用 realpath 比较，
        # 这样 symlink 逃逸也能拦住；父目录不存在（新建）时退回字面比较。
        #
        # 分隔符必须归一：`File.expand_path` 在 Windows 上返回正斜杠路径，
        # 而 `File::SEPARATOR` 是反斜杠——直接拼接会让「自己的子目录」被判成
        # 逃逸（首版实测如此，所有合法 create 都被自己的守卫拒掉）。
        private def assert_within(base : Path, target : Path) : Nil
          base_abs = canonical(File.expand_path(base.to_s))
          target_abs = canonical(File.expand_path(target.to_s))
          unless target_abs == base_abs || target_abs.starts_with?(base_abs + "/")
            raise ManageError.new("path escapes the skills library (#{target})")
          end
          parent = File.dirname(target_abs)
          return unless Dir.exists?(parent) || File.exists?(parent)
          real_base = begin
            canonical(File.realpath(base_abs))
          rescue ex : ::Exception
            raise ManageError.new("skills library root unresolvable: #{ex.message}")
          end
          real_parent = begin
            canonical(File.realpath(parent))
          rescue ex : ::Exception
            raise ManageError.new("path parent unresolvable: #{ex.message}")
          end
          unless real_parent == real_base || real_parent.starts_with?(real_base + "/")
            raise ManageError.new("path escapes the skills library through symlinks (#{target})")
          end
        end

        # 归一分隔符并去掉多余尾斜杠，供前缀比较（Windows 上 `/` 与 `\` 混用）。
        private def canonical(path : String) : String
          normalized = path.gsub('\\', '/')
          normalized.rstrip('/')
        end

        # ── 审计 ────────────────────────────────────────────────────────

        # 追加一行 ledger。审计写失败只 WARN：回滚正文去保住日志是本末倒置，
        # 而「日志缺失」比「正文没写却声称写了」危害小得多。
        private def ledger(actor : String, action : String, names : Array(String), detail : String) : Nil
          Dir.mkdir_p(@root)
          entry = {
            "at"     => ::Time.utc.to_rfc3339,
            "actor"  => actor,
            "action" => action,
            "skills" => names.join(","),
            "detail" => detail,
          }.to_json
          File.open(@root / LEDGER_FILE, "a", &.puts(entry))
        rescue ex : ::Exception
          Log.warn(exception: ex) { "skills ledger append failed (action=#{action})" }
        end
      end
    end
  end
end
