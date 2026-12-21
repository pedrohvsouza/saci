ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "json"
require "../src/saci"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

private def measure(label : String, n : Int32, warmup : Int32? = nil, &)
  iterations = QUICK ? [n // 2, 1].max : n
  warming = warmup || iterations
  warming.times { yield }
  GC.collect
  before = GC.stats.total_bytes
  iterations.times { yield }
  bytes = (GC.stats.total_bytes - before).to_f64 / iterations

  best_ops = 0.0
  3.times do
    t0 = Time.instant
    iterations.times { yield }
    elapsed = Time.instant - t0
    ops = iterations.to_f64 / elapsed.total_seconds
    best_ops = ops if ops > best_ops
  end
  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [label, bytes, best_ops]
end

# -- Serializer ---------------------------------------------------------------

class BenchJsonAuthor
  getter id : Int64
  getter name : String

  def initialize(@id : Int64, @name : String)
  end
end

class BenchJsonComment
  getter id : Int64
  getter body : String

  def initialize(@id : Int64, @body : String)
  end
end

class BenchJsonPost
  getter id : Int64
  getter title : String
  getter status : String
  getter views : Int64
  getter active : Bool
  getter published_at : Time?
  getter created_at : Time?
  getter tags : Array(String)
  getter metadata : Hash(String, String)
  getter comments : Array(BenchJsonComment)
  getter author : BenchJsonAuthor?

  def initialize(
    @id : Int64,
    @title : String,
    @status : String,
    @views : Int64,
    @active : Bool,
    @published_at : Time?,
    @created_at : Time?,
    @tags : Array(String),
    @metadata : Hash(String, String),
    @comments : Array(BenchJsonComment),
    @author : BenchJsonAuthor?,
  )
  end
end

class BenchJsonAuthorSerializer < Saci::Serializer(BenchJsonAuthor)
  attributes :id, :name
end

class BenchJsonCommentSerializer < Saci::Serializer(BenchJsonComment)
  attributes :id, :body
end

class BenchJsonPostSerializer < Saci::Serializer(BenchJsonPost)
  attributes :id, :title, :status, :views, :active, :published_at, :created_at, :tags, :metadata
  attribute(:headline) { "#{object.title}: #{object.status}" }
  has_many :comments, serializer: BenchJsonCommentSerializer
  has_one :author, serializer: BenchJsonAuthorSerializer
end

BENCH_JSON_NOW    = Time.utc(2026, 1, 2, 3, 4, 5)
BENCH_JSON_AUTHOR = BenchJsonAuthor.new(7_i64, "Ada Lovelace")
BENCH_JSON_POST   = BenchJsonPost.new(
  1_i64, "Hello \"world\"", "published", 42_i64, true,
  BENCH_JSON_NOW, BENCH_JSON_NOW,
  ["crystal", "json"], {"source" => "bench", "lang" => "cr"},
  [
    BenchJsonComment.new(1_i64, "First comment"),
    BenchJsonComment.new(2_i64, "Second comment"),
  ],
  BENCH_JSON_AUTHOR,
)
BENCH_JSON_POSTS = Array.new(100) do |i|
  BenchJsonPost.new(
    i.to_i64 + 1, "Post #{i}", i.even? ? "published" : "draft", i.to_i64 * 3, i.even?,
    i.even? ? BENCH_JSON_NOW : nil, BENCH_JSON_NOW,
    ["crystal"], {"source" => "bench"},
    [BenchJsonComment.new(i.to_i64 * 2 + 1, "Body #{i}")],
    i.even? ? BENCH_JSON_AUTHOR : nil,
  )
end

# -- Render json: -------------------------------------------------------------

class BenchJsonModel < Saci::Record::Base
  table "bench_json_models"
  column id : Int64, primary: true
  column title : String
  column body : String
  column status : String
  column views : Int64
  column active : Bool
  column published_at : Time
  column created_at : Time
end

class BenchJsonModelSerializer < Saci::Serializer(BenchJsonModel)
  attributes :id, :title, :body, :status, :views, :active, :published_at, :created_at
  attribute(:headline) { "#{object.title}: #{object.status}" }
end

BENCH_JSON_MODEL = BenchJsonModel.new(
  id: 1_i64, title: "Hello \"world\"", body: "Body text", status: "published",
  views: 42_i64, active: true, published_at: BENCH_JSON_NOW, created_at: BENCH_JSON_NOW,
)
BENCH_JSON_MODELS = Array.new(100) do |i|
  BenchJsonModel.new(
    id: i.to_i64 + 1, title: "Post #{i}", body: "Body #{i}",
    status: i.even? ? "published" : "draft", views: i.to_i64 * 3, active: i.even?,
    published_at: BENCH_JSON_NOW, created_at: BENCH_JSON_NOW,
  )
end

class BenchJsonSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

class BenchJsonRenderController < Saci::Controller
  def show_model
    render json: BENCH_JSON_MODEL
  end

  def show_collection
    render json: BenchJsonModelSerializer.collection(BENCH_JSON_MODELS, root: true)
  end
end

# -- Session / JWT / Audit / Cable -------------------------------------------

BENCH_JSON_SESSION_STORE = Saci::SessionStore::CookieStore.new
BENCH_JSON_SESSION_DATA  = {
  "user_id" => JSON::Any.new(42_i64),
  "name"    => JSON::Any.new("Ada Lovelace"),
  "admin"   => JSON::Any.new(true),
  "theme"   => JSON::Any.new("dark"),
  "visits"  => JSON::Any.new(17_i64),
  "token"   => JSON::Any.new("abcdef0123456789abcdef0123456789"),
  "meta"    => JSON::Any.new({"source" => JSON::Any.new("bench"), "flags" => JSON::Any.new(["a", "b"].map { |v| JSON::Any.new(v) })}),
} of String => JSON::Any
BENCH_JSON_SESSION_PAYLOAD = BENCH_JSON_SESSION_STORE.commit("", BENCH_JSON_SESSION_DATA)

BENCH_JSON_JWT_KEY     = "bench-secret-key"
BENCH_JSON_JWT_PAYLOAD = {
  "sub"   => "42",
  "iss"   => "saci",
  "iat"   => 1_700_000_000_i64,
  "admin" => true,
  "name"  => "Ada Lovelace",
  "roles" => ["editor", "admin"],
}
BENCH_JSON_JWT_TOKEN = Saci::JWT.encode(BENCH_JSON_JWT_PAYLOAD, BENCH_JSON_JWT_KEY)

class BenchJsonAuditPost < Saci::Record::Base
  table "bench_json_posts"
  column id : Int64, primary: true
  column title : String
  column status : String
end

BENCH_JSON_AUDIT_DB      = "/tmp/opencode/saci_json_bench_#{Process.pid}.db"
File.delete(BENCH_JSON_AUDIT_DB) if File.exists?(BENCH_JSON_AUDIT_DB)
Saci::Record.connect("sqlite3://#{BENCH_JSON_AUDIT_DB}")
Saci.log_queries = false
Saci::Audit.ensure_schema!
Saci::Record.connection.exec("CREATE TABLE bench_json_posts (id INTEGER PRIMARY KEY, title TEXT, status TEXT)")
BENCH_JSON_AUDIT_POST = BenchJsonAuditPost.new(id: 1_i64, title: "Hello", status: "draft")
BENCH_JSON_AUDIT_CHANGES = {
  "title"  => JSON::Any.new({"before" => JSON::Any.new("Old"), "after" => JSON::Any.new("New")}),
  "status" => JSON::Any.new({"before" => JSON::Any.new("draft"), "after" => JSON::Any.new("published")}),
} of String => JSON::Any
BENCH_JSON_AUDIT_META = {
  "source"     => JSON::Any.new("bench"),
  "request_id" => JSON::Any.new("req-0123456789"),
} of String => JSON::Any
Saci::Audit.with_context(user_id: 7_i64, tenant_id: 9_i64, metadata: BENCH_JSON_AUDIT_META) do
  Saci::Audit.record(BENCH_JSON_AUDIT_POST, "update", BENCH_JSON_AUDIT_CHANGES)
end
BENCH_JSON_AUDIT_ID    = Saci::Audit.latest_for(BENCH_JSON_AUDIT_POST).not_nil!.id
BENCH_JSON_AUDIT_ENTRY = Saci::Audit::Entry.new(
  BENCH_JSON_AUDIT_ID, "BenchJsonAuditPost", 1_i64, "update",
  BENCH_JSON_AUDIT_CHANGES, 7_i64, 9_i64, BENCH_JSON_AUDIT_META, BENCH_JSON_NOW,
)

BENCH_JSON_CABLE_SERVER  = Saci::Cable::Server.new
BENCH_JSON_CABLE_PAYLOAD = {
  event:   "ping",
  seq:     42_i64,
  user:    "ada",
  message: "hello \"cable\"",
  tags:    ["a", "b"],
}

# -- Measure ------------------------------------------------------------------

serializer_sink = nil
measure("serializer.one", 20_000, 2_000) do
  serializer_sink = BenchJsonPostSerializer.new(BENCH_JSON_POST).to_json
end
raise "serializer.one empty" if serializer_sink.nil? || serializer_sink.empty?

measure("serializer.options", 20_000, 2_000) do
  serializer_sink = BenchJsonPostSerializer.new(
    BENCH_JSON_POST,
    only: [:id, :title, :status, :headline, :comments, :author],
    except: [:status],
    include: [:comments, :author],
    root: "post",
    key_transform: :camel,
  ).to_json
end
raise "serializer.options empty" if serializer_sink.nil? || serializer_sink.empty?

measure("serializer.100", 500, 50) do
  serializer_sink = BenchJsonPostSerializer.collection(BENCH_JSON_POSTS, root: true).to_json
end
raise "serializer.100 empty" if serializer_sink.nil? || serializer_sink.empty?

def bench_render_setup(action : Symbol)
  response = HTTP::Server::Response.new(BenchJsonSink.new)
  request = HTTP::Request.new("GET", "/bench")
  context = HTTP::Server::Context.new(request, response)
  controller = BenchJsonRenderController.new(context, Saci::Params.new, action)
  {controller, response}
end

render_controller, render_response = bench_render_setup(:show_model)
measure("render.json.model", 20_000, 2_000) do
  render_response.reset
  render_controller.show_model
  render_response.close
end

render_controller_collection, render_response_collection = bench_render_setup(:show_collection)
measure("render.json.collection", 500, 50) do
  render_response_collection.reset
  render_controller_collection.show_collection
  render_response_collection.close
end

measure("session.cookie.write", 5_000, 500) do
  BENCH_JSON_SESSION_STORE.commit("", BENCH_JSON_SESSION_DATA)
end
measure("session.cookie.read", 5_000, 500) do
  BENCH_JSON_SESSION_STORE.load(BENCH_JSON_SESSION_PAYLOAD)
end

measure("jwt.encode", 10_000, 1_000) do
  Saci::JWT.encode(BENCH_JSON_JWT_PAYLOAD, BENCH_JSON_JWT_KEY)
end
measure("jwt.decode", 10_000, 1_000) do
  Saci::JWT.decode(BENCH_JSON_JWT_TOKEN, BENCH_JSON_JWT_KEY)
end

measure("audit.record", 500, 50) do
  Saci::Audit.record(BENCH_JSON_AUDIT_POST, "update", BENCH_JSON_AUDIT_CHANGES)
end
measure("audit.entry_to_json", 20_000, 2_000) do
  BENCH_JSON_AUDIT_ENTRY.to_json
end

measure("cable.broadcast_payload", 20_000, 2_000) do
  BENCH_JSON_CABLE_SERVER.broadcast("bench:room", BENCH_JSON_CABLE_PAYLOAD)
end

File.delete(BENCH_JSON_AUDIT_DB) if File.exists?(BENCH_JSON_AUDIT_DB)
