require "../backdrop/line"
require "../metrics_state"
require "./box"
require "./text"

# 指标栏 widget（M7.5-WP4 #454）。
#
# 折叠时占一行：`ctx / ttft / tok/s / cache` 四项 + 状态后缀；展开时追加模型、
# 轮次与最近 5 次均值三行。窄终端只留吞吐，保证不挤掉对话与输入框。
module Sebas
  module Admin
    module TUI
      module Widget
        module MetricsBar
          extend self

          # 低于这个宽度只显示吞吐，其余字段让位给对话区
          MIN_WIDTH = 48
          # 展开态的行数（折叠 1 行）
          EXPANDED_ROWS = 3

          # 渲染当前指标；没有任何会话时不占行（返回空数组）
          def render(metrics : LlmMetrics?, width : Int32) : Array(Backdrop::Line)
            return [] of Backdrop::Line if metrics.nil? || width <= 0
            lines = [summary(metrics, width)]
            lines.concat(detail(metrics, width)) if metrics.expanded?
            lines
          end

          # 折叠态：一行摘要
          def summary(metrics : LlmMetrics, width : Int32) : Backdrop::Line
            body =
              if width < MIN_WIDTH
                " ⚡ #{rate(metrics.tokens_per_second)} "
              elsif code = metrics.error_code
                " ⚡ 失败 #{code} · [Ctrl-L] 详情 "
              elsif !metrics.any_data? && !metrics.active?
                " ⚡ 指标 n/a · 等待首个请求 · [Ctrl-L] 详情 "
              else
                " ⚡ ctx #{tokens(metrics.context_tokens)} · " \
                "ttft #{duration(metrics.ttft_ms)} · " \
                "#{rate(metrics.tokens_per_second)} · " \
                "cache #{percent(metrics.cache_hit_rate)}" \
                "#{suffix(metrics)} "
              end
            Backdrop::Line.tone(Text.truncate(Backdrop::Line.plain(body), width).text,
              tone(metrics))
          end

          # 展开态：模型与轮次、最近 5 次均值、操作提示
          def detail(metrics : LlmMetrics, width : Int32) : Array(Backdrop::Line)
            model = metrics.model || "n/a"
            provider = metrics.provider || "n/a"
            first = "   模型 #{model} · provider #{provider} · 轮次 #{metrics.round} · " \
                    "输出 #{tokens(metrics.output_tokens)} tok"
            if metrics.retry_count > 0 || metrics.fallback_count > 0
              first += " · 重试 #{metrics.retry_count} · 备用 #{metrics.fallback_count}"
            end
            second = "   最近 #{metrics.recent_samples} 次 · " \
                     "ttft #{duration(metrics.recent_ttft_ms)} · " \
                     "#{rate(metrics.recent_tokens_per_second)} · " \
                     "cache #{percent(metrics.recent_cache_hit_rate)}"
            third = "   [Ctrl-L] 收起 · 快照对账#{metrics.reconciled? ? "已应用" : "未应用"}"
            [first, second, third].map do |text|
              Backdrop::Line.tone(Text.truncate(Backdrop::Line.plain(text), width).text,
                Backdrop::Tone::Muted)
            end
          end

          # 状态后缀：进行中 / 陈旧 / 失败，互斥
          private def suffix(metrics : LlmMetrics) : String
            if metrics.active?
              " · 进行中"
            elsif code = metrics.error_code
              " · 失败 #{code}"
            elsif metrics.stale?
              " · stale"
            else
              ""
            end
          end

          private def tone(metrics : LlmMetrics) : Backdrop::Tone
            return Backdrop::Tone::Error if metrics.error_code
            return Backdrop::Tone::Accent if metrics.active?
            return Backdrop::Tone::Muted if metrics.stale? || !metrics.any_data?
            Backdrop::Tone::Default
          end

          # `n/a` 与格式化放一起：缺失值一律 `n/a`，不折叠成 0
          def duration(value : Int64?) : String
            return "n/a" if value.nil?
            return "#{value}ms" if value < 1_000
            "%.1fs" % (value / 1_000.0)
          end

          def duration(value : Float64?) : String
            return "n/a" if value.nil?
            duration(value.round.to_i64)
          end

          def rate(value : Float64?) : String
            return "n/a" if value.nil?
            "%.1f tok/s" % value
          end

          def percent(value : Float64?) : String
            return "n/a" if value.nil?
            "%.0f%%" % (value * 100)
          end

          def tokens(value : Int64?) : String
            return "n/a" if value.nil?
            return value.to_s if value < 1_000
            "%.1fk" % (value / 1_000.0)
          end

          def tokens(value : Int32?) : String
            tokens(value.try(&.to_i64))
          end
        end
      end
    end
  end
end
