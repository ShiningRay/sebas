# ameba:disable Lint/SpecFilename
require "file_utils"
require "json"
require "log/spec"
require "../../../src/sessions/compaction/context_compactor"
require "../../../src/sessions/compaction/context_compactor_runner"
require "../../../src/sessions/compaction/segment_sealer"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/platform/store/store"

class CcrLegacyCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  getter sessions = [] of String
  getter transcripts = [] of Array(String)
  property summary : String
  property tokens : Int32
  property dropped : Int32
  property fail_message : String? = nil

  def initialize(@summary = "builtin summary", @tokens = 7, @dropped = 0)
  end

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @sessions << session_key
    @transcripts << transcript
    if message = @fail_message
      raise ::Sebas::Sessions::Compaction::CompactionError.new(message)
    end
    ::Sebas::Sessions::Compaction::CompactionResult.new(@summary, @tokens, @dropped)
  end
end

class CcrPluginCompactor < ::Sebas::Context::SessionCompactor
  getter calls = 0
  property summary = "plugin summary"
  property summary_version = "plugin.v1"
  property plugin_id : String? = "plug"
  property plugin_version : String? = "1.0.0"
  property source_ids : Array(String)? = nil
  property source_hash : String? = nil
  property estimated_tokens : Int32? = nil
  property retained : Int32? = nil
  property dropped : Int32? = nil
  property first_retained : String? = nil
  property fail_message : String? = nil
  property block : ::Channel(Nil)? = nil
  getter started = ::Channel(Nil).new(1)

  def compact(input : ::Sebas::Context::SessionCompactorInput) : ::Sebas::Context::SessionCompactorOutput
    @calls += 1
    if blocker = @block
      @started.send(nil)
      blocker.receive
    end
    if message = @fail_message
      raise message
    end
    ids = @source_ids || input.source_message_ids
    total = input.messages.size
    dropped = @dropped || total
    retained = @retained || (total - dropped)
    first = @first_retained
    boundary = ::Sebas::Context::RetentionBoundary.new(first, retained, dropped)
    audit = ::Sebas::Context::CompactionAudit.new(@summary_version, @plugin_id,
      @plugin_version, @estimated_tokens, @source_hash)
    ::Sebas::Context::SessionCompactorOutput.new(@summary, boundary, ids, audit)
  end
end

def ccr_env(& : ::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, String -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-ccr-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  key = "agent:main:acc:email:ccr@example.com"
  begin
    yield store, lifecycle, key
  ensure
    store.close
    FileUtils.rm_rf(dir)
  end
end

def ccr_input(key : String, ids : Array(String), contents : Array(String),
              budget : Int32 = 0) : ::Sebas::Context::SessionCompactorInput
  messages = ids.zip(contents).map do |id, content|
    ::Sebas::Context::TranscriptMessage.new(id, "user", content)
  end
  scope = ::Sebas::Context::TrustedScope.new(key, "main", turn_id: nil)
  ::Sebas::Context::SessionCompactorInput.new(
    ::Sebas::Context::MessageRange.new(messages),
    ::Sebas::Context::TokenBudget.new(max_tokens: budget), scope)
end

def ccr_task(key : String, segment_id : String? = "seg-1",
             anchor : Int64? = 2_i64) : ::Sebas::Context::CompactionTask
  ::Sebas::Context::CompactionTask.new(key, agent_id: "main",
    segment_id: segment_id, anchor: anchor, source: "test")
end

def ccr_plugin_settings(on_error : String = ::Sebas::Context::ON_ERROR_FAIL_CLOSED,
                        budget : Int32 = 0) : ::Sebas::Context::Settings::Resolved
  ::Sebas::Context::Settings::Resolved.new(::Sebas::Context::BUILTIN, "plugin:plug", on_error, budget)
end
