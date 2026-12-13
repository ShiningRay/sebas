require "json"
require "./result"
require "../../plugins/service"

# 插件状态机写命令（M9.7-WP3 #745，契约 plugins-admin.md §4 / §6 / §7）。
#
# 五个写命令共用 `PluginService` 的生命周期实现：install 只落版本目录不启用，
# enable 走确认清单闸门，disable 摘指针并回引用提示，activate/rollback 走迁移
# 事务。本类只做四件事：
#
#   1. 入参校验（缺字段/类型错 → 400，不触服务层）；
#   2. 回执整形（契约字段，不回内部 tuple）；
#   3. 确认清单比对（缺失/多余逐项列出 → 409 capability_confirmation_mismatch）；
#   4. 服务层异常 → 契约错误码（§7 表），传输层不各自映射。
#
# 写路径必须带 config 根：disable 的引用提示、uninstall 的引用裁决共用同一份
# 扫描口径；未给根时按「无引用」处理（服务层语义）。
module Sebas
  module Admin
    module Service
      class PluginsWriter
        def initialize(@service : ::Sebas::Plugins::PluginService, @config_root : Path? = nil)
        end

        # §4 plugins.install：先取包内 manifest 的差集，确认清单比对通过后才
        # 落盘；拒绝路径 registry 与版本目录均无变化（闸门在 install 之前）。
        def install(params : Hash(String, JSON::Any)) : Result
          path = required_string(params, "path")
          return path if path.is_a?(Result)
          confirm = string_array(params, "confirm_new_capabilities")
          return confirm if confirm.is_a?(Result)

          diff = @service.package_capability_diff(path.as(String))
          id, version, _sha, _fresh = @service.install_with_confirmation(path.as(String), confirm.as(Array(String)))
          payload = {
            "id"               => JSON::Any.new(id),
            "version"          => JSON::Any.new(version),
            "enabled"          => JSON::Any.new(false),
            "new_capabilities" => JSON::Any.new(diff[:new].map { |capability| JSON::Any.new(capability) }),
            "already_approved" => JSON::Any.new(diff[:already].map { |capability| JSON::Any.new(capability) }),
            "installed"        => JSON::Any.new(true),
          }
          Result.ok(payload)
        rescue e : ::Sebas::Plugins::CapabilityConfirmationMismatch
          mismatch(e)
        rescue e : ::Sebas::Plugins::InstallError
          failure(e)
        end

        # §4 plugins.enable：确认清单比对通过才启用；回执带 active_version 与
        # 批准后的 approved_capabilities。
        def enable(params : Hash(String, JSON::Any)) : Result
          id = required_string(params, "id")
          return id if id.is_a?(Result)
          confirm = string_array(params, "confirm_new_capabilities")
          return confirm if confirm.is_a?(Result)

          @service.enable_with_confirmation(id.as(String), confirm.as(Array(String)))
          record = @service.installer.registry[id.as(String)]?
          payload = {
            "id"                    => JSON::Any.new(id.as(String)),
            "enabled"               => JSON::Any.new(true),
            "active_version"        => json_or_nil(record.try(&.active_version)),
            "approved_capabilities" => JSON::Any.new(approved_of(record)),
          }
          Result.ok(payload)
        rescue e : ::Sebas::Plugins::CapabilityConfirmationMismatch
          mismatch(e)
        rescue e : ::Sebas::Plugins::InstallError
          failure(e)
        end

        # §4 plugins.disable：引用只提示不阻断（uninstall 才 fail-closed）。
        def disable(params : Hash(String, JSON::Any)) : Result
          id = required_string(params, "id")
          return id if id.is_a?(Result)
          references = @service.references(id.as(String), @config_root)
          @service.disable(id.as(String))
          payload = {
            "id"         => JSON::Any.new(id.as(String)),
            "enabled"    => JSON::Any.new(false),
            "references" => JSON::Any.new(references.map { |reference| JSON::Any.new(reference) }),
          }
          Result.ok(payload)
        rescue e : ::Sebas::Plugins::InstallError
          failure(e)
        end

        # §4 plugins.activate：迁移事务在服务层；回执带 migrated/restored。
        def activate(params : Hash(String, JSON::Any)) : Result
          switch(params, "activate")
        end

        # §4 plugins.rollback：目标 data_schema 低于当前 → not_compatible。
        def rollback(params : Hash(String, JSON::Any)) : Result
          switch(params, "rollback")
        end

        # §4 plugins.uninstall：purge 需显式 confirm_purge；引用与 enabled 在删除前
        # 拒绝（fail-before-mutate 由服务层保证，这里只补回执与错误码）。
        def uninstall(params : Hash(String, JSON::Any)) : Result
          id = required_string(params, "id")
          return id if id.is_a?(Result)
          purge = boolean(params, "purge")
          return purge if purge.is_a?(Result)
          confirm_purge = boolean(params, "confirm_purge")
          return confirm_purge if confirm_purge.is_a?(Result)

          references = [] of String
          begin
            references = @service.references(id.as(String), @config_root)
            outcome = @service.uninstall(id.as(String), purge: purge.as(Bool),
              confirmed: confirm_purge.as(Bool), config_root: @config_root)
            payload = {
              "id"           => JSON::Any.new(id.as(String)),
              "removed_code" => JSON::Any.new(outcome[:removed_code]),
              "purged"       => JSON::Any.new(outcome[:purged]),
              "references"   => JSON::Any.new(references.map { |reference| JSON::Any.new(reference) }),
            }
            Result.ok(payload)
          rescue e : ::Sebas::Plugins::InstallError
            failure(e, references)
          end
        end

        private def switch(params : Hash(String, JSON::Any), operation : String) : Result
          id = required_string(params, "id")
          return id if id.is_a?(Result)
          version = required_string(params, "version")
          return version if version.is_a?(Result)

          outcome = if operation == "activate"
                      @service.activate(id.as(String), version.as(String))
                    else
                      @service.rollback(id.as(String), version.as(String))
                    end
          payload = {
            "id"             => JSON::Any.new(id.as(String)),
            "active_version" => JSON::Any.new(version.as(String)),
            "migrated"       => JSON::Any.new(outcome[:migrated]),
            "restored"       => JSON::Any.new(outcome[:restored]),
          }
          Result.ok(payload)
        rescue e : ::Sebas::Plugins::InstallError
          failure(e)
        end

        # ---- 入参 ----

        private def required_string(params : Hash(String, JSON::Any), key : String) : String | Result
          value = params[key]?.try(&.as_s?)
          return Result.invalid("missing #{key}") if value.nil? || value.empty?
          value
        end

        # 确认清单：缺省/空数组等同「未确认」；非字符串数组 → 400。
        private def string_array(params : Hash(String, JSON::Any), key : String) : Array(String) | Result
          value = params[key]?
          return [] of String if value.nil? || value.raw.nil?
          array = value.as_a?
          return Result.invalid("#{key} must be an array of strings") if array.nil?
          items = array.compact_map(&.as_s?)
          return Result.invalid("#{key} must be an array of strings") if items.size != array.size
          items
        end

        # 可选布尔：缺省 false；类型错 → 400。
        private def boolean(params : Hash(String, JSON::Any), key : String) : Bool | Result
          value = params[key]?
          return false if value.nil? || value.raw.nil?
          value.as_bool? || Result.invalid("#{key} must be a boolean")
        end

        # ---- 错误映射（契约 §7） ----

        private def mismatch(e : ::Sebas::Plugins::CapabilityConfirmationMismatch) : Result
          payload = {
            "code"       => JSON::Any.new("capability_confirmation_mismatch"),
            "missing"    => JSON::Any.new(e.missing.map { |capability| JSON::Any.new(capability) }),
            "unexpected" => JSON::Any.new(e.unexpected.map { |capability| JSON::Any.new(capability) }),
          }
          Result.new(409, payload, "capability_confirmation_mismatch")
        end

        private def failure(e : ::Sebas::Plugins::InstallError,
                            references : Array(String) = [] of String) : Result
          message = e.message.to_s
          code, status = classify(message)
          payload = {
            "code"    => JSON::Any.new(code),
            "message" => JSON::Any.new(message),
          }
          if code == "invalid_package"
            payload["errors"] = JSON::Any.new([JSON::Any.new(message)])
          elsif code == "referenced"
            payload["references"] = JSON::Any.new(references.map { |reference| JSON::Any.new(reference) })
          elsif code == "purge_confirmation_required"
            payload["scope"] = JSON::Any.new(purge_scope_of(message))
          elsif code == "lifecycle_failed"
            payload["error_code"] = JSON::Any.new(error_code_of(message))
            payload["error_message"] = JSON::Any.new(message)
          end
          Result.new(status, payload, "#{code}: #{message}")
        end

        # 服务层消息形如 "purge requires explicit confirmation (scope: <config> + <data>)"。
        private def purge_scope_of(message : String) : Array(JSON::Any)
          if match = message.match(/scope: (.+?)\)/)
            match[1].split(" + ").map { |path| JSON::Any.new(path.strip) }
          else
            [] of JSON::Any
          end
        end

        # 消息分类与 §7 表一一对应；顺序有意义（enabled 先于 referenced 等）。
        private def classify(message : String) : {String, Int32}
          return {"not_found", 404} if message.includes?("not installed")
          return {"not_compatible", 409} if message.includes?("data schema")
          return {"enabled", 409} if message.includes?("is enabled; disable first")
          return {"referenced", 409} if message.includes?("referenced by:")
          return {"capability_driver_missing", 409} if message.includes?("capability_driver_missing")
          return {"purge_confirmation_required", 409} if message.includes?("purge requires explicit confirmation")
          return {"invalid_package", 422} if package_error?(message)
          {"lifecycle_failed", 500}
        end

        private def package_error?(message : String) : Bool
          ["manifest", "non-whitelist", "unsupported package", "invalid package",
           "same version", "traversal", "zip", "staging", "package"].any? { |needle| message.downcase.includes?(needle) }
        end

        private def error_code_of(message : String) : String
          if match = message.match(/\(([a-z][a-z0-9_]+)\)/)
            match[1]
          else
            "lifecycle_error"
          end
        end

        private def approved_of(record : ::Sebas::Plugins::PluginRecord?) : Array(JSON::Any)
          (record.try(&.approved_capabilities) || [] of String).map { |capability| JSON::Any.new(capability) }
        end

        private def json_or_nil(value : String?) : JSON::Any
          value ? JSON::Any.new(value) : JSON::Any.new(nil)
        end
      end
    end
  end
end
