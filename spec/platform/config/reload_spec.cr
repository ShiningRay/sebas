require "spec"
require "file_utils"
require "../../../src/sebas"

# 热更新四正交件（M1-WP8）：触发→先验后换→Atomic 换引用→组件重应用（§11.2/§11.3）
def reload_tmp_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-reload-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

BASE_YAML = <<-YAML
  channels:
    email:
      accounts:
        - id: acc-a
          platform: h1
          receive: imap-idle
          credentials: { user: u, password: p }
  agents:
    main: { model: fake/chat }
    work: { model: fake/work }
  bindings:
    - { channel: email, account: acc-a, peer: "*", agent: main }
  gateway:
    http: { bind: 127.0.0.1, port: 18790 }
  YAML

module Sebas
  describe "config hot reload (M1-WP8)" do
    it "swaps a valid config atomically and reports port changes as restart-required (§14 M1)" do
      dir = reload_tmp_dir("swap")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)

      applied : Array(String) = [] of String
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |config|
        applied << config.agents.keys.join(",")
        # 端口类：标 restart（OpenClaw hybrid 语义）；降级通道（M3-WP5 review）
        # 为空——装配面成功
        outcome = config.gateway.http.try(&.port) == 18791 ? ["gateway.http.port changed: restart required"] : [] of String
        ::Sebas::Platform::Config::ApplyOutcome.new(outcome, [] of String)
      end
      result = manager.reload_from_file
      result.accepted.should be_true
      applied.first.should contain("main")
      ::Sebas::Platform::Config::CURRENT.get.agents.has_key?("main").should be_true

      # 运行中改路由 + 换 provider（agent 增删）：不重启生效
      new_yaml = BASE_YAML
        .gsub("port: 18790", "port: 18791")
        .gsub("  main: { model: fake/chat }", "  main: { model: fake/chat }\n  extra: { model: fake/extra }")
      result = manager.reload_from_content(new_yaml)
      result.accepted.should be_true
      result.restart_required.should contain("gateway.http.port changed: restart required")
      ::Sebas::Platform::Config::CURRENT.get.agents.has_key?("extra").should be_true
      applied.last.should contain("extra")
      FileUtils.rm_rf(dir)
    end

    it "keeps the old config when YAML is broken (写坏保旧报警)" do
      dir = reload_tmp_dir("broken")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) { |_| ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file.accepted.should be_true
      before = ::Sebas::Platform::Config::CURRENT.get.agents.keys.join(",")

      broken = BASE_YAML.gsub("  main: { model: fake/chat }", "  main: { model: fake/chat\n")
      result = manager.reload_from_content(broken)
      result.accepted.should be_false
      result.errors.join("\n").should contain("line")                                # 报错含行号
      ::Sebas::Platform::Config::CURRENT.get.agents.keys.join(",").should eq(before) # 保旧运行
      FileUtils.rm_rf(dir)
    end

    it "rejects dangling binding references (校验先验后换)" do
      dir = reload_tmp_dir("dangling")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) { |_| ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file.accepted.should be_true

      dangling = BASE_YAML.gsub("agent: main }", "agent: ghost }")
      result = manager.reload_from_content(dangling)
      result.accepted.should be_false
      result.errors.join("\n").should contain("'ghost' references an undefined agent")
      # 保旧：binding 未被热换（CURRENT.get 的 bindings 仍指向 main）
      ::Sebas::Platform::Config::CURRENT.get.bindings.first.agent.should eq("main")
      FileUtils.rm_rf(dir)
    end

    it "rejects a group binding that shares its agent and keeps the previous routing" do
      dir = reload_tmp_dir("group-exclusive")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) { |_| ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file.accepted.should be_true

      lark = "  lark:\n    accounts:\n      - id: lark-a\n        allow_missing_credentials: true\n        platform: feishu.cn\n        receive: ws-longconn\n        credentials: { app_id: a1 }\n"
      candidate = BASE_YAML
        .sub("agents:\n", lark + "agents:\n")
        .sub("agent: main }\n", "agent: main }\n  - { channel: lark, account: lark-a, peer: \"oc_team\", agent: main }\n")
      result = manager.reload_from_content(candidate)
      result.accepted.should be_false
      result.errors.join("\n").should contain("a group explicit binding must be the agent's only binding")
      current = ::Sebas::Platform::Config::CURRENT.get
      current.bindings.size.should eq(1)
      current.bindings.first.channel.should eq("email")
      current.bindings.first.agent.should eq("main")
      FileUtils.rm_rf(dir)
    end

    it "auto-reloads on watched-file changes with debounce (触发主路)" do
      dir = reload_tmp_dir("watch")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      applied = Atomic(Int32).new(0)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) { |_| applied.add(1); ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file
      manager.start_watching(poll_interval: 200.milliseconds)

      # 编辑器原子替换（tmp+rename）→ Created+Deleted+Renamed 三连 → 去抖后一次 reload。
      # 全量套件高负载下调度可能延迟，触发重试三次（每次改写内容版本）。
      target_model = "fake/v2"
      3.times do |attempt|
        target_model = "fake/v2-r#{attempt + 1}"
        tmp = dir / "config.yaml.tmp"
        File.write(tmp, BASE_YAML.gsub("model: fake/chat", "model: #{target_model}"))
        File.rename(tmp, path)
        break if wait_for(15.seconds) { applied.get >= attempt + 2 }
      end
      ::Sebas::Platform::Config::CURRENT.get.agents["main"].model.should eq(target_model)
      manager.stop_watching
      FileUtils.rm_rf(dir)
    end

    it "stops the mtime poll once watching is stopped (#630)" do
      dir = reload_tmp_dir("watch-stop")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      applied = Atomic(Int32).new(0)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) { |_| applied.add(1); ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file
      manager.start_watching(poll_interval: 100.milliseconds)
      manager.watching?.should be_true
      manager.stop_watching
      manager.watching?.should be_false

      before = applied.get
      File.write(path, BASE_YAML.gsub("model: fake/chat", "model: fake/stopped-poll"))
      sleep 500.milliseconds
      applied.get.should eq(before)
      FileUtils.rm_rf(dir)
    end

    it "keeps start/stop idempotent (#630)" do
      dir = reload_tmp_dir("watch-idempotent")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) { |_| ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file
      manager.start_watching(poll_interval: 100.milliseconds)
      manager.start_watching(poll_interval: 100.milliseconds) # 重复启动不重复挂 watch、不抛
      manager.stop_watching
      manager.stop_watching # 重复停止安全
      manager.watching?.should be_false
      FileUtils.rm_rf(dir)
    end

    it "rejects unknown commands and serves config.reload via IPC" do
      dir = reload_tmp_dir("ipc")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      applied = Atomic(Int32).new(0)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_|
        applied.add(1)
        ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      server = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0) do
        result = manager.reload_from_file
        {
          "accepted"         => JSON::Any.new(result.accepted),
          "errors"           => JSON::Any.new(result.errors.map { |e| JSON::Any.new(e) }),
          "restart_required" => JSON::Any.new([] of JSON::Any),
          "degraded"         => JSON::Any.new([] of JSON::Any),
        }
      end
      server.listen
      begin
        client = ::Sebas::Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        reply = client.request("config.reload").should_not be_nil
        reply["ok"].as_bool.should be_true
        reply["payload"]["accepted"].as_bool.should be_true
        applied.get.should eq(1)
        client.close
      ensure
        server.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "config hot reload: .env 同管线（#223）" do
    it "改 .env 触发生效；删除被引用的键整体保旧；不再引用后退回 shell 值" do
      dir = reload_tmp_dir("env-swap")
      path = dir / "config.yaml"
      env_path = dir / ".env"
      key = "SEBAS_RELOAD_SPEC_KEY_#{Random::Secure.hex(4).upcase}"
      shell_key = "SEBAS_RELOAD_SPEC_SHELL_#{Random::Secure.hex(4).upcase}"
      ENV[shell_key] = "shell-value"
      ENV.delete(key) if ENV.has_key?(key)
      begin
        File.write(env_path, "#{key}=v1\n")
        File.write(path, <<-YAML)
          providers:
            relay:
              api_key: ${#{key}}
              base_url: https://relay.example.com/v1
          agents:
            main: { provider: relay, model: fake/chat }
          YAML
        overlay = ::Sebas::Platform::Config::Env::Overlay.new
        loaded = ::Sebas::Platform::Config::Env.parse_file(env_path)
        loaded.should_not be_nil
        overlay.load(loaded.try(&.entries) || {} of String => String)
        manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s, env_file: env_path.to_s,
          env_overlay: overlay) { |_| ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
        manager.reload_from_file.accepted.should be_true
        ::Sebas::Platform::Config::CURRENT.get.providers["relay"].api_key.should eq("v1")

        # 改值不换键名
        File.write(env_path, "#{key}=v2\n")
        manager.reload_from_file.accepted.should be_true
        ::Sebas::Platform::Config::CURRENT.get.providers["relay"].api_key.should eq("v2")
        ENV[key].should eq("v2")

        # 删除键：配置仍引用 → 校验失败，整体保旧（ENV 与配置都不动）
        File.write(env_path, "")
        failed = manager.reload_from_file
        failed.accepted.should be_false
        failed.errors.join("\n").should contain(key)
        ENV[key].should eq("v2")
        ::Sebas::Platform::Config::CURRENT.get.providers["relay"].api_key.should eq("v2")

        # 配置不再引用该键后，删除键生效：ENV 里由 .env 注入的值被撤销
        File.write(path, <<-YAML)
          providers:
            relay:
              api_key: sk-fixed
              base_url: https://relay.example.com/v1
          agents:
            main: { provider: relay, model: fake/chat }
          YAML
        manager.reload_from_file.accepted.should be_true
        ENV.has_key?(key).should be_false
        ENV[shell_key].should eq("shell-value")
      ensure
        ENV.delete(key) if ENV.has_key?(key)
        ENV.delete(shell_key) if ENV.has_key?(shell_key)
        FileUtils.rm_rf(dir)
      end
    end

    it "坏 .env（语法错）拒载并保旧，报错含行号" do
      dir = reload_tmp_dir("env-broken")
      path = dir / "config.yaml"
      env_path = dir / ".env"
      File.write(path, BASE_YAML)
      File.write(env_path, "OK=1\n")
      overlay = ::Sebas::Platform::Config::Env::Overlay.new
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s, env_file: env_path.to_s,
        env_overlay: overlay) { |_| ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String) }
      manager.reload_from_file.accepted.should be_true
      before = ::Sebas::Platform::Config::CURRENT.get.agents.keys.join(",")

      File.write(env_path, "OK=1\nNOT A PAIR\n")
      result = manager.reload_from_file
      result.accepted.should be_false
      result.errors.join("\n").should contain("line 2")
      ::Sebas::Platform::Config::CURRENT.get.agents.keys.join(",").should eq(before)
      FileUtils.rm_rf(dir)
    end
  end

  describe "config hot reload: 并发互斥与 mtime 基线" do
    it "serializes concurrent reloads so apply phases never overlap" do
      dir = reload_tmp_dir("concurrent-reload")
      path = dir / "config.yaml"
      File.write(path, BASE_YAML)
      active = 0
      max_active = 0
      mutex = Mutex.new
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_|
        mutex.synchronize do
          active += 1
          max_active = Math.max(max_active, active)
        end
        sleep 60.milliseconds
        mutex.synchronize { active -= 1 }
        ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      done = Channel(Nil).new
      5.times do |index|
        spawn do
          manager.reload_from_content(BASE_YAML.gsub("model: fake/chat", "model: fake/c#{index}"))
          done.send(nil)
        end
      end
      5.times { done.receive }
      max_active.should eq(1)
      FileUtils.rm_rf(dir)
    end

    it "still reloads newer file content written while on_apply is in flight" do
      dir = reload_tmp_dir("mtime-during-apply")
      path = dir / "config.yaml"
      v1 = BASE_YAML.gsub("model: fake/chat", "model: fake/v1-slow")
      v2 = BASE_YAML.gsub("model: fake/chat", "model: fake/v2")
      File.write(path, BASE_YAML)
      started = Channel(Nil).new(1)
      release = Channel(Nil).new(1)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |config|
        if config.agents["main"].model == "fake/v1-slow"
          started.send(nil)
          release.receive
        end
        ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      manager.reload_from_file.accepted.should be_true
      File.write(path, v1)
      done = Channel(Nil).new(1)
      spawn do
        manager.reload_from_file
        done.send(nil)
      end
      started.receive
      # apply 仍阻塞在途时，磁盘已被改成 v2（显式拨大 mtime 消除分辨率抖动）
      File.write(path, v2)
      stamp = Time.utc + 10.seconds
      File.utime(stamp, stamp, path.to_s)
      release.send(nil)
      done.receive
      ::Sebas::Platform::Config::CURRENT.get.agents["main"].model.should eq("fake/v1-slow")

      # 后续 mtime 轮询必须把「apply 期间落盘的 v2」捞起来，不能被旧 reload 的收尾 mtime 掩盖
      manager.start_watching(poll_interval: 50.milliseconds)
      begin
        wait_for(5.seconds) { ::Sebas::Platform::Config::CURRENT.get.agents["main"].model == "fake/v2" }.should be_true
      ensure
        manager.stop_watching
      end
      FileUtils.rm_rf(dir)
    end
  end
end
