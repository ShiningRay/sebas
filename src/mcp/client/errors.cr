module Sebas
  module Mcp
    module Client
      # M12-WP2 #1017：Client 调用错误分类（供 ResultMapper 映射稳定 code/category）。
      class CallError < Exception
      end

      class CallTimeoutError < CallError
      end

      class CallCancelledError < CallError
      end

      class CallOutcomeUnknownError < CallError
      end

      class CallBusyError < CallError
      end

      class CallUnavailableError < CallError
      end

      class CallAuthError < CallError
      end
    end
  end
end
