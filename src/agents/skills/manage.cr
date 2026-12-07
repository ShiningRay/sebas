require "json"
require "digest"
require "file_utils"
require "log"
require "./skills"
require "./manage_paths"
require "./manage_render"
require "./manage_validation"
require "./manage_limits"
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
        include ManagePaths      # 路径守卫单独成文件（安全边界需要能单独复审）
        include ManageRender     # 渲染与 frontmatter 保留
        include ManageValidation # 逐条 + 批内校验
        include ManageLimits     # 共享上限与粗筛模式

        Log = Sebas::Log.for("agents.skills")

        getter root : Path

        # 本批已登记的 create 目标：让「先 create 再 patch/write_file 同一条」
        # 这种自然用法在逐条校验里成立（见 require_exists）。
        @batch_created = Set(String).new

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

        # 落盘 + **就地自证**：写进去的正文必须能被 loader 解析通过。
        #
        # 关键在时序：undo 只能由 apply_one 的返回值登记进 applied，而
        # verify_parse! 若在返回之前抛错，这一步就**永远不会进 rollback**。
        # 首版正是如此——写失败时原文件已被覆盖、却报「batch aborted and
        # rolled back」，把一份合法技能变成 loader 永久拒绝的坏文件还谎称
        # 已恢复。所以校验必须在**本方法内**做，失败就地恢复再抛。
        private def create_skill(op : Op) : Tuple(String, String, Proc(Nil))
          dir = skill_dir(op.name)
          Dir.mkdir_p(dir)
          path = dir / "SKILL.md"
          begin
            atomic_write(path, render_skill(op, nil))
            verify_parse!(path, op.name)
          rescue ex : ::Exception
            FileUtils.rm_rf(dir) # 就地撤销，不留半成品目录
            raise ex
          end
          {"create", "#{op.name}/SKILL.md", -> { FileUtils.rm_rf(dir) }}
        end

        private def patch_skill(op : Op) : Tuple(String, String, Proc(Nil))
          dir = skill_dir(op.name)
          path = dir / "SKILL.md"
          previous = File.read(path)
          # patch 保留未提及的 frontmatter 字段（role/pin/自定义 不因改正文而丢失）
          parsed = Skills.parse(path)
          current = parsed.is_a?(Skill) ? parsed : nil
          begin
            atomic_write(path, render_skill(op, current))
            verify_parse!(path, op.name)
          rescue ex : ::Exception
            atomic_write(path, previous) # 就地恢复原文，不靠外层 rollback
            raise ex
          end
          {"patch", "#{op.name}/SKILL.md", -> { atomic_write(path, previous) }}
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
          atomic_write(target, content)
          undo = -> do
            if previous
              atomic_write(target, previous)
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
          {"remove_file", "#{op.name}/#{op.path}", -> { atomic_write(target, previous) }}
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
