require "./skills"
require "./manage_limits"

# 技能库写侧校验（M7.4-WP2，#445；契约 §5「批量操作任一失败全部回滚」）。
#
# 分两层，缺一不可：
# - **逐条校验**只看得到「落盘前」的库状态，看不见同批更早的操作；
# - **批内自洽**补上这一点：同批重复 create、create 后又 archive 同一条这类
#   自我矛盾，必须提前到「一条都没落盘」的阶段拒绝，否则回滚就成了常规路径。
#
# 单独成文件的理由同 manage_paths.cr / manage_render.cr：这段决定「什么算非法」，
# 是复审重点；也是单文件体量纪律的一部分。
#
# 由 Manager include。
module Sebas
  module Agents
    module Skills
      module ManageValidation
        include ManageLimits # 批量级校验 = 逐条校验 + **批内自洽性**。

        #
        # 逐条校验只能看见「落盘前」的库状态，看不见同批更早的操作：一批里
        # `create a` 再 `create a` 时，第二条在逐条视角下仍看到空库，会一路走到
        # 落盘阶段才炸——那时第一条已经写完，得靠回滚兜。批内预检把这类冲突
        # 提前到「一条都没落盘」的阶段，回滚就只有防守意义，不再承担常规路径。
        private def validate_batch(ops : Array(Op)) : Array(Op)
          # 先扫一遍本批的 create 目标：逐条校验需要在「还没落盘」时就知道
          # 哪些名字会在本批里出现。
          @batch_created = ops.select { |op| op.op == "create" }.map(&.name).to_set
          ops = ops.map { |op| validate(op) }

          seen = Set(String).new
          ops.each do |op|
            if op.op == "create"
              unless seen.add?(op.name)
                raise ManageError.new("batch creates skill '#{op.name}' more than once")
              end
            end
          end

          # 「同一批里 create 后又 archive 同一条」是明显的自我抵消：净效果是
          # 什么都没留下，却付出了两次落盘。这种批次几乎一定是调用方写错了，
          # 明确拒绝而不是让它静默成功。
          @batch_created.each do |name|
            created_at = ops.index { |op| op.op == "create" && op.name == name }
            archived_at = ops.index { |op| op.op == "archive" && op.name == name }
            next unless created_at && archived_at && archived_at > created_at
            raise ManageError.new("batch creates and then archives '#{name}' (self-cancelling)")
          end
          ops
        end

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
          ensure_description(op)
          ensure_safe_metadata(op)
        end

        private def validate_patch(op : Op) : Nil
          require_exists(op)
          ensure_unlocked(op.name)
          ensure_body(op)
          ensure_description(op) if op.description
          ensure_safe_metadata(op)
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
          # 归档目录同样要过库根校验：`.archive` 若被换成指向库外的链接，
          # 归档会把技能整体搬出库（list 静默少一条，内容散落在库外）。
          assert_within_root(dest)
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
          # Windows 会把尾随点／空格静默剥掉：`create "triage."` 报成功、目录却落成
          # `triage`，而 frontmatter 里仍写着 `name: "triage."`——该条目之后被
          # loader 永久拒绝（目录名与 name 不一致），且无法用同名重建。
          # 跨平台一致拒绝比「看运气是否落在 Windows 上」更可预测。
          if name.ends_with?(".") || name.ends_with?(" ")
            raise ManageError.new("invalid skill name: must not end with '.' or space (Windows strips them, producing an unloadable entry)")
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

        # 元数据也要过同一道粗筛。
        #
        # description 与 role 都会进 system prompt（`Skills.render` 渲染索引行）、
        # 也会出现在 `skills.list` 的输出里——只扫 body/content 等于把正文守住、
        # 却让标题行成为同一条渗出通道。首版实测：把密钥形态字符串写进
        # description 会被接受。
        private def ensure_safe_metadata(op : Op) : Nil
          ensure_safe_content(op.body)
          ensure_safe_content(op.description)
          ensure_safe_content(op.role)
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

        # 「存在」判定要看**本批已完成的 create**：一批里先 create 再 patch/
        # write_file 同一条是自然用法，逐条视角下第二条仍看不到刚落盘的目录
        # 之外的任何东西。批内创建登记在 validate_batch 里预先算好
        # （@batch_created），这里一并认可。
        private def require_exists(op : Op) : Nil
          ensure_name(op.name)
          dir = @root / op.name
          return if Dir.exists?(dir)
          return if @batch_created.includes?(op.name)
          raise ManageError.new("skill '#{op.name}' does not exist")
        end

        # lock（契约 §9）：锁定的技能对所有 Agent 写路径生效——包括 archive。
        private def ensure_unlocked(name : String) : Nil
          skill_file = @root / name / "SKILL.md"
          return unless File.file?(skill_file)
          parsed = Skills.parse(skill_file)
          return unless parsed.is_a?(Skill)
          raise ManageError.new("skill '#{name}' is locked (frontmatter lock: true)") if parsed.locked
        end
      end
    end
  end
end
