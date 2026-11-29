require "db"
require "sqlite3"
require "../../log"

module Sebas
  module Platform
    module Store
      # 单个 schema 版本：version 严格升序且唯一；statements 为单语句数组
      # （crystal-sqlite3 prepared statement 一次只接受一条语句，逐条 exec）。
      # baseline_snapshot 仅 v1 基线快照置 true：基线的 CREATE 已含全部列，
      # 其后的存量补列 ALTER 在新库/已补库撞 duplicate column 属预期幂等跳过。
      record Migration, version : Int32, statements : Array(String), baseline_snapshot : Bool = false

      # Schema 迁移器（M5.1-WP1；契约 time-semantics-storage.md §6）：
      # 版本承载 SQLite `PRAGMA user_version`（0=未初始化）。启动时读当前版本，
      # 依序应用 (当前版本, 列表尾版本] 的迁移。每个版本严格单事务执行：
      # BEGIN → 逐条语句 → 写新 user_version → COMMIT；任一步失败整体 ROLLBACK——
      # 结构变更与版本号要么一起提交、要么一起回滚，半途崩溃不留脏态、
      # 重启不重放已提交语句。新库（0）按序跑全部迁移直达最新；存量库零手工动作。
      # 幂等：版本已最新时为 no-op。版本列表只追加，禁改已发布版本的语句（§6.6）。
      module SchemaMigrator
        # 应用全部待执行迁移，返回实际应用的版本号（供日志与 spec 断言）。
        # migrations 参数供 spec 注入失败点与构造自定义版本列；生产调用
        # `SchemaMigrator.migrate(db)` 走仓库常量 `MIGRATIONS`（声明于 store.cr）。
        def self.migrate(db : ::DB::Database, migrations : Array(Migration) = MIGRATIONS) : Array(Int32)
          validate!(migrations)
          current = current_version(db)
          applied = [] of Int32
          migrations.each do |migration|
            next unless migration.version > current
            apply_one(db, migration)
            applied << migration.version
          end
          applied
        end

        # 单版本迁移：BEGIN → 逐条语句 → 写新 user_version → COMMIT。
        # 用 checkout + 显式 begin_transaction 管理，不用 db.transaction——
        # crystal-db 把 tx.commit 放在 ensure（db 0.15.0 begin_transaction.cr），
        # COMMIT 自身抛错（如 SQLITE_BUSY / 提交期约束违约）不会走 rescue 回滚
        # 分支，事务对象滞留连接上：后续语句会在未决事务里执行，同连接读到
        # 未提交版本号，重试迁移可能被错误跳过。故提交失败须显式回滚再抛
        # （#346 review minor）。
        private def self.apply_one(db : ::DB::Database, migration : Migration) : Nil
          connection = db.checkout
          begin
            tx = connection.begin_transaction
            begin
              migration.statements.each do |sql|
                connection.exec(sql)
              rescue ex : ::SQLite3::Exception
                # duplicate column 容忍收窄到基线快照的 ALTER TABLE 补列：v1 的
                # CREATE 已含全部列，其后的补列 ALTER 在新库/已补库撞 duplicate
                # column 属预期幂等跳过（与旧 initialize 内联迁移同口径）。
                # 其余任何语句的 duplicate column（如 CREATE TABLE 重复列定义、
                # 后续版本的 ALTER）都是结构缺陷，照常抛出触发整体回滚——
                # 吞掉会让版本号照推而结构缺口永不可修复（#346 review major）。
                is_column_alters = migration.baseline_snapshot &&
                                   sql.lstrip.upcase.starts_with?("ALTER TABLE")
                raise ex unless is_column_alters && ex.message.to_s.includes?("duplicate column")
              end
              # PRAGMA 赋值不支持绑定参数；version 是代码内 Int32，内插无注入面
              connection.exec("PRAGMA user_version = #{migration.version}")
              tx.commit
            rescue e
              begin
                tx.rollback unless tx.closed?
              rescue ex
                # 回滚失败不掩盖原始错误，降级告警留痕后仍抛原始错误
                Sebas::Log.warn { "schema v#{migration.version} 回滚也失败: #{ex.message}" }
              end
              raise e
            end
          ensure
            connection.release
          end
        end

        # 当前 schema 版本（0 = 未初始化）
        def self.current_version(db : ::DB::Database) : Int32
          db.scalar("PRAGMA user_version").as(Int64).to_i32
        end

        # fail-closed：版本必须为正整数、严格升序且唯一——重复或乱序是计划错误，
        # 不静默兜底。校验先于任何写入，坏列表不产生半迁移状态。
        private def self.validate!(migrations : Array(Migration)) : Nil
          raise StoreError.new("迁移列表为空") if migrations.empty?
          migrations.each_with_index do |migration, index|
            raise StoreError.new("迁移版本必须为正整数：#{migration.version}") unless migration.version.positive?
            next if index.zero?
            previous = migrations[index - 1]
            unless migration.version > previous.version
              raise StoreError.new("迁移版本必须严格升序且唯一：#{previous.version} → #{migration.version}")
            end
          end
        end
      end
    end
  end
end
