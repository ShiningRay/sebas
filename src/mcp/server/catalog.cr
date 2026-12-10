require "json"
require "./facade"

module Sebas
  module Mcp
    module Server
      # 静态只读目录（契约 §9.4）：资源与提示词来自显式配置的 read model 文件，
      # 不提供任意文件路径读取、不触达 Store/SQLite。
      class StaticCatalog
        @resources : Hash(String, ExposedResource)
        @bodies : Hash(String, String)
        @prompts : Hash(String, ExposedPrompt)
        @prompt_bodies : Hash(String, String)

        def self.load(path : String) : StaticCatalog
          new(File.read(path))
        end

        def initialize(raw : String)
          table = JSON.parse(raw).as_h? || raise ArgumentError.new("catalog 必须是 JSON 对象")
          @resources = {} of String => ExposedResource
          @bodies = {} of String => String
          @prompts = {} of String => ExposedPrompt
          @prompt_bodies = {} of String => String

          table["resources"]?.try(&.as_a?).try do |entries|
            entries.each do |entry|
              item = entry.as_h? || raise ArgumentError.new("resource 必须是对象")
              uri = item["uri"]?.try(&.as_s?) || raise ArgumentError.new("resource.uri 必填")
              name = item["name"]?.try(&.as_s?) || uri
              mime = item["mimeType"]?.try(&.as_s?)
              @resources[uri] = ExposedResource.new(uri, name, mime)
              @bodies[uri] = item["text"]?.try(&.as_s?) || ""
            end
          end

          table["prompts"]?.try(&.as_a?).try do |entries|
            entries.each do |entry|
              item = entry.as_h? || raise ArgumentError.new("prompt 必须是对象")
              name = item["name"]?.try(&.as_s?) || raise ArgumentError.new("prompt.name 必填")
              @prompts[name] = ExposedPrompt.new(name, item["description"]?.try(&.as_s?))
              @prompt_bodies[name] = item["text"]?.try(&.as_s?) || ""
            end
          end
        end

        def resources(_principal : Principal) : Array(ExposedResource)
          @resources.values
        end

        def read(uri : String, _principal : Principal) : String
          body = @bodies[uri]?
          raise UnknownResource.new(uri) unless body
          body
        end

        def prompts(_principal : Principal) : Array(ExposedPrompt)
          @prompts.values
        end

        def prompt(name : String, _principal : Principal) : String
          body = @prompt_bodies[name]?
          raise UnknownPrompt.new(name) unless body
          body
        end
      end
    end
  end
end
