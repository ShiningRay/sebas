# frozen_string_literal: true

require "../../providers/providers"
require "../../agents/identity_prompt"

module Sebas
  module Platform
    module CLI
      # 备用候选身份改写装饰器（M11.8-WP1 #1215，契约 §6.2）：
      # 主 turn 的 system prompt 按主候选构建；ResilientProvider 命中备用候选时，
      # 在该候选收到消息前把首段身份块的 Model / Provider 改为该候选实际生效
      # Resolution 值，保证 prompt 与本轮请求真相一致。身份块关闭时原样透传。
      class IdentityCandidateProvider < ::Sebas::Providers::Provider
        def initialize(@inner : ::Sebas::Providers::Provider,
                       @resolution : ::Sebas::Providers::Resolution)
          super(@inner.model)
        end

        def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
          @inner.complete(rewrite(messages))
        end

        def stream(messages : Array(::Sebas::Providers::Message),
                   &block : ::Sebas::Providers::StreamEvent -> Nil) : Nil
          @inner.stream(rewrite(messages), &block)
        end

        private def rewrite(messages : Array(::Sebas::Providers::Message)) : Array(::Sebas::Providers::Message)
          return messages if messages.empty?
          first = messages.first
          return messages unless first.role == "system"
          updated = ::Sebas::Agents::IdentityPrompt.rewrite_model_provider(
            first.content, @resolution.model, @resolution.name)
          return messages if updated == first.content
          rewritten = [::Sebas::Providers::Message.new("system", updated)]
          messages.each_with_index do |message, index|
            rewritten << message if index > 0
          end
          rewritten
        end
      end
    end
  end
end
