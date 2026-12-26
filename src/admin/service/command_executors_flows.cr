# 流程类写域执行体（M10.1-WP5 #1024）：workflows/runs/agents/approvals/tui/
# fork/metrics 写方法（与 providers/models/plugins 写域分文件，单文件 400 行
# 约束）；Commands 同时 include 三 module。
require "../../agents/agent_roster"

module Sebas
  module Admin
    module Service
      module CommandExecutorFlows
        include CommandParams

        # ---- workflows ----

        # 写命令分派（契约 §3.3–§3.6）：参数校验留在服务层，传输层只解码。
        # 未注入实现时 501，与其余组件未装配口径一致。
        def workflows_write(command : String, params : Hash(String, JSON::Any)) : Result
          writer = @workflow_writer
          return Result.unavailable("workflow write commands not wired") if writer.nil?
          id = params["id"]?.try(&.as_s?)
          case command
          when "workflows.create"
            source = params["source"]?.try(&.as_s?)
            return Result.invalid("source is required") if source.nil?
            writer.create(source)
          when "workflows.update"
            return Result.invalid("id is required") if id.nil?
            source = params["source"]?.try(&.as_s?)
            return Result.invalid("source is required") if source.nil?
            writer.update(id, source, params["if_revision"]?.try(&.as_s?))
          when "workflows.delete"
            return Result.invalid("id is required") if id.nil?
            writer.delete(id)
          when "workflows.enable"
            return Result.invalid("id is required") if id.nil?
            enabled = params["enabled"]?.try(&.as_bool?)
            return Result.invalid("enabled is required") if enabled.nil?
            writer.enable(id, enabled)
          else
            Result.invalid("unknown workflow command: #{command}")
          end
        end

        # 只读视图（契约 §3.2）：workflows[] 的 revision 是文件 sha256，directory
        # 段把「目录里有但没装载」的文件连同 reason 一起还给运维。
        # runs.cancel（M9.2-WP3 #710）：run_id 必填，force 缺省 false。
        def runs_cancel(params : Hash(String, JSON::Any)) : Result
          writer = @run_cancel_writer
          return Result.unavailable("runs.cancel not available: run cancel writer 未装配") unless writer

          run_id = params["run_id"]?.try(&.as_s?)
          return Result.invalid("run_id is required") if run_id.nil? || run_id.empty?

          force = params["force"]?.try(&.as_bool?) || false
          writer.cancel(run_id, force)
        rescue ex : JSON::ParseException
          Result.invalid("runs.cancel: invalid params (#{ex.message})")
        end

        # runs.replay（M9.2-WP4 #711）：run_id 必填；operator 记入账本载荷。
        def runs_replay(params : Hash(String, JSON::Any)) : Result
          writer = @run_replay_writer
          return Result.unavailable("runs.replay not available: run replay writer 未装配") unless writer

          run_id = params["run_id"]?.try(&.as_s?)
          return Result.invalid("run_id is required") if run_id.nil? || run_id.empty?

          operator = params["operator"]?.try(&.as_s?) || "token-authenticated"
          writer.replay(run_id, operator)
        rescue ex : JSON::ParseException
          Result.invalid("runs.replay: invalid params (#{ex.message})")
        end

        # recoveries.resume / retry / skip / cancel（M10-WP4 #832，§10「全部经
        # 同一恢复服务、鉴权和 guarded transition」）：recovery_id 必填；operator
        # 记入账本载荷。语义单点在 RecoveryWriteService（与自动派发共用
        # claim/审计/互斥），传输层不得直连 SQLite 另造语义。
        def recoveries_write(action : String, params : Hash(String, JSON::Any)) : Result
          writer = @recovery_writer
          return Result.unavailable("recoveries.#{action} not available: recovery writer 未装配") unless writer

          recovery_id = params["recovery_id"]?.try(&.as_s?)
          return Result.invalid("recovery_id is required") if recovery_id.nil? || recovery_id.empty?

          operator = params["operator"]?.try(&.as_s?) || "token-authenticated"
          # 未知 action 不得落入破坏性 writer（M10.1-WP4 #1023：proposal
          # 问题 3——原 else 默认 cancel，未知值会变成取消操作）。
          case action
          when "resume" then writer.resume(recovery_id, operator)
          when "retry"  then writer.retry(recovery_id, operator)
          when "skip"   then writer.skip(recovery_id, operator)
          when "cancel" then writer.cancel(recovery_id, operator)
          else
            Result.invalid("unknown recoveries action: #{action}")
          end
        rescue ex : JSON::ParseException
          Result.invalid("recoveries.#{action}: invalid params (#{ex.message})")
        end

        def workflows_get(params : Hash(String, JSON::Any)) : Result
          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") if id.nil?
          Workflows.get(@data_dir, id)
        end

        # workflows.run（手动立即运行）：id 必填；operator 记入账本载荷；
        # event_id 可选（显式传时经引擎 intent 幂等去重，缺省一次性新 run）。
        def workflows_run(params : Hash(String, JSON::Any)) : Result
          writer = @workflow_run_writer
          return Result.unavailable("workflows.run not available: run writer 未装配") unless writer

          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") if id.nil? || id.empty?

          operator = params["operator"]?.try(&.as_s?) || "token-authenticated"
          writer.run(id, operator, params["event_id"]?.try(&.as_s?))
        end

        def workflows_list : Result
          config = ::Sebas::Platform::Config::CURRENT.get
          agent_ids = config.agents.keys
          account_ids = ->(channel : String) { config.channels.account_ids(channel) }
          Workflows.list(@data_dir, agent_ids, account_ids, @workflow_ids_getter.try(&.call))
        end

        # ---- agents ----

        # 只读无副作用，数据取自当前 Config.agents（配置真相源，不读 registry
        # 缓存——热更新后立即可见），按 id 字典序；未分类 category 输出 JSON null。
        def agents_list : Result
          config = ::Sebas::Platform::Config::CURRENT.get
          roster = ::Sebas::Agents::AgentRoster.entries(config.agents)
          entries = roster.map { |entry| agent_entry(entry.id, config) }
          Result.ok({"agents" => JSON::Any.new(entries)})
        end

        # agents.get（M12.5-WP3 #1057）：返回与 agents.list 条目同形的单条，
        # 含当前可得来源/persona 摘要；未知 id 明确 404 not_found。
        def agents_get(params : Hash(String, JSON::Any)) : Result
          allowed = ["agent_id", "type", "id"]
          unknown = params.keys.reject { |key| allowed.includes?(key) }
          return Result.invalid("unknown field(s): #{unknown.join(", ")}") unless unknown.empty?
          raw = params["agent_id"]?
          return Result.invalid("agent_id is required") if raw.nil?
          agent_id = raw.as_s?
          return Result.invalid("agent_id must be a non-empty string") if agent_id.nil? || agent_id.strip.empty?

          config = ::Sebas::Platform::Config::CURRENT.get
          return Result.failure("not_found: agent '#{agent_id}'", 404, code: "not_found") unless config.agents.has_key?(agent_id)
          Result.ok(agent_entry(agent_id, config).as_h)
        end

        private def agent_entry(id : String, config : ::Sebas::Platform::Config::Config) : JSON::Any
          agent = config.agents[id]
          JSON::Any.new({
            "id" => JSON::Any.new(id),
            # agents.d 装载来源（M11.2-WP2 #937）：config / agents.d。
            "origin"       => JSON::Any.new(config.agent_origins[id]? || "config"),
            "display_name" => JSON::Any.new(agent.display_name),
            "model"        => JSON::Any.new(agent.model),
            "category"     => JSON::Any.new(agent.category),
            "tags"         => JSON::Any.new(agent.tags.map { |tag| JSON::Any.new(tag) }),
            # avatar（M9.1-WP3 #679）：原文 + 现算 kind；未设置时两者都是 null。
            # kind 不进实例：实例只在首建固化，热更新不刷新，放进去必然
            # 出现「配置已改、实例未变」的双份状态（提案 §6.3）。
            "avatar"      => JSON::Any.new(agent.avatar),
            "avatar_kind" => JSON::Any.new(::Sebas::Platform::Config::Avatar.kind?(agent.avatar || "").try(&.to_wire)),
            # 未暴露字段显式 null，不留空键（提案 §4.3）：Web 端据此区分
            # 「没有」与「未暴露」，M9.1-WP4 的只读视图按 null 渲染「未暴露」。
            "persona" => JSON::Any.new(nil),
            "skills"  => JSON::Any.new(nil),
          } of String => JSON::Any)
        end

        def agents_create(params : Hash(String, JSON::Any)) : Result
          admin = @agent_admin
          return Result.unavailable("agents.create not available: agent admin 未装配") unless admin

          agent_id = params["agent_id"]?.try(&.as_s?)
          return Result.invalid("agent_id is required") if agent_id.nil? || agent_id.empty?
          # template 可空（2026-12-19 裁决）：空 = 从零建档，非空 = 克隆该 agent 目录
          # 覆盖集闭集校验（M10.5-WP3 #918，契约 §4.3）：八项 + 身份四项之外
          # 一律拒绝；api_key 出现即拒（fail-closed：凭据走 providers + vault）。
          allowed = ["template", "agent_id", "display_name", "model", "tags",
                     "persona_patch", "avatar", "provider", "memory_window",
                     "tools_allow", "category"]
          # IPC 帧协议键（type/id）随 frame.data 平铺进 params，闭集校验时剔除
          protocol_keys = ["type", "id"]
          unknown = params.keys.reject { |key| allowed.includes?(key) || protocol_keys.includes?(key) }
          if unknown.includes?("api_key")
            return Result.invalid("api_key is not accepted (credentials belong in providers.<name> + vault)")
          end
          return Result.invalid("unknown field(s): #{unknown.join(", ")}") unless unknown.empty?
          template = params["template"]?.try(&.as_s?) || ""
          display_name = optional_string(params, "display_name")
          model = optional_string(params, "model")
          persona_patch = optional_string(params, "persona_patch")
          avatar = optional_string(params, "avatar")
          provider = optional_string(params, "provider")
          category = optional_string(params, "category")
          memory_window = params["memory_window"]?.try(&.as_i?)
          tools_allow = params["tools_allow"]?.try(&.as_a?).try do |items|
            items.compact_map(&.as_s?)
          end
          begin
            tags = string_array(params, "tags")
            receipt = admin.create(template, agent_id, display_name, model, tags,
              persona_patch, avatar, provider, memory_window, tools_allow, category)
            @event_sink.try(&.call("agent.created", {
              "agent_id" => JSON::Any.new(receipt["agent_id"].as_s),
              "template" => JSON::Any.new(receipt["template"].as_s),
            }))
            Result.ok(with_model_warnings(receipt))
          rescue ex : ::Sebas::Agents::AgentAdminError
            Result.invalid(ex.message.to_s)
          rescue ex : ArgumentError
            Result.invalid(ex.message.to_s)
          end
        end

        # agents.import（M11.2-WP3 #938）：IPC 可传 path（gateway 本机读取目录/
        # 文件）或内联 manifest；HTTP 传输层在进入本方法前拒绝 path，只接受内联
        # manifest。原子批次与撞名校验在 AgentAdmin#import_* 单点。
        def agents_import(params : Hash(String, JSON::Any)) : Result
          admin = @agent_admin
          return Result.unavailable("agents.import not available: agent admin 未装配") unless admin
          begin
            manifest, path, dry_run = agents_import_args(params)
            receipt =
              if inline = manifest
                admin.import_manifest(inline, dry_run)
              else
                admin.import_path(path || "", dry_run)
              end
            emit_import_events(receipt) unless dry_run
            Result.ok(receipt)
          rescue ex : ::Sebas::Agents::AgentAdminError
            Result.invalid(ex.message.to_s)
          rescue ex : ArgumentError
            Result.invalid(ex.message.to_s)
          end
        end

        private def agents_import_args(params : Hash(String, JSON::Any)) : {String?, String?, Bool}
          allowed = ["manifest", "path", "dry_run", "type", "id"]
          unknown = params.keys.reject { |key| allowed.includes?(key) }
          raise ArgumentError.new("unknown field(s): #{unknown.join(", ")}") unless unknown.empty?
          manifest = params["manifest"]?.try(&.as_s?)
          path = params["path"]?.try(&.as_s?)
          if manifest && path
            raise ArgumentError.new("agents.import accepts exactly one of manifest or path")
          end
          if manifest.nil? && path.nil?
            raise ArgumentError.new("agents.import requires manifest (inline) or path")
          end
          raise ArgumentError.new("manifest must not be empty") if manifest && manifest.strip.empty?
          raise ArgumentError.new("path must not be empty") if path && path.strip.empty?
          dry_run = params["dry_run"]?.try(&.as_bool?) || false
          {manifest, path, dry_run}
        end

        private def emit_import_events(receipt : Hash(String, JSON::Any)) : Nil
          imported = receipt["imported"]?.try(&.as_a?)
          return unless imported
          imported.each do |entry|
            id = entry["agent_id"]?.try(&.as_s?)
            next unless id
            @event_sink.try(&.call("agent.created", {
              "agent_id" => JSON::Any.new(id),
              "template" => JSON::Any.new(""),
            }))
          end
        end

        def agents_update(params : Hash(String, JSON::Any)) : Result
          admin = @agent_admin
          return Result.unavailable("agents.update not available: agent admin 未装配") unless admin

          agent_id = params["agent_id"]?.try(&.as_s?)
          return Result.invalid("agent_id is required") if agent_id.nil? || agent_id.empty?
          patch_field = params["patch"]?
          return Result.invalid("patch is required") unless patch_field
          patch = patch_field.as_h?
          return Result.invalid("patch must be an object") unless patch
          begin
            receipt = admin.update(agent_id, patch)
            @event_sink.try(&.call("agent.updated", {
              "agent_id" => JSON::Any.new(receipt["agent_id"].as_s),
              "changed"  => receipt["changed"],
            }))
            Result.ok(with_model_warnings(receipt))
          rescue ex : ::Sebas::Agents::AgentAdminError
            Result.invalid(ex.message.to_s)
          rescue ex : ArgumentError
            Result.invalid(ex.message.to_s)
          end
        end

        # agents.create / update 软校验（models-admin.md §6）：写成功后只读缓存，
        # 缓存命中且 model 不在清单中 → 回执加 warnings；未命中/不可解析不警告、
        # 不拉取、不阻断（model 仍是自由字符串）。
        private def with_model_warnings(receipt : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          catalog = @model_catalog
          return receipt unless catalog
          agent_id = receipt["agent_id"]?.try(&.as_s?) || return receipt
          cfg = ::Sebas::Platform::Config::CURRENT.get.agents[agent_id]?
          return receipt unless cfg
          model = cfg.model
          return receipt if model.empty?
          provider = cfg.provider || cfg.provider_ref || provider_prefix(model)
          return receipt unless provider
          ids = catalog.call(provider)
          return receipt unless ids
          return receipt if ids.includes?(model)
          receipt.merge({"warnings" => JSON::Any.new(
            ["model '#{model}' not found in #{provider} model list"].map { |text| JSON::Any.new(text) }
          )})
        end

        # `provider/model` 旧写法的前缀推断（#214 之后 provider 字段优先）。
        private def provider_prefix(model : String) : String?
          index = model.index('/')
          return unless index && index > 0
          model[0, index]
        end

        # ---- approvals ----

        def approvals_pending : Result
          center = @approvals_center
          return Result.unavailable("approvals.pending not available: approvals 组件未装配") unless center

          items = center.pending_requests.map do |req|
            JSON::Any.new({
              "id"        => JSON::Any.new(req.id),
              "tool"      => JSON::Any.new(req.tool),
              "args"      => JSON::Any.new(req.args_summary),
              "run_id"    => JSON::Any.new(req.run_id),
              "deadline"  => JSON::Any.new(req.deadline.to_rfc3339),
              "deny_only" => JSON::Any.new(req.deny_only),
            }.as(Hash(String, JSON::Any)))
          end
          Result.ok({"pending" => JSON::Any.new(items)})
        end

        def approvals_decide(command : String, params : Hash(String, JSON::Any)) : Result
          center = @approvals_center
          return Result.unavailable("#{command} not available: approvals 组件未装配") unless center

          id = params["id"]?.try(&.as_s?)
          return Result.invalid("id is required") unless id
          by = params["by"]?.try(&.as_s?) || "operator"
          approved = command == "approvals.approve"
          ok = approved ? center.approve(id, by) : center.deny(id, by)
          return Result.failure("no pending approval #{id}", 404) unless ok
          Result.ok({
            "id"       => JSON::Any.new(id),
            "decision" => JSON::Any.new(approved ? "approved" : "denied"),
          })
        end

        # ---- tui ----

        # 校验与幂等落库在 GatewayTui（handler）；这里只做错误形状归一：
        # StoreError 一律 400，与 IPC 时代 error_response 的语义对齐。
        def tui_dispatch(command : String, params : Hash(String, JSON::Any)) : Result
          handler = @tui_handler
          return Result.unavailable("#{command} not available: tui 组件未装配") unless handler

          begin
            result = handler.call(command, JSON::Any.new(params))
            Result.ok(result.as_h? || {} of String => JSON::Any)
          rescue ex : ::Sebas::Platform::Store::StoreError
            Result.invalid(ex.message.to_s)
          end
        end

        # ---- fork / join ----

        def fork_join(command : String, params : Hash(String, JSON::Any)) : Result
          handler = @fork_handler
          return Result.unavailable("#{command} not available: fork 组件未装配") unless handler

          begin
            Result.ok({"result" => handler.call(JSON::Any.new(params))})
          rescue ex : ::Sebas::Platform::Store::StoreError
            # 校验异常（缺 task / 缺 main agent 配置）转可读错误，不静默空结果。
            Result.invalid(ex.message.to_s)
          end
        end

        # ---- metrics ----

        def metrics_snapshot(params : Hash(String, JSON::Any)) : Result
          session_key = params["session_key"]?.try(&.as_s?)
          return Result.invalid("session_key required") if session_key.nil? || session_key.empty?
          Result.ok(@metrics.snapshot(session_key).as_h)
        end

        # 可选字符串字段：缺省 nil；显式 null 视为未传；非字符串一律 400。
      end
    end
  end
end
