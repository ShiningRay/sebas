# 域执行体（M10.1-WP5 #1024，admin-command-auto-registry.md §Suggested approach
# §2「域 adapter」）：从 commands.cr 原样迁入的只读/写执行方法——handler 直调
# 的目标；方法体零改动（查询语义/载荷/错误文案不漂移），后续域迁移只动这里。
module Sebas
  module Admin
    module Service
      module CommandExecutors
        include CommandParams

        # ---- accounts ----

        # 运行期状态内省（契约 §4.1，M8.8-WP2 #847）：与 accounts 域共用
        # AccountsService；未装配（gateway 未启动）即 501，不用空对象冒充。
        def accounts_status(params : Hash(String, JSON::Any)) : Result
          service = @accounts_service
          return Result.unavailable("accounts.status not wired") if service.nil?
          service.status(JSON::Any.new(params))
        end

        # accounts 域分派：网关注入 AccountsService（#846）时按命令转接；
        # 未装配统一 501（无热重载上下文的嵌入式场景），不返回空对象。
        def accounts_dispatch(command : String, params : Hash(String, JSON::Any)) : Result
          service = @accounts_service
          return Result.unavailable("accounts commands not wired") if service.nil?
          case command
          when "accounts.list"              then service.list
          when "accounts.get"               then service.get(JSON::Any.new(params))
          when "channels.probe"             then service.probe
          when "accounts.create"            then service.create(JSON::Any.new(params))
          when "accounts.update"            then service.update(JSON::Any.new(params))
          when "accounts.delete"            then service.delete(JSON::Any.new(params))
          when "accounts.enable"            then service.enable(JSON::Any.new(params))
          when "accounts.disable"           then service.disable(JSON::Any.new(params))
          when "accounts.rotate-credential" then service.rotate(JSON::Any.new(params))
          else
            Result.invalid("unknown accounts command: #{command}")
          end
        end

        # ---- 只读直调通道（M10.1-WP3 #1022）：handler 经此执行，不经
        # call_legacy 字符串分派；accounts 走注入的 AccountsService 具体方法。

        def sessions_list(params : Hash(String, JSON::Any)) : Result
          Sessions.list(@store, params)
        end

        def sessions_read(params : Hash(String, JSON::Any)) : Result
          Sessions.read(@store, @data_dir, params)
        end

        def sessions_segments(params : Hash(String, JSON::Any)) : Result
          Sessions.segments(@store, params)
        end

        def sessions_search(params : Hash(String, JSON::Any)) : Result
          ::Sebas::Admin::Service::TranscriptSearchService.new(@store).search(params)
        end

        def inbound_drops_list(params : Hash(String, JSON::Any)) : Result
          ::Sebas::Admin::Service::InboundDrops.list(@store, params)
        end

        # ---- notices（M12.6-WP3 #1067）----

        def notices_broadcast(params : Hash(String, JSON::Any)) : Result
          service = @notices_service
          return Result.unavailable("notices.broadcast not wired") if service.nil?
          service.broadcast(params)
        end

        def notices_list(params : Hash(String, JSON::Any)) : Result
          service = @notices_service
          return Result.unavailable("notices.list not wired") if service.nil?
          service.list(params)
        end

        # ---- messages（M12.5-WP4 #1058）----

        # messages.send（WP0 #1054 裁决 A）：语义在 MessagesService；未注入统一
        # 501（无 gateway 装配的嵌入式场景），不返回空对象。
        def messages_send(params : Hash(String, JSON::Any)) : Result
          service = @messages_service
          return Result.unavailable("messages.send not wired") if service.nil?
          service.send(params)
        end

        def accounts_list(params : Hash(String, JSON::Any)) : Result
          service = @accounts_service
          return Result.unavailable("accounts commands not wired") if service.nil?
          service.list
        end

        def accounts_get(params : Hash(String, JSON::Any)) : Result
          service = @accounts_service
          return Result.unavailable("accounts commands not wired") if service.nil?
          service.get(JSON::Any.new(params))
        end

        # ---- onboarding ----

        # Web 扫码接线（#867）：网关注入 OnboardingService 时按命令转接；
        # 未装配统一 501，不返回空对象。
        def onboarding_dispatch(command : String, params : Hash(String, JSON::Any)) : Result
          service = @onboarding_service
          return Result.unavailable("onboarding commands not wired") if service.nil?
          case command
          when "onboarding.begin"  then service.begin_session(JSON::Any.new(params))
          when "onboarding.poll"   then service.poll(JSON::Any.new(params))
          when "onboarding.cancel" then service.cancel(JSON::Any.new(params))
          when "onboarding.verify" then service.verify(JSON::Any.new(params))
          else
            Result.invalid("unknown onboarding command: #{command}")
          end
        end

        # ---- tools ----

        # 只读视图（契约 §3.2）：未注入时 501，与其余组件同口径。
        def tools_list(params : Hash(String, JSON::Any)) : Result
          view = @tools_view
          return Result.unavailable("tools.list not wired") if view.nil?
          view.list(params)
        end

        # ---- skills ----

        # 只读视图（契约 §3.3–§3.4）：未注入时 501；读取不写 usage、不过审批门。
        def skills_list(params : Hash(String, JSON::Any)) : Result
          view = @skills_view
          return Result.unavailable("skills.list not wired") if view.nil?
          view.list(params)
        end

        def skills_view_read(params : Hash(String, JSON::Any)) : Result
          view = @skills_view
          return Result.unavailable("skills.view not wired") if view.nil?
          view.view(params)
        end

        # ---- mcp client 只读管理面（M12-WP3 #1018）----

        def mcp_servers_list(params : Hash(String, JSON::Any)) : Result
          view = @mcp_view
          return Result.unavailable("mcp.servers.list not wired") if view.nil?
          view.servers_list(params)
        end

        def mcp_servers_get(params : Hash(String, JSON::Any)) : Result
          view = @mcp_view
          return Result.unavailable("mcp.servers.get not wired") if view.nil?
          view.servers_get(params)
        end

        def mcp_bridge_tools_list(params : Hash(String, JSON::Any)) : Result
          view = @mcp_view
          return Result.unavailable("mcp.bridge.tools.list not wired") if view.nil?
          view.bridge_tools_list(params)
        end

        def mcp_calls_get(params : Hash(String, JSON::Any)) : Result
          view = @mcp_view
          return Result.unavailable("mcp.calls.get not wired") if view.nil?
          view.calls_get(params)
        end

        # ---- metrics.hooks（M12.2-WP3 #1028）----

        def metrics_hooks(params : Hash(String, JSON::Any)) : Result
          metrics = @hook_metrics
          return Result.failure("metrics.hooks not wired", 503) if metrics.nil?
          Result.ok(metrics.snapshot)
        end
      end
    end
  end
end
