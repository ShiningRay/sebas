# frozen_string_literal: true

require "open3"
require "tmpdir"

module SebasAgents
  # 为 GitHub 未返回 patch 的变更文件重建 unified diff（#665）。
  #
  # `pull_request.files` 对大文件或长行不返回 `patch` 文本，核验会按
  # fail-closed 记 blocker。这里用 base/head 两版文件内容跑真实 diff，
  # 让「本来可以核验」的 PR 不再被卡死；取不到内容时调用方仍留 nil，
  # 保持原有 fail-closed 语义。
  module PatchRebuilder
    module_function

    def rebuild(base, head, path)
      return "" if base == head

      Dir.mktmpdir("sebas-patch") do |dir|
        base_path = File.join(dir, "base")
        head_path = File.join(dir, "head")
        File.write(base_path, base)
        File.write(head_path, head)
        out, = Open3.capture3("git", "diff", "--no-index", "--unified=3", "--no-color", "--no-ext-diff", base_path, head_path)
        # --no-index 在两侧不同时退出码为 1，diff 仍写在 stdout。
        out.to_s.gsub(base_path, path).gsub(head_path, path)
      end
    end
  end
end
