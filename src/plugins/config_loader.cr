require "yaml"
require "json"

# 插件配置加载器（演进 P2，#26；§12.6 / §3.2）：
# 统一从 gateway.data_dir/plugin-config/ 读取插件 YAML 配置并转为 JSON::Any，
# 供 GatewayPlugins、Dispatch、LifecycleExecutor 与 VersionedCacheStore 共享。
#
# 查找顺序（兼容单文件与目录化两种布局）：
#   1. <data_dir>/plugin-config/<plugin_id>.yaml
#   2. <data_dir>/plugin-config/<plugin_id>/config.yaml
# 均不存在返回空对象 {}；文件存在但 YAML 语法损坏或顶层非映射则 fail-closed 报错。
module Sebas
  module Plugins
    class PluginConfigError < ::Exception; end

    module PluginConfigLoader
      extend self

      def config_path_for(data_dir : Path, plugin_id : String) : Path?
        single = data_dir / "plugin-config" / "#{plugin_id}.yaml"
        return single if File.file?(single)
        nested = data_dir / "plugin-config" / plugin_id / "config.yaml"
        return nested if File.file?(nested)
        nil
      end

      def load(data_dir : Path, plugin_id : String) : JSON::Any
        path = config_path_for(data_dir, plugin_id)
        return JSON::Any.new({} of String => JSON::Any) unless path
        text = File.read(path, encoding: "UTF-8")
        return JSON::Any.new({} of String => JSON::Any) if text.strip.empty?
        parsed = YAML.parse(text)
        json = yaml_to_json(parsed)
        unless json.as_h?
          raise PluginConfigError.new("plugin config #{path} must be a YAML mapping")
        end
        json
      rescue ex : PluginConfigError
        raise ex
      rescue ex : YAML::ParseException | File::Error
        raise PluginConfigError.new("failed to load plugin config for '#{plugin_id}': #{ex.message}")
      end

      private def yaml_to_json(node : YAML::Any) : JSON::Any
        case raw = node.raw
        when Nil
          JSON::Any.new(nil)
        when Bool
          JSON::Any.new(raw)
        when Int64
          JSON::Any.new(raw)
        when Float64
          JSON::Any.new(raw)
        when String
          JSON::Any.new(raw)
        when Time
          JSON::Any.new(raw.to_rfc3339)
        when Array
          JSON::Any.new(raw.map { |item| yaml_to_json(item) })
        when Hash
          obj = {} of String => JSON::Any
          raw.each do |k, v|
            obj[k.as_s? || k.raw.to_s] = yaml_to_json(v)
          end
          JSON::Any.new(obj)
        else
          JSON::Any.new(raw.to_s)
        end
      end
    end
  end
end
