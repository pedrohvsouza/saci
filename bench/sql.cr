ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4

require "../src/saci"

class BenchSqlAccount < Saci::Record::Base
  table "bench_sql_accounts"
  column id : Int64, primary: true
  column email : String
  column name : String
  column age : Int64
  column active : Bool
  timestamps
end

DB_PATH = "/tmp/opencode/saci_sql_bench_#{Process.pid}.db"
File.delete(DB_PATH) if File.exists?(DB_PATH)
Saci::Record.connect("sqlite3://#{DB_PATH}")
Saci.log_queries = false
conn = Saci::Record.connection.as(DB::Database)
conn.exec(<<-SQL)
  CREATE TABLE bench_sql_accounts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    email TEXT,
    name TEXT,
    age INTEGER,
    active INTEGER,
    created_at TEXT,
    updated_at TEXT
  )
  SQL
conn.exec("CREATE INDEX idx_bench_sql_accounts_email ON bench_sql_accounts (email)")
conn.exec("CREATE INDEX idx_bench_sql_accounts_active_age ON bench_sql_accounts (active, age)")

conn.transaction do |tx|
  c = tx.connection
  1000.times do |i|
    c.exec(
      "INSERT INTO bench_sql_accounts (id, email, name, age, active, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      i + 1, "user#{i}@example.com", "User #{i}", i % 90, i.even? ? 1 : 0, "2026-01-01T00:00:00Z", "2026-01-01T00:00:00Z"
    )
  end
end

def measure(name : String, iterations : Int32, warmup : Int32 = 10, &)
  warmup.times { yield }
  GC.collect
  before = GC.stats.total_bytes
  started = Time.instant
  iterations.times { yield }
  elapsed = Time.instant - started
  bytes = (GC.stats.total_bytes - before).to_f / iterations
  ops = iterations / elapsed.total_seconds
  puts "#{name}\tbytes/op=#{bytes}\tops/s=#{ops}"
end

# Building only (SQL generation, no execution).
measure("build find(id)", 20_000, 100) do
  BenchSqlAccount.where(id: 42_i64).limit(1).to_sql
end
measure("build where.order.limit", 20_000, 100) do
  BenchSqlAccount.where(active: true).order(:age).limit(20).to_sql
end
measure("build count where", 20_000, 100) do
  BenchSqlAccount.where(active: true).to_sql
end
measure("build exists? where", 20_000, 100) do
  BenchSqlAccount.where(email: "user42@example.com").to_sql
end
measure("build find_by(email)", 20_000, 100) do
  BenchSqlAccount.where(email: "user42@example.com").limit(1).to_sql
end

# Full execution.
measure("exec find(id)", 2_000, 50) do
  BenchSqlAccount.find(42_i64)
end
measure("exec where.order.limit.to_a", 500, 20) do
  BenchSqlAccount.where(active: true).order(:age).limit(20).to_a
end
measure("exec where.count", 2_000, 50) do
  BenchSqlAccount.where(active: true).count
end
measure("exec exists?", 2_000, 50) do
  BenchSqlAccount.where(email: "user42@example.com").exists?
end
measure("exec find_by(email)", 2_000, 50) do
  BenchSqlAccount.find_by(email: "user42@example.com")
end

record = BenchSqlAccount.find(1_i64)
seq = 0
measure("exec update one attribute", 1_000, 20) do
  seq += 1
  record.update(name: "User #{seq % 1000}")
end
create_seq = 0
measure("exec create", 500, 10) do
  create_seq += 1
  BenchSqlAccount.create(email: "new#{create_seq}@example.com", name: "New", age: 20_i64, active: true)
end
File.delete(DB_PATH) if File.exists?(DB_PATH)
