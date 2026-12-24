# frozen_string_literal: true

require "../../agents/transcript_messages"

module Sebas
  module Orchestration
    module Fork
      # fork 快照组装器（M4.1-WP3）：父会话上下文的只读拷贝 → HttpProvider
      # 纯消息数组（providers.cr:58-88 接口）。
      #
      # 快照三部分（semantics §1.2）：①transcripts 窗口（父会话最近 window 行）；
      # ②system prompt 段（M11.3-WP2 #957 起为父 agent 三层记忆的组装输出，冻结于
      # 快照；见 `Memory::Injection`）；③skills 注入渲染文本。
      # 边界（快照不含）：父 secrets（api_key 等 §5.3）、父在途消息（只读已落库
      # transcripts 天然一致）、其他会话 transcript（五段键分片隔离）。
      #
      # 纯函数化：输入全部显式传入，输出消息数组——便于 spec 断言。
      # 父会话键由调用方（M4.1-WP5 触发面）传入，本模块不猜测路由。
      module SnapshotBuilder
        DEFAULT_WINDOW  = 50
        DEFAULT_INCLUDE = %w[transcripts system_prompt skills]

        record Input,
          task : String,
          count : Int32,
          window : Int32?,
          include : Array(String)?,
          tools : Array(String)?,
          role : String?,
          mode : String,
          deadline : Int32,
          # 工作区相关文件清单（M4.2-WP2 §2.2 L1）：fork 开始时对这些文件
          # 记指纹摘要，回写时对比——不一致标 CONFLICT 进父裁决清单。
          files : Array(String)? = nil

        # 组装单个分身的消息数组。member_index 从 1 起。
        # frozen_transcripts：调用方在首成员执行前读好的固定窗口（全成员同源）。
        # system_prompt：调用方在首成员执行前冻结的父 agent 三层记忆组装输出
        # （M11.3-WP2 #957；空串 = 无注入段）。
        # include 白名单（semantics §1.2）：缺省 ["transcripts","system_prompt","skills"]；
        # 逐项控制注入面——白名单不含 secrets 项（§5.3）。
        # grant（M4.2-WP1 能力衰减）：非空时把生效工具清单注入 system prompt
        # （§5.2「可观测」——分身对自身能力面有明确提示；剔除项由调用方在
        # 回执列明，prompt 只列生效集）。
        def self.build(frozen_transcripts : Array(::Sebas::Platform::Store::TranscriptRow),
                       system_prompt : String, skills_text : String,
                       input : Input, member_index : Int,
                       grant : Capability::Grant? = nil) : Array(Providers::Message)
          includes = input.include || DEFAULT_INCLUDE
          messages = [] of Providers::Message
          system = String.build do |io|
            io << system_prompt if includes.includes?("system_prompt")
            io << "\n\n" << skills_text if includes.includes?("skills") && !skills_text.empty?
            role_note = input.role ? " Role card: #{input.role}." : ""
            io << "\n\n[You are fork member #{member_index} of #{input.count} for this task. "
            io << "You run with forked capability set; irreversible actions require approval."
            unless grant.nil?
              tools = grant.effective.empty? ? "none" : grant.effective.join(", ")
              io << " Available tools: #{tools}."
            end
            io << role_note << "]"
          end
          messages << Providers::Message.new("system", system)
          if includes.includes?("transcripts")
            window = input.window || DEFAULT_WINDOW
            # 行 → 消息映射与主 turn 历史同一份（Agents::TranscriptMessages）：
            # agent → assistant、tool → user，带来源的行前置首行来源标记
            messages.concat(::Sebas::Agents::TranscriptMessages.build(frozen_transcripts.last(window)))
          end
          # 任务描述兜底为 user 消息（父会话无 transcripts 时任务仍可执行）
          messages << Providers::Message.new("user", input.task)
          messages
        end
      end
    end
  end
end
