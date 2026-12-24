# frozen_string_literal: true

# spec-external-ok: 隔离验收，仅在临时目录、临时 SQLite 与本地回环 IPC/HTTP 运行，不访问外部服务
require "spec"
require "file_utils"
require "http/client"
require "json"
require "random/secure"
require "digest/sha256"
require "../../src/sebas"
require "../support/m11_3_acceptance_support"

module Sebas
  describe "M11.3 巩固、失败注入与管理面独立验收（#962，隔离实例）" do
    it "E11 阈值触发：首次启用不回填，未巩固消息达 window 后调用绑定 provider 写回并推进游标" do
      harness = M113ConsolidatorHarness.new(window: 2)
      begin
        harness.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        harness.touch(session)
        harness.consolidator.scan_once.should eq(0)
        harness.providers["main"].calls.size.should eq(0)
        harness.store.memo_get(harness.consolidator.cursor_key("main")).should eq("0")

        harness.append(session, "user", "u1")
        max_id = harness.append(session, "agent", "a1")
        harness.consolidator.scan_once.should eq(1)
        harness.providers["main"].calls.size.should eq(1)
        prompt = harness.providers["main"].calls.first.last.content
        prompt.should contain("u1")
        prompt.should contain("a1")
        prompt.should contain("old memory")
        prompt.should contain("old user")
        File.read(harness.memory_file).should eq("new memory")
        File.read(harness.memory_file("main", "USER.md")).should eq("new user")
        harness.store.memo_get(harness.consolidator.cursor_key("main")).should eq(max_id.to_s)

        rows = harness.ledger
        rows.size.should eq(1)
        rows[0].kind.should eq("memory.consolidated")
        payload = JSON.parse(rows[0].payload).as_h
        payload["messages"].as_i.should eq(2)
        payload["from_id"].as_i64.should eq(0)
        payload["to_id"].as_i64.should eq(max_id)
        rows[0].payload.should_not contain("u1")
        rows[0].payload.should_not contain("new memory")

        harness.consolidator.scan_once.should eq(0)
        harness.providers["main"].calls.size.should eq(1)
      ensure
        harness.close
      end
    end

    it "E12 闲置触发：未达 window 但全部会话闲置达 idle_after 且存在未巩固消息时触发" do
      harness = M113ConsolidatorHarness.new(window: 50, idle_after: "30m")
      begin
        session = "agent:main:acc:email:peer"
        harness.touch(session)
        harness.consolidator.scan_once.should eq(0)
        harness.append(session, "user", "only one message")
        harness.consolidator.scan_once.should eq(0)
        harness.providers["main"].calls.size.should eq(0)

        harness.now = harness.now + 31.minutes
        harness.consolidator.scan_once.should eq(1)
        harness.providers["main"].calls.size.should eq(1)
        File.read(harness.memory_file).should eq("new memory")
        File.read(harness.memory_file("main", "USER.md")).should eq("new user")
        payload = JSON.parse(harness.ledger.last.payload).as_h
        payload["messages"].as_i.should eq(1)
      ensure
        harness.close
      end
    end

    it "E13 provider 归属：双 Agent 各自绑定 provider 只收到自己的会话消息" do
      harness = M113ConsolidatorHarness.new(window: 1, agent_ids: ["main", "writer"])
      begin
        main_session = "agent:main:acc:email:peer-main"
        writer_session = "agent:writer:acc:email:peer-writer"
        harness.touch(main_session, "main")
        harness.touch(writer_session, "writer")
        harness.consolidator.scan_once.should eq(0)
        harness.append(main_session, "user", "main-only transcript")
        harness.append(writer_session, "user", "writer-only transcript")

        harness.consolidator.scan_once.should eq(2)
        harness.providers["main"].calls.size.should eq(1)
        harness.providers["writer"].calls.size.should eq(1)
        main_prompt = harness.providers["main"].calls.first.last.content
        writer_prompt = harness.providers["writer"].calls.first.last.content
        main_prompt.should contain("main-only transcript")
        main_prompt.should_not contain("writer-only transcript")
        writer_prompt.should contain("writer-only transcript")
        writer_prompt.should_not contain("main-only transcript")
        File.read(harness.memory_file("main")).should eq("new memory")
        File.read(harness.memory_file("writer")).should eq("new memory")
      ensure
        harness.close
      end
    end

    it "E14 失败语义：模型失败/空输出/超限/非法输出保留旧文件与游标，不自动重试，新消息可再触发" do
      ["provider_failed", "empty_output", "output_too_large", "invalid_output"].each do |reason|
        harness = M113ConsolidatorHarness.new(window: 1)
        begin
          harness.write_memory(memory: "old memory", user: "old user")
          session = "agent:main:acc:email:peer"
          harness.touch(session)
          harness.consolidator.scan_once.should eq(0)
          first = harness.append(session, "user", "secret batch content")
          harness.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
            case reason
            when "provider_failed"
              ::Sebas::Providers::Completion.error("provider boom")
            when "empty_output"
              ::Sebas::Providers::Completion.new("", nil)
            when "output_too_large"
              ::Sebas::Providers::Completion.new(
                %({"memory":"#{"x" * 33_000}","user":"u"}), nil)
            else
              ::Sebas::Providers::Completion.new("not a structured output", nil)
            end
          }
          harness.consolidator.scan_once.should eq(0)
          harness.providers["main"].calls.size.should eq(1)
          File.read(harness.memory_file).should eq("old memory")
          File.read(harness.memory_file("main", "USER.md")).should eq("old user")
          harness.store.memo_get(harness.consolidator.cursor_key("main")).should eq("0")
          failed = harness.ledger
          failed.size.should eq(1)
          failed[0].kind.should eq("memory.consolidation_failed")
          payload = JSON.parse(failed[0].payload).as_h
          payload["reason"].as_s.should eq(reason)
          failed[0].payload.should_not contain("secret batch content")
          failed[0].payload.should_not contain("provider boom")

          harness.consolidator.scan_once.should eq(0)
          harness.providers["main"].calls.size.should eq(1)

          harness.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
            ::Sebas::Providers::Completion.new(
              %({"memory":"new memory","user":"new user"}), nil)
          }
          latest = harness.append(session, "user", "new message after failure")
          harness.consolidator.scan_once.should eq(1)
          harness.providers["main"].calls.size.should eq(2)
          File.read(harness.memory_file).should eq("new memory")
          harness.store.memo_get(harness.consolidator.cursor_key("main")).should eq(latest.to_s)
          latest.should be > first
          harness.ledger.last.kind.should eq("memory.consolidated")
        ensure
          harness.close
        end
      end
    end

    it "E14 写回失败：保留旧 MEMORY/USER 原样、游标不推进并记 write_failed 账本" do
      harness = M113ConsolidatorHarness.new(window: 1)
      begin
        harness.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        harness.touch(session)
        harness.consolidator.scan_once.should eq(0)
        harness.append(session, "user", "write failure trigger")
        memory_path = harness.memory_file("main", "MEMORY.md")
        user_path = harness.memory_file("main", "USER.md")
        harness.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          {% if flag?(:windows) %}
            File.chmod(user_path, 0o444)
          {% else %}
            File.chmod(user_path.parent, 0o555)
          {% end %}
          ::Sebas::Providers::Completion.new(
            %({"memory":"new memory","user":"new user"}), nil)
        }
        begin
          harness.consolidator.scan_once.should eq(0)
          File.read(memory_path).should eq("old memory")
          File.read(user_path).should eq("old user")
          harness.store.memo_get(harness.consolidator.cursor_key("main")).should eq("0")
          failed = harness.ledger
          failed.size.should eq(1)
          failed[0].kind.should eq("memory.consolidation_failed")
          JSON.parse(failed[0].payload).as_h["reason"].as_s.should eq("write_failed")
          failed[0].payload.should_not contain("write failure trigger")
        ensure
          {% if flag?(:windows) %}
            File.chmod(user_path, 0o644) if File.exists?(user_path)
          {% else %}
            File.chmod(user_path.parent, 0o755) if Dir.exists?(user_path.parent)
          {% end %}
        end
      ensure
        harness.close
      end
    end

    it "E15/No-Go 手改保护：模型调用期间文件被改则放弃写回、记 fingerprint_changed 账本且游标不推进" do
      harness = M113ConsolidatorHarness.new(window: 1)
      begin
        harness.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        harness.touch(session)
        harness.consolidator.scan_once.should eq(0)
        harness.append(session, "user", "trigger")
        memory_path = harness.memory_file("main", "MEMORY.md")
        harness.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          File.write(memory_path, "human edit during consolidation")
          ::Sebas::Providers::Completion.new(
            %({"memory":"model memory","user":"model user"}), nil)
        }
        harness.consolidator.scan_once.should eq(0)
        File.read(memory_path).should eq("human edit during consolidation")
        File.read(harness.memory_file("main", "USER.md")).should eq("old user")
        payload = JSON.parse(harness.ledger.first.payload).as_h
        payload["reason"].as_s.should eq("fingerprint_changed")
        harness.store.memo_get(harness.consolidator.cursor_key("main")).should eq("0")
      ensure
        harness.close
      end
    end

    it "E16 USER 过滤：敏感行不写入、账本只报条数与类别、不回显内容" do
      harness = M113ConsolidatorHarness.new(window: 1)
      begin
        harness.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        harness.touch(session)
        harness.consolidator.scan_once.should eq(0)
        harness.append(session, "user", "trigger")
        harness.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          user = "safe line\napi_key=secret-value\ncontact 13800138000\nsafe two"
          ::Sebas::Providers::Completion.new(
            {"memory" => "new memory", "user" => user}.to_json, nil)
        }
        harness.consolidator.scan_once.should eq(1)
        content = File.read(harness.memory_file("main", "USER.md"))
        content.should contain("safe line")
        content.should contain("safe two")
        content.should_not contain("api_key")
        content.should_not contain("secret-value")
        content.should_not contain("13800138000")
        row = harness.ledger.last
        row.kind.should eq("memory.consolidated")
        payload = JSON.parse(row.payload).as_h
        payload["user_filtered"].as_i.should eq(2)
        categories = payload["user_filtered_categories"].as_a.map(&.as_s)
        categories.should contain("credential")
        categories.should contain("contact")
        row.payload.should_not contain("secret-value")
        row.payload.should_not contain("13800138000")
      ensure
        harness.close
      end
    end

    it "E17 管理面 memory.*：IPC 与 HTTP 四命令同形、写保护、过滤、409 与账本" do
      M113Acc.with_dual do |ipc, http, store, dir|
        mem = ::Sebas::Agents::Memory::Store.new(dir / "agents" / "main")
        mem.write_soul("# main soul\n")
        mem.write_memory("old memory\n")
        mem.write_note("2026-12-23", "day before\n")
        mem.write_note("2026-12-24", "today note\n")
        ::Sebas::Agents::Memory::Notes.sync_agent(store, dir / "agents", "main").should eq(2)

        ipc_list = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.list",
          M113Acc.agent_params("main"))
        http_list = M113Acc.http_request(http, "GET", "/api/v1/memory.list?agent_id=main")
        ipc_list["ok"].as_bool.should be_true
        http_list.status_code.should eq(200)
        JSON.parse(http_list.body).should eq(ipc_list["payload"])
        layers = ipc_list["payload"]["layers"].as_h
        layers.keys.sort!.should eq(%w[history memory note soul user])
        layers["soul"]["exists"].as_bool.should be_true
        layers["user"]["exists"].as_bool.should be_false
        layers["user"]["mtime"].raw.should be_nil
        layers["note"]["count"].as_i64.should eq(2)
        ipc_list["payload"]["notes"].as_a.map(&.["date"].as_s).should eq(["2026-12-24", "2026-12-23"])

        ipc_read = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.read",
          {"agent_id" => JSON::Any.new("main"), "layer" => JSON::Any.new("memory")})
        http_read = M113Acc.http_request(http, "GET", "/api/v1/memory.read?agent_id=main&layer=memory")
        ipc_read["ok"].as_bool.should be_true
        http_read.status_code.should eq(200)
        JSON.parse(http_read.body).should eq(ipc_read["payload"])
        ipc_read["payload"]["content"].as_s.should eq("old memory\n")
        ipc_read["payload"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest("old memory\n"))

        write_params = M113Acc.write_params("main", "memory", "new memory\n")
        ipc_write = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.write", write_params)
        http_write = M113Acc.http_request(http, "POST", "/api/v1/memory.write", write_params.to_json)
        ipc_write["ok"].as_bool.should be_true
        http_write.status_code.should eq(200)
        JSON.parse(http_write.body).should eq(ipc_write["payload"])
        File.read(dir / "agents" / "main" / "MEMORY.md").should eq("new memory\n")

        ipc_status = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.status",
          M113Acc.agent_params("main"))
        http_status = M113Acc.http_request(http, "GET", "/api/v1/memory.status?agent_id=main")
        ipc_status["ok"].as_bool.should be_true
        http_status.status_code.should eq(200)
        JSON.parse(http_status.body).should eq(ipc_status["payload"])
        status = ipc_status["payload"]
        status["inject"]["soul"].as_i64.should eq(1234)
        status["consolidate"]["window"].as_i64.should eq(3)
        status["indexed_notes"].as_i64.should eq(2)

        note_params = M113Acc.write_params("main", "note", "note via http\n", date: "2026-12-24")
        note_res = M113Acc.http_request(http, "POST", "/api/v1/memory.write", note_params.to_json)
        note_res.status_code.should eq(200)
        note_payload = JSON.parse(note_res.body)
        note_payload["indexed"].as_bool.should be_true
        note_payload["date"].as_s.should eq("2026-12-24")
        store.search_memory("note", kind: "note", owner_agent: "main")
          .map(&.key).should eq(["main:2026-12-24"])

        soul_params = M113Acc.write_params("main", "soul", "forged soul")
        ipc_soul = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.write", soul_params)
        http_soul = M113Acc.http_request(http, "POST", "/api/v1/memory.write", soul_params.to_json)
        ipc_soul["ok"].as_bool.should be_false
        ipc_soul["status"].as_i.should eq(403)
        http_soul.status_code.should eq(403)
        JSON.parse(http_soul.body)["error"].as_s.should eq(ipc_soul["error"].as_s)
        File.read(dir / "agents" / "main" / "SOUL.md").should eq("# main soul\n")

        history_params = M113Acc.write_params("main", "history", "forged history")
        ipc_history = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.write", history_params)
        http_history = M113Acc.http_request(http, "POST", "/api/v1/memory.write", history_params.to_json)
        ipc_history["ok"].as_bool.should be_false
        ipc_history["status"].as_i.should eq(403)
        http_history.status_code.should eq(403)
        File.exists?(dir / "agents" / "main" / "HISTORY.md").should be_false

        user_params = M113Acc.write_params(
          "main", "user", "safe preference\napi_key=secret-value\ncontact 13800138000\n")
        user_res = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.write", user_params)
        user_res["ok"].as_bool.should be_true
        receipt = user_res["payload"]
        receipt["filtered"].as_i.should eq(2)
        categories = receipt["filtered_categories"].as_a.map(&.as_s)
        categories.should contain("credential")
        categories.should contain("contact")
        receipt.to_json.should_not contain("secret-value")
        receipt.to_json.should_not contain("13800138000")
        user_content = File.read(dir / "agents" / "main" / "USER.md")
        user_content.should contain("safe preference")
        user_content.should_not contain("secret-value")
        user_content.should_not contain("13800138000")

        rows = store.ledger_replay("memory:main").select { |row| row.kind == "memory.written" }
        rows.size.should eq(4)
        rows.each do |row|
          row.payload.should_not contain("new memory")
          row.payload.should_not contain("note via http")
          row.payload.should_not contain("secret-value")
        end

        mem.write_memory("manual edit\n")
        sha = Digest::SHA256.hexdigest("manual edit\n")
        conflict = M113Acc.write_params("main", "memory", "from admin\n",
          expected_sha256: "0" * 64)
        ipc_conflict = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.write", conflict)
        http_conflict = M113Acc.http_request(http, "POST", "/api/v1/memory.write", conflict.to_json)
        ipc_conflict["ok"].as_bool.should be_false
        ipc_conflict["status"].as_i.should eq(409)
        http_conflict.status_code.should eq(409)
        JSON.parse(http_conflict.body)["error"].as_s.should eq(ipc_conflict["error"].as_s)
        File.read(dir / "agents" / "main" / "MEMORY.md").should eq("manual edit\n")
        matching = M113Acc.write_params("main", "memory", "from admin\n", expected_sha256: sha)
        matching_res = M113Acc.ipc_request(ipc.port, "tok-m113", "memory.write", matching)
        matching_res["ok"].as_bool.should be_true
        matching_res["payload"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest("from admin\n"))

        ["memory.list?agent_id=main", "memory.read?agent_id=main&layer=memory",
         "memory.status?agent_id=main"].each do |suffix|
          response = M113Acc.http_request(http, "GET", "/api/v1/#{suffix}", token: nil)
          response.status_code.should eq(401)
        end
        write_no_token = M113Acc.http_request(
          http, "POST", "/api/v1/memory.write",
          M113Acc.write_params("main", "memory", "x").to_json, token: nil)
        write_no_token.status_code.should eq(401)
      end
    end
  end
end
