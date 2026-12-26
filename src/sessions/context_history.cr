require "../agents/context/contract"
require "../agents/transcript_messages"
require "../platform/store/store"

# 上下文取数边界（M12.7-WP2 #1155，契约 §6）：
# 现状 Gateway 在取数处直接 `store.transcripts(...).last(window)`，被丢弃的更老消息
# 对 builder 不可见、也无截断审计；本模块返回**完整**会话历史（不提前 window 截断），
# 由内置 ContextBuilder 在预算/窗口边界显式取尾并记录 dropped 范围/标识。
# 行 → Context::TranscriptMessage 的 role/content 映射复用 Agents::TranscriptMessages
# （agent→assistant、tool→user、来源标记前置），与既有 TopicPrefix 基线同口径。
module Sebas
  module Sessions
    module ContextHistory
      extend self
      DEFAULT_PREFIX_SEGMENTS = 3
      TOPIC_SUMMARY_HEADER    = "以下是本会话近期的话题摘要，仅供你判断是否需要回顾细节。"

      class WindowSlice
        getter window : Int32

        def initialize(selected : Array(Context::TranscriptMessage),
                       dropped : Array(Context::TranscriptMessage), @window : Int32)
          @selected = selected.dup
          @dropped = dropped.dup
        end

        def messages : Array(Context::TranscriptMessage)
          @selected.dup
        end

        def dropped_messages : Array(Context::TranscriptMessage)
          @dropped.dup
        end

        def dropped_count : Int32
          @dropped.size
        end

        def dropped_message_ids : Array(String)
          @dropped.map(&.id)
        end
      end

      class History
        getter total_count : Int32

        def initialize(messages : Array(Context::TranscriptMessage))
          @messages = messages.dup
          @total_count = @messages.size
        end

        def messages : Array(Context::TranscriptMessage)
          @messages.dup
        end

        # 全量只读视图：不提前截尾，供 ContextBuilder 在取数后按窗口/预算划定边界。
        def view : Context::TranscriptView
          Context::TranscriptView.new(@messages)
        end

        def window_slice(window : Int32) : WindowSlice
          validate_window!(window)
          if window == 0
            WindowSlice.new([] of Context::TranscriptMessage, @messages.dup, window)
          elsif @messages.size > window
            WindowSlice.new(@messages.last(window),
              @messages[0, @messages.size - window], window)
          else
            WindowSlice.new(@messages.dup, [] of Context::TranscriptMessage, window)
          end
        end

        def windowed_view(window : Int32) : Context::TranscriptView
          Context::TranscriptView.new(window_slice(window).messages)
        end

        private def validate_window!(window : Int32) : Nil
          return if window >= 0
          raise Context::ContractError.new(Context::ERROR_INVALID_INPUT,
            "context history window must not be negative (got #{window})")
        end
      end

      # 话题段感知的取数结果：sealed 段摘要作为宿主不可删 system 段，
      # open 段原文保留完整（不提前 `.last(window)`），由 builder 按窗口/预算裁剪。
      class TopicHistory
        getter summary : String?
        getter sealed_count : Int32
        getter open_first_id : Int64?
        getter history : History

        def initialize(@summary : String?, @history : History,
                       @sealed_count : Int32, @open_first_id : Int64?)
        end

        def messages : Array(Context::TranscriptMessage)
          @history.messages
        end

        def total_count : Int32
          @history.total_count
        end

        def view : Context::TranscriptView
          @history.view
        end

        def window_slice(window : Int32) : WindowSlice
          @history.window_slice(window)
        end

        def windowed_view(window : Int32) : Context::TranscriptView
          @history.windowed_view(window)
        end

        def summary_segment : Context::MandatorySegment?
          if text = @summary
            Context::MandatorySegment.new("system", text, message_id: "topic-summary")
          end
        end
      end

      # 读取完整历史（不提前 `.last(window)`），保留 source 标记与既有 role 映射。
      def load(store : ::Sebas::Platform::Store::Store,
               session_key : String) : History
        rows = store.transcripts(session_key)
        History.new(messages_from_rows(rows, store))
      end

      # 与现状 TopicPrefix 同口径：无 sealed 段或分身会话退回全量原文；
      # 有 sealed 段时摘要（最近 prefix_segments 段）+ 当前 open 段原文。
      # 与 TopicPrefix 的差异仅在取数：这里不提前 `.last(window)`，窗口/预算由 builder 记录。
      def load_topic(store : ::Sebas::Platform::Store::Store,
                     session_key : String,
                     kind : String = "user",
                     prefix_segments : Int32 = DEFAULT_PREFIX_SEGMENTS) : TopicHistory
        if prefix_segments <= 0
          raise Context::ContractError.new(Context::ERROR_INVALID_INPUT,
            "prefix_segments must be positive (got #{prefix_segments})")
        end
        rows = store.transcripts(session_key)
        sealed = store.sealed_topic_segments(session_key, prefix_segments)
        if kind == ::Sebas::Platform::Store::TOPIC_SEGMENT_SKIP_KIND || sealed.empty?
          return TopicHistory.new(nil, History.new(messages_from_rows(rows, store)), 0, nil)
        end
        open = store.open_topic_segment(session_key)
        open_first_id = open.try(&.first_transcript_id)
        open_rows = if first_id = open_first_id
                      rows.select { |row| row.id >= first_id }
                    else
                      [] of ::Sebas::Platform::Store::TranscriptRow
                    end
        TopicHistory.new(
          summary_text(sealed),
          History.new(messages_from_rows(open_rows, store)),
          sealed.size,
          open_first_id,
        )
      end

      def summary_text(segments : Array(::Sebas::Platform::Store::TopicSegment)) : String
        lines = [TOPIC_SUMMARY_HEADER]
        segments.sort_by(&.seq).each do |segment|
          lines << "##{segment.seq} · #{segment.topic_title || "（无主题）"}"
          pending = segment.has_open_items ? "有" : "无"
          lines << "  #{segment.summary_text || "（摘要未生成）"}；未决：#{pending}。"
        end
        lines.join("\n")
      end

      def messages_from_rows(rows : Array(::Sebas::Platform::Store::TranscriptRow),
                             store : ::Sebas::Platform::Store::Store? = nil) : Array(Context::TranscriptMessage)
        enriched = if store
                     Agents::TranscriptMessages.enrich(rows, store)
                   else
                     rows
                   end
        enriched.map do |row|
          Context::TranscriptMessage.new(
            id: row.id.to_s,
            role: Agents::TranscriptMessages.role_for(row.role),
            content: Agents::TranscriptMessages.content_for(row),
            seq: row.id,
            created_at: row.created_at,
          )
        end
      end
    end
  end
end
