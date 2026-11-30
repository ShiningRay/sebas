path = "spec/orchestration/cron_wake_regression_spec.cr"
src = File.read(path)
src = src.gsub(<<-'OLD') do
      # 三个 pass：首扫 base+6（触发 base+5）、重叠扫 base+7（base+5 已 claim
      # 不重）、推进扫 base+12（触发 base+10 新 slot，不漏）
      fire.call(base + 6.minutes)
      fire.call(base + 7.minutes)
      fire.call(base + 12.minutes)

      ids = cw_fired_ids(store, "wf-overlap")
      ids.size.should eq(2) # base+5 与 base+10 各一次，重叠 pass 不重复
      bad = ids.reject(/^run:wf-overlap:cron:\d{13}$/)
      bad.should eq([] of String) # 口径等价旧 cron:<wf>:<next_at_ms>（毫秒段）
      ids.should contain("run:wf-overlap:cron:#{(base + 5.minutes).to_unix_ms}")
      ids.should contain("run:wf-overlap:cron:#{(base + 10.minutes).to_unix_ms}")
OLD
      # 三个 pass：首扫 base+6（边界分钟 base 本身是合法实例——starts_at 即
      # 展开窗下界、含端点——触发 base 与 base+5）、重叠扫 base+7（两者均已
      # claim 不重）、推进扫 base+12（触发 base+10 新 slot，不漏）
      fire.call(base + 6.minutes)
      fire.call(base + 7.minutes)
      fire.call(base + 12.minutes)

      ids = cw_fired_ids(store, "wf-overlap")
      ids.size.should eq(3) # base / base+5 / base+10 各恰一次，重叠 pass 不重复
      ids.all?(/^run:wf-overlap:cron:\d{13}$/).should be_true # 口径等价旧 cron:<wf>:<next_at_ms>（毫秒段）
      ids.should contain("run:wf-overlap:cron:#{base.to_unix_ms}")
      ids.should contain("run:wf-overlap:cron:#{(base + 5.minutes).to_unix_ms}")
      ids.should contain("run:wf-overlap:cron:#{(base + 10.minutes).to_unix_ms}")
OLD
File.write(path, src)
puts "ok"
