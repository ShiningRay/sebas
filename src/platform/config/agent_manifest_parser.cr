require "yaml"
require "./agent_manifest"
require "./agent_manifest_mapper"

module Sebas
  module Platform
    module Config
      # AMF v1 解析器（M11.2-WP1 #936）。只负责格式层校验；
      # 模板解析、继承与落盘由后续 WP 处理。
      module AgentManifestParser
        extend self
        # 与 Sebas::Agents::AgentAdmin::ID_PATTERN / ID_MAX_SIZE 保持同步。
        # 配置层不 require agent_admin，避免把管理面/重载依赖带入解析器。
        ID_PATTERN  = /\A[a-z0-9][a-z0-9_-]*\z/
        ID_MAX_SIZE = 64

        private class EntryState
          property doc_id : String?
          property? id_present = false
          property amf : String?
          property? amf_present = false
          property metadata_source : String?
          property template : String?
          property persona : String?
          property persona_file : String?
          property persona_patch : String?
          property template_version : String?
          property description : String?
          property deprecated : Bool?
          getter config_fields = {} of String => YAML::Any

          def initialize(@amf : String?)
          end
        end

        def parse(content : String, source : String = "<inline>", *,
                  filename_id : String? = nil,
                  strictness : AgentManifest::Strictness = AgentManifest::Strictness::Import,
                  fallback_model : String? = nil) : AgentManifest
          node = load_yaml(content, source)
          manifest, errors = parse_entry(node, source, filename_id, strictness,
            fallback_model)
          raise AgentManifestError.new(errors) unless errors.empty?
          manifest.as(AgentManifest)
        end

        def parse_batch(content : String, source : String = "<inline>", *,
                        strictness : AgentManifest::Strictness = AgentManifest::Strictness::Import) : Array(AgentManifest)
          node = load_yaml(content, source)
          root = node.as_h?
          unless root
            raise AgentManifestError.new([error(source, "<manifest>", "document",
              "must be a mapping")])
          end
          errors = [] of String
          top_version, agents_node = parse_batch_header(root, source, strictness, errors)
          manifests = [] of AgentManifest
          if agents_node.nil?
            errors << error(source, "<manifest>", "agents", "is required")
          elsif agents = agents_node.as_a?
            manifests, entry_errors = parse_agents(agents, source, strictness, top_version)
            errors.concat(entry_errors)
          else
            errors << error(source, "<manifest>", "agents", "must be an array")
          end
          raise AgentManifestError.new(errors) unless errors.empty?
          manifests
        end

        private def parse_batch_header(root : Hash(YAML::Any, YAML::Any), source : String,
                                       strictness : AgentManifest::Strictness,
                                       errors : Array(String)) : {String, YAML::Any?}
          top_version : String? = nil
          version_present = false
          agents_node : YAML::Any? = nil
          root.each do |key_node, value|
            key = key_node.as_s?
            unless key
              errors << error(source, "<manifest>", "<key>", "field names must be strings")
              next
            end
            case key
            when "amf"
              version_present = true
              if value.as_s? == "v1"
                top_version = "v1"
              else
                errors << error(source, "<manifest>", "amf", "must be v1")
              end
            when "agents"
              agents_node = value
            when "api_key", "provider_ref"
              errors << error(source, "<manifest>", key,
                "field is not allowed in AMF; credentials must use provider + vault")
            else
              errors << error(source, "<manifest>", key, "unknown field")
            end
          end
          if !version_present && strictness.import?
            errors << error(source, "<manifest>", "amf",
              "is required in import mode (must be v1)")
          end
          {top_version || "v1", agents_node}
        end

        private def parse_agents(agents : Array(YAML::Any), source : String,
                                 strictness : AgentManifest::Strictness,
                                 top_version : String) : {Array(AgentManifest), Array(String)}
          errors = [] of String
          manifests = [] of AgentManifest
          seen_ids = Set(String).new
          agents.each_with_index do |item, index|
            if duplicate = duplicate_id?(item, seen_ids)
              errors << error(source, duplicate, "id",
                "duplicates an earlier agent id in the batch")
            end
            manifest, entry_errors = parse_entry(item, source, nil,
              strictness, nil, index_label: "agents[#{index}]",
              inherited_version: top_version)
            errors.concat(entry_errors)
            manifests << manifest if manifest
          end
          {manifests, errors}
        end

        private def load_yaml(content : String, source : String) : YAML::Any
          YAML.parse(content)
        rescue ex : YAML::ParseException
          raise AgentManifestError.new(["#{source}: invalid YAML: #{ex.message}"])
        end

        private def parse_entry(node : YAML::Any, source : String,
                                filename_id : String?, strictness : AgentManifest::Strictness,
                                fallback_model : String?,
                                index_label : String? = nil,
                                inherited_version : String? = nil) : {AgentManifest?, Array(String)}
          errors = [] of String
          hash = node.as_h?
          unless hash
            label = index_label || filename_id || "<unknown>"
            errors << error(source, label, "document", "must be a mapping")
            return {nil, errors}
          end
          raw_id = hash[YAML::Any.new("id")]?.try(&.as_s?)
          label = raw_id || index_label || filename_id || "<unknown>"
          state = EntryState.new(inherited_version)
          parse_entry_fields(hash, state, source, label, strictness, errors)
          amf = validate_amf(state, source, label, inherited_version, strictness, errors)
          resolved_id = resolve_id(state, source, label, filename_id, errors)
          persona_value = resolve_persona(state, source, label, errors)
          config, mapper_errors = AgentManifestMapper.map_fields(state.config_fields,
            fallback_model)
          safe_label = label.gsub(/[\r\n\t]/, "?")
          mapper_errors.each do |message|
            errors << "#{source}##{safe_label}.#{message}"
          end
          model = state.config_fields["model"]?.try(&.as_s?) || fallback_model
          unless errors.empty?
            return {nil, errors}
          end
          manifest = AgentManifest.new(
            id: resolved_id.as(String),
            amf: amf,
            origin: source,
            strictness: strictness,
            persona: persona_value,
            config_fields: state.config_fields,
            config: config,
            model: model,
            source: state.metadata_source,
            template_version: state.template_version,
            description: state.description,
            deprecated: state.deprecated
          )
          {manifest, errors}
        end

        private def parse_entry_fields(hash : Hash(YAML::Any, YAML::Any), state : EntryState,
                                       source : String, label : String,
                                       strictness : AgentManifest::Strictness,
                                       errors : Array(String)) : Nil
          hash.each do |key_node, value|
            key = key_node.as_s?
            unless key
              errors << error(source, label, "<key>", "field names must be strings")
              next
            end
            case key
            when "amf", "id", "source"
              parse_identity_field(key, value, state, source, label, errors)
            when "template", "persona", "persona_file", "persona_patch"
              parse_persona_field(key, value, state, source, label, errors)
            when "template_version", "description", "deprecated"
              parse_governance_field(key, value, state, source, label, strictness, errors)
            else
              parse_config_field(key, value, state, source, label, errors)
            end
          end
        end

        private def parse_identity_field(key : String, value : YAML::Any,
                                         state : EntryState, source : String,
                                         label : String, errors : Array(String)) : Nil
          case key
          when "amf"
            state.amf_present = true
            if value.as_s? == "v1"
              state.amf = "v1"
            else
              errors << error(source, label, "amf", "must be v1")
            end
          when "id"
            state.id_present = true
            if id = value.as_s?
              state.doc_id = id
            else
              errors << error(source, label, "id", "must be a string")
            end
          when "source"
            if value.raw.nil?
              state.metadata_source = nil
            elsif text = value.as_s?
              state.metadata_source = text
            else
              errors << error(source, label, "source", "must be a string")
            end
          end
        end

        private def parse_persona_field(key : String, value : YAML::Any,
                                        state : EntryState, source : String,
                                        label : String, errors : Array(String)) : Nil
          return if value.raw.nil?
          text = value.as_s?
          unless text
            errors << error(source, label, key, "must be a string")
            return
          end
          case key
          when "template"      then state.template = text
          when "persona"       then state.persona = text
          when "persona_file"  then state.persona_file = text
          when "persona_patch" then state.persona_patch = text
          end
        end

        private def parse_governance_field(key : String, value : YAML::Any,
                                           state : EntryState, source : String,
                                           label : String,
                                           strictness : AgentManifest::Strictness,
                                           errors : Array(String)) : Nil
          if strictness.import?
            errors << error(source, label, key,
              "unknown field (governance fields are only allowed for templates)")
            return
          end
          case key
          when "deprecated"
            parse_deprecated_value(value, state, source, label, errors)
          else
            parse_optional_governance_text(key, value, state, source, label, errors)
          end
        end

        private def parse_deprecated_value(value : YAML::Any, state : EntryState,
                                           source : String, label : String,
                                           errors : Array(String)) : Nil
          if value.raw.nil?
            state.deprecated = nil
          elsif value.raw.is_a?(Bool)
            state.deprecated = value.raw.as(Bool)
          else
            errors << error(source, label, "deprecated", "must be a boolean")
          end
        end

        private def parse_optional_governance_text(key : String, value : YAML::Any,
                                                   state : EntryState, source : String,
                                                   label : String,
                                                   errors : Array(String)) : Nil
          return if value.raw.nil?
          if text = value.as_s?
            if key == "template_version"
              state.template_version = text
            else
              state.description = text
            end
          else
            errors << error(source, label, key, "must be a string")
          end
        end

        private def parse_config_field(key : String, value : YAML::Any,
                                       state : EntryState, source : String,
                                       label : String, errors : Array(String)) : Nil
          if key == "api_key" || key == "provider_ref"
            errors << error(source, label, key,
              "field is not allowed in AMF; credentials must use provider + vault")
          elsif AgentManifestMapper::FIELDS.includes?(key)
            state.config_fields[key] = value
          else
            errors << error(source, label, key, "unknown field")
          end
        end

        private def validate_amf(state : EntryState, source : String, label : String,
                                 inherited_version : String?,
                                 strictness : AgentManifest::Strictness,
                                 errors : Array(String)) : String
          if !state.amf_present? && inherited_version.nil? && strictness.import?
            errors << error(source, label, "amf",
              "is required in import mode (must be v1)")
          end
          state.amf || "v1"
        end

        private def resolve_id(state : EntryState, source : String, label : String,
                               filename_id : String?, errors : Array(String)) : String?
          resolved_id : String? = nil
          if state.id_present?
            if doc_id = state.doc_id
              resolved_id = doc_id
              if filename_id && doc_id != filename_id
                errors << error(source, label, "id",
                  "must match filename id '#{filename_id}'")
              end
            end
          elsif filename_id
            resolved_id = filename_id
          else
            errors << error(source, label, "id",
              "is required when no filename id is supplied")
          end
          if candidate = resolved_id
            unless ID_PATTERN.matches?(candidate) && candidate.size <= ID_MAX_SIZE
              errors << error(source, label, "id",
                "must match #{ID_PATTERN.inspect} and be at most #{ID_MAX_SIZE} characters")
            end
          end
          resolved_id
        end

        private def validate_persona_sources(state : EntryState, sources : Array(String),
                                             source : String, label : String,
                                             errors : Array(String)) : Nil
          if sources.size > 1
            sources.each do |field|
              others = sources.reject { |name| name == field }
              errors << error(source, label, field,
                "conflicts with #{others.join(", ")}; persona sources are mutually exclusive")
            end
          end
          if !state.persona_patch.nil? && state.template.nil?
            errors << error(source, label, "persona_patch", "requires template")
          end
        end

        private def resolve_persona(state : EntryState, source : String, label : String,
                                    errors : Array(String)) : AgentManifest::Persona
          sources = [] of String
          sources << "template" unless state.template.nil?
          sources << "persona" unless state.persona.nil?
          sources << "persona_file" unless state.persona_file.nil?
          validate_persona_sources(state, sources, source, label, errors)
          kind = if !state.template.nil?
                   AgentManifest::Persona::Kind::Template
                 elsif !state.persona.nil?
                   AgentManifest::Persona::Kind::Inline
                 elsif !state.persona_file.nil?
                   AgentManifest::Persona::Kind::File
                 else
                   AgentManifest::Persona::Kind::Default
                 end
          AgentManifest::Persona.new(kind, state.template, state.persona,
            state.persona_file, state.persona_patch)
        end

        private def duplicate_id?(node : YAML::Any, seen : Set(String)) : String?
          hash = node.as_h?
          return unless hash
          id = hash[YAML::Any.new("id")]?.try(&.as_s?)
          return unless id
          if seen.includes?(id)
            id
          else
            seen.add(id)
            nil
          end
        end

        private def error(source : String, label : String, field : String,
                          message : String) : String
          safe_label = label.gsub(/[\r\n\t]/, "?")
          "#{source}##{safe_label}.#{field}: #{message}"
        end
      end
    end
  end
end
