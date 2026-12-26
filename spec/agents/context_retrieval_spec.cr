require "spec"
require "file_utils"
require "random/secure"
require "log/spec"
require "../../src/agents/context/bounded_retrieval"
require "../../src/agents/context/memory_retrieval"
require "../../src/platform/store/store"

# M12.7-WP2 #1155（契约 §6 / §11 E6）：有界检索调用次数/超时/结果/缓存上限、
# Q3 失败语义（默认 fail-closed，显式 builtin 回退可见）与日志/诊断脱敏。

private def cret_entry(id : String, content : String = "body") : Sebas::Context::MemoryEntryView
  Sebas::Context::MemoryEntryView.new(id, "fact", content, source: "test")
end

private def cret_ok(entries : Array(Sebas::Context::MemoryEntryView),
                    limits : Sebas::Context::RetrievalLimits,
                    calls : Int32 = 1) : Sebas::Context::RetrievalOutcome
  Sebas::Context::RetrievalOutcome.success(entries, limits, calls_used: calls,
    elapsed_ms: 1_i64, cached: false, truncated: false, cache_entries: 0, cache_bytes: 0)
end

private def cret_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-context-retrieval-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

describe "有界 capability/记忆检索（M12.7-WP2 #1155 E6）" do
  it "E6 限额校验；调用次数上限与缓存命中不重复调用" do
    bad = expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::RetrievalLimits.new(max_calls: -1)
    end
    bad.code.should eq("invalid_input")
    expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::RetrievalLimits.new(timeout: 0.milliseconds)
    end
    expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::RetrievalLimits.new(max_result_entries: 0)
    end

    limits = Sebas::Context::RetrievalLimits.new(
      max_calls: 2, timeout: 1.second, max_cache_entries: 4,
      max_cache_bytes: 4096, max_result_entries: 5, max_query_bytes: 128)
    backend_calls = 0
    retrieval = Sebas::Context::BoundedRetrieval.new(limits) do |query|
      backend_calls += 1
      [cret_entry("mem-#{query}", "body for #{query}")]
    end

    first = retrieval.search("alpha")
    first.ok?.should be_true
    first.cached?.should be_false
    first.status.should eq("ok")
    first.entries.map(&.id).should eq(["mem-alpha"])
    first.calls_used.should eq(1)
    first.diagnostics.call_limit.should eq(2)
    first.diagnostics.result_count.should eq(1)
    first.diagnostics.error_code.should be_nil
    backend_calls.should eq(1)

    cached = retrieval.search("alpha")
    cached.ok?.should be_true
    cached.cached?.should be_true
    cached.status.should eq("cached")
    cached.entries.map(&.id).should eq(["mem-alpha"])
    cached.calls_used.should eq(1)
    backend_calls.should eq(1)
    retrieval.calls_used.should eq(1)

    second = retrieval.search("beta")
    second.ok?.should be_true
    second.cached?.should be_false
    second.calls_used.should eq(2)
    backend_calls.should eq(2)

    exhausted = retrieval.search("gamma")
    exhausted.ok?.should be_false
    exhausted.error_code.should eq("retrieval_calls_exhausted")
    exhausted.entries.should be_empty
    exhausted.calls_used.should eq(2)
    exhausted.diagnostics.error_code.should eq("retrieval_calls_exhausted")
    backend_calls.should eq(2)

    # 调用额度耗尽后缓存命中仍可服务（缓存查先于配额消耗）。
    still_cached = retrieval.search("alpha")
    still_cached.ok?.should be_true
    still_cached.cached?.should be_true
    backend_calls.should eq(2)
  end

  it "E6 结果条数截断、缓存条目/字节上界与查询字节/空查询拒绝" do
    limits = Sebas::Context::RetrievalLimits.new(
      max_calls: 10, timeout: 1.second, max_cache_entries: 2,
      max_cache_bytes: 4096, max_result_entries: 2, max_query_bytes: 64)
    backend_calls = 0
    retrieval = Sebas::Context::BoundedRetrieval.new(limits) do |query|
      backend_calls += 1
      (1..5).map { |i| cret_entry("#{query}-#{i}", "result-#{i}") }
    end

    first = retrieval.search("q1")
    first.ok?.should be_true
    first.entries.size.should eq(2)
    first.entries.map(&.id).should eq(["q1-1", "q1-2"])
    first.truncated?.should be_true
    first.diagnostics.result_count.should eq(2)
    first.diagnostics.truncated?.should be_true

    cached = retrieval.search("q1")
    cached.ok?.should be_true
    cached.cached?.should be_true
    cached.truncated?.should be_true
    backend_calls.should eq(1)

    retrieval.search("q2")
    retrieval.search("q3")
    retrieval.cache_entries.should eq(2)
    retrieval.cache_bytes.should be <= limits.max_cache_bytes
    # q1 已被 FIFO/LRU 淘汰，再次查询需后端调用
    retrieval.search("q1")
    backend_calls.should eq(4)

    invalid = retrieval.search("")
    invalid.ok?.should be_false
    invalid.error_code.should eq("retrieval_invalid_query")
    invalid.calls_used.should eq(retrieval.calls_used)
    too_long = retrieval.search("x" * 65)
    too_long.ok?.should be_false
    too_long.error_code.should eq("retrieval_invalid_query")

    tiny = Sebas::Context::RetrievalLimits.new(
      max_calls: 5, timeout: 1.second, max_cache_entries: 10,
      max_cache_bytes: 32, max_result_entries: 2, max_query_bytes: 64)
    big_calls = 0
    big = Sebas::Context::BoundedRetrieval.new(tiny) do |_query|
      big_calls += 1
      [cret_entry("big", "x" * 100)]
    end
    big.search("large").ok?.should be_true
    big.cache_entries.should eq(0)
    big.cache_bytes.should eq(0)
    big.search("large").ok?.should be_true
    big_calls.should eq(2)
  end

  it "E6 超时上限真实生效、失败不缓存、未配置后端结构化失败" do
    limits = Sebas::Context::RetrievalLimits.new(
      max_calls: 2, timeout: 25.milliseconds, max_cache_entries: 4,
      max_cache_bytes: 1024, max_result_entries: 5, max_query_bytes: 128)
    leak_text = "TIMEOUT-SECRET-BODY"
    query = "timeout secret query #{leak_text}"
    started = Time.instant
    ::Log.capture("sebas.agents.context.retrieval", :warn) do |logs|
      slow = Sebas::Context::BoundedRetrieval.new(limits) do |_q|
        sleep 250.milliseconds
        [cret_entry("late", leak_text)]
      end
      outcome = slow.search(query)
      elapsed = (Time.instant - started).total_milliseconds
      outcome.ok?.should be_false
      outcome.error_code.should eq("retrieval_timeout")
      outcome.entries.should be_empty
      outcome.cached?.should be_false
      outcome.calls_used.should eq(1)
      outcome.diagnostics.error_code.should eq("retrieval_timeout")
      slow.cache_entries.should eq(0)
      elapsed.should be < 200.0
      outcome.diagnostics.to_s.should_not contain(leak_text)
      outcome.inspect.should_not contain(leak_text)
      outcome.inspect.should_not contain(query)
      logs.check(:warn, /code=retrieval_timeout/)
      logs.entry.message.should_not contain(leak_text)
      logs.entry.message.should_not contain(query)
    end

    # 失败尝试计入调用次数，且不写入缓存
    limits2 = Sebas::Context::RetrievalLimits.new(max_calls: 1, timeout: 1.second)
    leak_text2 = "RAISED-SECRET-MESSAGE"
    ::Log.capture("sebas.agents.context.retrieval", :warn) do |logs|
      failing = Sebas::Context::BoundedRetrieval.new(limits2) do |query_value|
        raise Exception.new("backend exploded on #{query_value} #{leak_text2}")
      end
      failed = failing.search("broken #{leak_text2}")
      failed.ok?.should be_false
      failed.error_code.should eq("retrieval_failed")
      failed.entries.should be_empty
      failed.calls_used.should eq(1)
      failed.diagnostics.to_s.should_not contain(leak_text2)
      failing.search("again").error_code.should eq("retrieval_calls_exhausted")
      logs.check(:warn, /code=retrieval_failed/)
      logs.entry.message.should_not contain(leak_text2)
    end

    unconfigured = Sebas::Context::BoundedRetrieval.new(limits)
    none = unconfigured.search("anything")
    none.ok?.should be_false
    none.error_code.should eq("retrieval_unavailable")
    none.entries.should be_empty
    none.calls_used.should eq(0)
  end

  it "E6 Q3 失败策略：默认 fail-closed 不静默回退；显式 builtin 回退可见；回退失败可见" do
    limits = Sebas::Context::RetrievalLimits.new(max_calls: 3, timeout: 1.second)
    failure = Sebas::Context::RetrievalOutcome.failure("retrieval_timeout", limits,
      calls_used: 1, elapsed_ms: 5_i64, cache_entries: 0, cache_bytes: 0)

    fallback_called = false
    closed = Sebas::Context::FailurePolicy.apply(failure, "fail_closed", limits) do
      fallback_called = true
      cret_ok([cret_entry("fallback")], limits)
    end
    closed.ok?.should be_false
    closed.error_code.should eq("retrieval_timeout")
    closed.fallback_used?.should be_false
    closed.entries.should be_empty
    fallback_called.should be_false

    fallback = cret_ok([cret_entry("builtin-mem", "builtin fallback body")], limits, calls: 1)
    rescued = Sebas::Context::FailurePolicy.apply(failure, "builtin", limits) { fallback }
    rescued.ok?.should be_true
    rescued.status.should eq("fallback")
    rescued.fallback_used?.should be_true
    rescued.entries.map(&.id).should eq(["builtin-mem"])
    rescued.error_code.should eq("retrieval_timeout")
    rescued.diagnostics.fallback_used?.should be_true
    rescued.diagnostics.error_code.should eq("retrieval_timeout")
    rescued.diagnostics.calls_used.should eq(2)

    failed_fallback = Sebas::Context::FailurePolicy.apply(failure, "builtin", limits) do
      raise Exception.new("fallback exploded with secret")
    end
    failed_fallback.ok?.should be_false
    failed_fallback.error_code.should eq("fallback_failed")
    failed_fallback.fallback_used?.should be_true
    failed_fallback.diagnostics.fallback_reason.should eq("retrieval_timeout")
    failed_fallback.diagnostics.to_s.should_not contain("secret")

    err = expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::FailurePolicy.apply(failure, "sometimes", limits) { fallback }
    end
    err.code.should eq("invalid_input")
  end

  it "E6 MemoryRetrieval 接真实 FTS5：命中、缓存命中与无命中成功空结果" do
    cret_tmp do |tmp|
      store = Sebas::Platform::Store::Store.new(tmp / "sebas.db")
      begin
        store.index_memory("fact", "main:pref", "Crystal language preference")
        limits = Sebas::Context::RetrievalLimits.new(
          max_calls: 1, timeout: 1.second, max_cache_entries: 2, max_cache_bytes: 1024)
        retrieval = Sebas::Context::MemoryRetrieval.new(store, limits)

        hit = retrieval.search("Crystal")
        hit.ok?.should be_true
        hit.entries.size.should eq(1)
        hit.entries.first.id.should eq("fact:main:pref")
        hit.entries.first.content.should contain("Crystal")
        hit.calls_used.should eq(1)
        retrieval.calls_used.should eq(1)

        cached = retrieval.search("Crystal")
        cached.ok?.should be_true
        cached.cached?.should be_true
        cached.entries.first.id.should eq("fact:main:pref")
        retrieval.calls_used.should eq(1)

        exhausted = retrieval.search("missing")
        exhausted.ok?.should be_false
        exhausted.error_code.should eq("retrieval_calls_exhausted")
      ensure
        store.close
      end
    end
  end
end
