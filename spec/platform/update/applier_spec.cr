require "spec"
require "file_utils"
require "../../../src/platform/update/applier"

WP4A_UPD = ::Sebas::Platform::Update

class WP4FakeStager < ::Sebas::Platform::Update::Stager
  def initialize(@outcome : ::Sebas::Platform::Update::Stager::Outcome)
    super(Path[Dir.tempdir])
  end

  def apply(allow_major : Bool = false, allow_prerelease : Bool = false) : ::Sebas::Platform::Update::Stager::Outcome
    @outcome
  end
end

module Sebas
  module Platform
    module Update
      describe "update applier (M13-WP4 #1144, §9 / E15)" do
        it "no-op reports up_to_date without requesting drain" do
          calls = 0
          stager = WP4FakeStager.new(Stager::Outcome.new(:no_op, nil, nil))
          outcome = Applier.new(stager, -> { calls += 1; true }).apply
          outcome.status.should eq(::Sebas::Platform::Update::Applier::Status::UpToDate)
          outcome.target_version.should be_nil
          calls.should eq(0)
        end

        it "applied requests drain; reports staged when drain unavailable and draining when requested" do
          stager = WP4FakeStager.new(Stager::Outcome.new(:applied, nil, "sha"))
          staged = Applier.new(stager, -> { false }).apply
          staged.status.should eq(::Sebas::Platform::Update::Applier::Status::Staged)
          draining = Applier.new(stager, -> { true }).apply
          draining.status.should eq(::Sebas::Platform::Update::Applier::Status::Draining)
        end
      end
    end
  end
end
