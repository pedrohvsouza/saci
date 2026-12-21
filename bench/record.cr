require "../src/saci"

class BenchParent < Saci::Record::Base
  column id : Int64, primary: true
  column name : String

  has_many :children, class_name: "BenchChild", foreign_key: "bench_parent_id"
end

class BenchChild < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column views : Int64
  column published : Bool
  column bench_parent_id : Int64

  belongs_to :bench_parent
end

DB_PATH = "/tmp/opencode/saci_record_bench_#{Process.pid}.db"
File.delete(DB_PATH) if File.exists?(DB_PATH)

Saci::Record.connect("sqlite3://#{DB_PATH}")
Saci.log_queries = false
conn = Saci::Record.connection
conn.exec("CREATE TABLE bench_parents (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
conn.exec(<<-SQL)
  CREATE TABLE bench_childs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    title TEXT,
    views INTEGER,
    published INTEGER,
    bench_parent_id INTEGER
  )
  SQL

conn.transaction do |tx|
  c = tx.connection
  100.times do |p|
    c.exec("INSERT INTO bench_parents (id, name) VALUES (?, ?)", p + 1, "parent-#{p}")
  end
  1000.times do |i|
    c.exec(
      "INSERT INTO bench_childs (id, title, views, published, bench_parent_id) VALUES (?, ?, ?, ?, ?)",
      i + 1, "child-#{i}", i * 3, i.even? ? 1 : 0, (i % 100) + 1
    )
  end
end

def measure(name, iterations, warmup = 5, &)
  warmup.times { yield }
  GC.collect
  before = GC.stats.total_bytes
  started = Time.instant
  iterations.times { yield }
  elapsed = Time.instant - started
  bytes = (GC.stats.total_bytes - before).to_f / iterations
  ops = iterations / elapsed.total_seconds
  puts "#{name.ljust(24)} #{bytes.round(1).to_s.rjust(12)} bytes/op #{ops.round(1).to_s.rjust(12)} ops/s (#{iterations} iters)"
end

puts "Saci Record benchmark (SQLite in-memory-ish, #{DB_PATH})"

# 1. Build a 5-call query chain without executing it.
chain_sink = nil
measure("build_5_call_chain", 20_000, 100) do
  chain_sink = BenchChild.where(published: true)
    .where("views > ?", 10)
    .order(:views, :desc)
    .limit(20)
    .offset(5)
end
raise "chain missing" unless chain_sink

# 2. where + order + limit(20).to_a over 1k rows.
rows_sink = nil
measure("where_order_limit_to_a", 300, 10) do
  rows_sink = BenchChild.where(published: true).order(:views, :desc).limit(20).to_a
end
raise "rows missing" if rows_sink.nil? || rows_sink.size > 20

# 3. find by id (1000 lookups per scenario iteration).
find_sink = nil
measure("find_by_id_x1000", 20, 2) do
  1000.times do |i|
    find_sink = BenchChild.find((i % 1000) + 1)
  end
end
raise "find missing" unless find_sink

# 4. includes a has_many over 100 parents.
include_sink = nil
measure("includes_has_many_100", 60, 5) do
  include_sink = BenchParent.includes(:children).to_a
end
raise "include missing" if include_sink.nil? || include_sink.size != 100

# 5. update of one attribute.
record = BenchChild.find(1)
value = 0
measure("update_one_attribute", 400, 10) do
  value = (value + 1) % 1_000_000
  record.update_attribute(:views, value)
end

File.delete(DB_PATH) if File.exists?(DB_PATH)
