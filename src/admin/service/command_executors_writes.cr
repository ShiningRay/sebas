# 写域执行体（M10.1-WP5 #1024）：providers/models/plugins/workflows/agents/
# approvals/tui/fork 等写方法从 command_executors.cr 按读/写域拆分（单文件
# 400 行约束）；Commands 同时 include 两 module。
module Sebas
  module Admin
    module Service
      module CommandExecutorWrites
        include CommandParams

        # ---- providers ----

        # 写命令分派（契约 §3–§6）：未注入实现时 501；入参校验在 writer 内单点。
        def providers_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @providers_writer
          return Result.unavailable("provider write commands not wired") if writer.nil?
          case command
          when "providers.create" then writer.create(JSON::Any.new(params))
          when "providers.update" then writer.update(JSON::Any.new(params))
          when "providers.delete"
            name = params["name"]?.try(&.as_s?)
            return Result.invalid("name is required") if name.nil? || name.strip.empty?
            writer.delete(name.strip)
          else
            Result.invalid("unknown provider command: #{command}")
          end
        end

        # ---- bindings ----

        # 绑定管理（M9.5 扩展）：list 只读 CURRENT bindings 段；create/remove
        # 走 bindings writer 同一 reload 先验后换通道（规则热换无需重启）；
        # 未注入实现时 501。
        def bindings_list : Result
          writer = @bindings_writer
          return Result.unavailable("bindings.list not wired") if writer.nil?
          writer.list
        end

        def bindings_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @bindings_writer
          return Result.unavailable("bindings write commands not wired") if writer.nil?
          case command
          when "bindings.create" then writer.create(JSON::Any.new(params))
          when "bindings.remove" then writer.remove(JSON::Any.new(params))
          else
            Result.invalid("unknown bindings command: #{command}")
          end
        end

        # ---- dingtalk 配对码（M10.3-WP4 #890）----

        # 生成/重发一次性配对码；未注入服务时 501（不伪造码）。
        def dingtalk_pairing_regenerate(params : Hash(String, JSON::Any)) : Result
          service = @dingtalk_pairing_service
          return Result.unavailable("dingtalk.pairing.regenerate not wired") if service.nil?
          service.regenerate(JSON::Any.new(params))
        end

        # ---- models（手动条目管理） ----

        # models.add / models.remove（M9.5 扩展）：手动补充/隐藏模型条目，
        # 走 providers 同一写管线（providers.<name>.extra_models / hidden_models
        # 落盘）；未注入实现时 501。
        def models_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @providers_writer
          return Result.unavailable("model write commands not wired") if writer.nil?
          case command
          when "models.add"    then writer.add_model(JSON::Any.new(params))
          when "models.remove" then writer.remove_model(JSON::Any.new(params))
          when "models.enable" then writer.enable_model(JSON::Any.new(params))
          else
            Result.invalid("unknown model command: #{command}")
          end
        end

        # rotate-key（契约 §7）：只写 vault；未注入实现时 501。载荷不进日志。
        def providers_rotate(params : Hash(String, JSON::Any)) : Result
          writer = @providers_writer
          return Result.unavailable("provider write commands not wired") if writer.nil?
          writer.rotate_key(JSON::Any.new(params))
        end

        # 只读视图（契约 provider-admin.md §3）：未注入时 501；密钥只回状态。
        def providers_list(params : Hash(String, JSON::Any)) : Result
          view = @providers_view
          return Result.unavailable("providers.list not wired") if view.nil?
          view.list(params)
        end

        def providers_get(params : Hash(String, JSON::Any)) : Result
          view = @providers_view
          return Result.unavailable("providers.get not wired") if view.nil?
          view.get(params)
        end

        # models.list / models.refresh（契约 models-admin.md §3）：未注入时 501；
        # 失败错误码由视图给出（404/401/502），不返回空清单。
        def models_list(params : Hash(String, JSON::Any)) : Result
          view = @models_view
          return Result.unavailable("models.list not wired") if view.nil?
          view.list(params)
        end

        def models_refresh(params : Hash(String, JSON::Any)) : Result
          view = @models_view
          return Result.unavailable("models.refresh not wired") if view.nil?
          view.refresh(params)
        end

        # ---- plugins ----

        # 只读视图（契约 plugins-admin.md §4）：未注入时 501；list/get 匿名只读
        # registry，validate 读本地目录（token 口径见 auth_required?）。
        def plugins_list(params : Hash(String, JSON::Any)) : Result
          view = @plugins_view
          return Result.unavailable("plugins.list not wired") if view.nil?
          view.list(params)
        end

        def plugins_get(params : Hash(String, JSON::Any)) : Result
          view = @plugins_view
          return Result.unavailable("plugins.get not wired") if view.nil?
          view.get(params)
        end

        def plugins_validate(params : Hash(String, JSON::Any)) : Result
          view = @plugins_view
          return Result.unavailable("plugins.validate not wired") if view.nil?
          view.validate(params)
        end

        # 状态机写命令（契约 §4/§6）：未注入时 501，与其余写命令同口径。
        def plugins_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @plugins_writer
          return Result.unavailable("#{command} not wired") if writer.nil?
          # 未知 action 不得落入破坏性 writer（M10.1-WP4 #1023：proposal
          # 问题 3——原 else 默认 uninstall，未知值会变成卸载操作）。
          case command
          when "plugins.install"   then writer.install(params)
          when "plugins.enable"    then writer.enable(params)
          when "plugins.disable"   then writer.disable(params)
          when "plugins.activate"  then writer.activate(params)
          when "plugins.rollback"  then writer.rollback(params)
          when "plugins.uninstall" then writer.uninstall(params)
          else
            Result.invalid("unknown plugins command: #{command}")
          end
        end
      end
    end
  end
end
