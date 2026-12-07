# 技能写侧的共享上限与粗筛模式（M7.4-WP2，#445）。
#
# 单独成模块是因为它们被 Manager 与 ManageValidation 两处使用，而 Crystal 的
# 常量查找是词法的——写在 Manager 里，ManageValidation 的方法看不到。
module Sebas
  module Agents
    module Skills
      module ManageLimits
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
      end
    end
  end
end
