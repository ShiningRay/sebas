require "spec"
require "../../src/sessions/scheduling/envelope"

module Sebas
  describe "scheduling 保留 source notice（M12.6-WP2 #1066 E5）" do
    it "RESERVED_SOURCES 含 notice；reserved_source? 为真且不是可注入源" do
      Sessions::Scheduling::RESERVED_SOURCES.should contain("notice")
      Sessions::Scheduling.reserved_source?("notice").should be_true
      Sessions::Scheduling.injectable_source?("notice").should be_false
    end
  end
end
