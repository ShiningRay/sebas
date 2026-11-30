path = "spec/admin/commitment_admin_spec.cr"
src = File.read(path)

src.sub!(<<-'OLD', <<-'NEW')
      begin
        # 匿名客户端：读可用，写被拒（未认证）——raw socket 带错 token（TUI
        # Client 的 token 固定取自 discovery 同源，无注入口）
        anon = TCPSocket.new("127.0.0.1", server.port)
        anon.sync = true
        anon.read_timeout = 3.seconds
        anon.puts({type: "hello", protocol: "sebas.ipc", version: 1,
                   caps: [] of String, token: "wrong-token"}.to_json)
        anon.gets # hello_ack
        read = JSON.parse(anon.gets.not_nil!)
        read["type"].as_s.should eq("commitments.list")
OLD
      begin
        # 匿名客户端：读可用，写被拒（未认证）——raw socket 带错 token（TUI
        # Client 的 token 固定取自 discovery 同源，无注入口）
        anon = TCPSocket.new("127.0.0.1", server.port)
        anon.sync = true
        anon.read_timeout = 3.seconds
        anon.puts({type: "hello", protocol: "sebas.ipc", version: 1,
                   caps: [] of String, token: "wrong-token"}.to_json)
        anon.gets # hello_ack
        anon.puts({type: "commitments.list", id: "r1"}.to_json)
        read = JSON.parse(anon.gets.not_nil!)
        read["id"].as_s.should eq("r1")
OLD

src.sub!(<<-'OLD', <<-'NEW')
        denied = anon.request("commitments.create", {"outcome" => JSON::Any.new("x")}).should_not be_nil
        denied["ok"].as_bool.should be_false
        denied["error"].as_s.should contain("authenticated")
OLD
        anon.puts({type: "commitments.create", id: "r2", outcome: "x"}.to_json)
        denied = JSON.parse(anon.gets.not_nil!)
        denied["ok"].as_bool.should be_false
        denied["error"].as_s.should contain("authenticated")
OLD

src.sub!(<<-'OLD', <<-'NEW')
        created = authed.request("commitments.create", {"outcome" => JSON::Any.new("写周报")}).should_not be_nil
        created["ok"].as_bool.should be_true
        JSON.parse(created["payload"]["commitment"].as_s)["outcome"].as_s.should eq("写报").should be_true rescue nil
        JSON.parse(created["payload"]["commitment"].as_s)["outcome"].as_s.should eq("写周报")
        anon.close
        authed.close
OLD
        created = authed.request("commitments.create", {"outcome" => JSON::Any.new("写周报")}).should_not be_nil
        created["ok"].as_bool.should be_true
        row = JSON.parse(created["payload"]["commitment"].as_s)
        row["outcome"].as_s.should eq("写周报")
        anon.close
        authed.close
OLD

src.sub!(<<-'OLD', <<-'NEW')
      server = Admin::HTTP::Server.new(Channels::Registry.new, tap, "127.0.0.1", 0,
        "token", "secret-token")
      server.commitment_admin = admin
      server.listen
OLD
      server = Admin::HTTP::Server.new(Channels::Registry.new, tap, "127.0.0.1", 0,
        "token", "secret-token") { {} of String => JSON::Any }
      server.commitment_admin = admin
      server.listen
OLD
File.write(path, src)
puts "spec fixed"
