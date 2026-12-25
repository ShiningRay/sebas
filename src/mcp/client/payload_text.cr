require "json"

module Sebas
  module Mcp
    module Client
      # resources/read 与 prompts/get 的文本投影（M12-WP2 #1017）。
      # 非文本内容只保留类别/字节摘要，不把二进制正文塞进上下文。
      module PayloadText
        extend self

        def resource(raw : JSON::Any) : String
          contents = raw["contents"]?.try(&.as_a?)
          return raw.to_json unless contents
          parts = [] of String
          contents.each do |item|
            if text = item["text"]?.try(&.as_s?)
              parts << text
            elsif blob = item["blob"]?.try(&.as_s?)
              mime = item["mimeType"]?.try(&.as_s?) || "application/octet-stream"
              parts << "[binary #{mime} #{blob.bytesize} bytes]"
            elsif uri = item["uri"]?.try(&.as_s?)
              parts << "[resource #{uri}]"
            end
          end
          parts.join("\n")
        end

        def prompt(raw : JSON::Any) : String
          messages = raw["messages"]?.try(&.as_a?)
          return raw.to_json unless messages
          parts = [] of String
          messages.each do |message|
            content = message["content"]?
            if content
              if text = content["text"]?.try(&.as_s?)
                parts << text
              elsif type = content["type"]?.try(&.as_s?)
                parts << "[#{type}]"
              end
            end
          end
          parts.join("\n")
        end
      end
    end
  end
end
