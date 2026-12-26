require "spec"
require "json"
require "../../src/admin/ipc/session_query"

module Sebas
  describe "sessions.list kind=notice 词表（M12.6-WP2 #1066 E5）" do
    it "KINDS 含 notice，包含与排除过滤均可解析" do
      Admin::IPC::SessionFilterParser::KINDS.should contain("notice")
      included = Admin::IPC::SessionFilterParser.parse(
        JSON.parse(%("notice")), "kind", Admin::IPC::SessionFilterParser::KINDS
      )
      included.should_not be_nil
      if included_filter = included
        included_filter.includes.should eq(["notice"])
        included_filter.excludes.should be_empty
      end
      excluded = Admin::IPC::SessionFilterParser.parse(
        JSON.parse(%("!notice")), "kind", Admin::IPC::SessionFilterParser::KINDS
      )
      excluded.should_not be_nil
      if excluded_filter = excluded
        excluded_filter.includes.should be_nil
        excluded_filter.excludes.should eq(["notice"])
      end
    end
  end
end
