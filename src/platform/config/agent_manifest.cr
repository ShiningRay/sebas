require "yaml"
require "./schema"
require "./agent_manifest_error"
require "./agent_manifest_mapper"

module Sebas
  module Platform
    module Config
      # Agent Manifest Format（AMF v1）解析结果。
      #
      # 这是解析层的数据对象；发布到 agents.d 前由调用方使用
      # to_normalized_yaml 取得去掉创建输入（人格四选一字段）的规范化 YAML。
      class AgentManifest
        enum Strictness
          Import
          Template
        end

        class Persona
          enum Kind
            Default
            Inline
            File
            Template
          end

          getter kind : Kind
          getter template : String?
          getter persona : String?
          getter persona_file : String?
          getter persona_patch : String?

          def initialize(@kind : Kind, @template : String? = nil,
                         @persona : String? = nil, @persona_file : String? = nil,
                         @persona_patch : String? = nil)
          end

          def default? : Bool
            @kind.default?
          end

          def inline? : Bool
            @kind.inline?
          end

          def file? : Bool
            @kind.file?
          end

          def template? : Bool
            @kind.template?
          end
        end

        getter id : String
        getter amf : String
        getter origin : String
        getter source : String?
        getter persona : Persona
        getter strictness : Strictness
        getter template_version : String?
        getter description : String?
        getter deprecated : Bool?
        getter model : String?
        getter config : AgentConfig?

        def initialize(@id : String, @amf : String, @origin : String,
                       @strictness : Strictness, @persona : Persona,
                       @config_fields : Hash(String, YAML::Any),
                       @config : AgentConfig?, @model : String?,
                       @source : String? = nil,
                       @template_version : String? = nil,
                       @description : String? = nil,
                       @deprecated : Bool? = nil)
        end

        def import? : Bool
          @strictness.import?
        end

        def template? : Bool
          @strictness.template?
        end

        # 映射到 AgentConfig。模型省略时使用调用方解析出的默认模型
        # （template → main），仍无法解析则抛定位到 model 的 AgentManifestError。
        def to_agent_config(fallback_model : String? = nil) : AgentConfig
          resolved = @model || fallback_model
          AgentManifestMapper.to_agent_config(@config_fields, resolved)
        rescue ex : AgentManifestError
          prefix = "#{@origin}##{@id}."
          raise AgentManifestError.new(ex.errors.map { |error| prefix + error })
        end

        # 规范化发布形态：保留 AMF 元数据、非人格配置与模板治理字段，
        # 不包含 template/persona/persona_file/persona_patch 创建输入。
        def to_normalized_yaml(fallback_model : String? = nil) : String
          fields = {} of String => YAML::Any
          fields["amf"] = YAML::Any.new(@amf)
          fields["id"] = YAML::Any.new(@id)
          if metadata_source = @source
            fields["source"] = YAML::Any.new(metadata_source)
          end
          if resolved_model = @model || fallback_model
            fields["model"] = YAML::Any.new(resolved_model) unless @config_fields.has_key?("model")
          end
          @config_fields.each do |key, value|
            fields[key] = value
          end
          if template?
            if version = @template_version
              fields["template_version"] = YAML::Any.new(version)
            end
            if text = @description
              fields["description"] = YAML::Any.new(text)
            end
            case value = @deprecated
            when Bool
              fields["deprecated"] = YAML::Any.new(value)
            end
          end
          fields.to_yaml
        end
      end
    end
  end
end
