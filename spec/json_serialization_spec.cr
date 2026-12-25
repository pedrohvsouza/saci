require "spec"
require "../src/saci"
require "../src/saci/audit"
require "./support/spec_tmp"

class JsonSpecRecord < Saci::Record::Base
  table "json_spec_records"

  column id : Int64, primary: true
  column title : String
  column body : String
  column views : Int64
  column rating : Float64
  column active : Bool
  column published_at : Time
  column tags : Array(String)
  column scores : Array(Int64)
  column metadata : Hash(String, String)
  column blob : Bytes
end

class JsonSpecAuthor
  getter id : Int64
  getter name : String

  def initialize(@id : Int64, @name : String)
  end
end

class JsonSpecComment
  getter id : Int64
  getter body : String

  def initialize(@id : Int64, @body : String)
  end
end

class JsonSpecPost
  getter id : Int64
  getter title : String
  getter status : String
  getter views : Int64
  getter active : Bool
  getter published_at : Time?
  getter created_at : Time?
  getter tags : Array(String)
  getter metadata : Hash(String, String)
  getter payload : JSON::Any
  getter comments : Array(JsonSpecComment)
  getter author : JsonSpecAuthor?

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
    @payload : JSON::Any,
    @comments : Array(JsonSpecComment),
    @author : JsonSpecAuthor?,
  )
  end
end

class JsonSpecPlainPost
  getter id : Int64
  getter title : String
  getter comments : Array(JsonSpecRecord)
  getter author : JsonSpecRecord?

  def initialize(@id : Int64, @title : String, @comments : Array(JsonSpecRecord), @author : JsonSpecRecord?)
  end
end

class JsonSpecPostList
  include Enumerable(JsonSpecPost)

  def initialize(@posts : Array(JsonSpecPost))
  end

  def each(& : JsonSpecPost ->) : Nil
    @posts.each { |post| yield post }
  end
end

class JsonSpecAuthorSerializer < Saci::Serializer(JsonSpecAuthor)
  attributes :id, :name
end

class JsonSpecCommentSerializer < Saci::Serializer(JsonSpecComment)
  attributes :id, :body
end

class JsonSpecPostSerializer < Saci::Serializer(JsonSpecPost)
  attributes :id, :title, :status, :views, :active, :published_at, :created_at, :tags, :metadata, :payload
  attribute(:headline) { "#{object.title}: #{object.status}" }
  has_many :comments, serializer: JsonSpecCommentSerializer
  has_one :author, serializer: JsonSpecAuthorSerializer
end

class JsonSpecPlainPostSerializer < Saci::Serializer(JsonSpecPlainPost)
  attributes :id, :title
  has_many :comments
  has_one :author
end

class JsonSpecBaseSerializer < Saci::Serializer(JsonSpecPost)
  attributes :id, :title
  root "post"
  key_transform :camel_upper
end

class JsonSpecChildSerializer < JsonSpecBaseSerializer
  attributes :status
  attribute(:summary) { "#{object.title}!" }
end

class JsonSpecConcurrentSerializer < Saci::Serializer(JsonSpecPost)
  attributes :id, :title
  attribute(:summary) { "#{object.title}!" }
end

JSON_SPEC_NOW = Time.utc(2026, 1, 2, 3, 4, 5)

def json_spec_record(id : Int64 = 1_i64, blank : Bool = false) : JsonSpecRecord
  JsonSpecRecord.new(
    id: id,
    title: "Hello \"world\"\n\t\\/ção",
    body: blank ? nil : "Body text",
    views: 42_i64,
    rating: 1.5,
    active: true,
    published_at: blank ? nil : JSON_SPEC_NOW,
    tags: ["a", "b"],
    scores: [1_i64, 2_i64],
    metadata: {"k" => "v"},
    blob: Bytes[0_u8, 127_u8, 255_u8],
  )
end

def json_spec_post(id : Int64 = 1_i64, orphan : Bool = false) : JsonSpecPost
  JsonSpecPost.new(
    id,
    "Hello \"world\"\n\t\\/ção",
    "published",
    42_i64,
    true,
    orphan ? nil : JSON_SPEC_NOW,
    JSON_SPEC_NOW,
    ["crystal", "json"],
    {"source" => "spec", "lang" => "cr"},
    JSON::Any.new({"nested" => JSON::Any.new([JSON::Any.new(1_i64), JSON::Any.new(nil), JSON::Any.new(true)])}),
    [
      JsonSpecComment.new(1_i64, "First \"comment\""),
      JsonSpecComment.new(2_i64, "Second comment"),
    ],
    orphan ? nil : JsonSpecAuthor.new(7_i64, "Ada Lovelace"),
  )
end

JSON_SPEC_RECORD          = json_spec_record
JSON_SPEC_RECORD_BLANK    = json_spec_record(2_i64, blank: true)
JSON_SPEC_POST            = json_spec_post
JSON_SPEC_POST_ORPHAN     = json_spec_post(2_i64, orphan: true)
JSON_SPEC_POSTS           = [JSON_SPEC_POST, JSON_SPEC_POST_ORPHAN]
JSON_SPEC_POST_SERIALIZER = JsonSpecPostSerializer.new(JSON_SPEC_POST)

private def assert_write_value(value)
  expected = Saci::Serializer.dump(value).to_json
  actual = String.build do |io|
    JSON.build(io) do |json|
      Saci::Serializer.write_value(json, value)
    end
  end
  actual.should eq(expected)
end

describe "Saci::Serializer JSON writer" do
  it "matches as_json byte-for-byte for every option combination" do
    post = JSON_SPEC_POST
    only_sets : Array(Array(Symbol) | Array(String) | Nil) = [nil, [:id, :title, :headline, :comments, :author] of Symbol, [] of Symbol, ["id", "title", "headline", "comments", "author"] of String]
    except_sets : Array(Array(Symbol) | Array(String) | Nil) = [nil, [:status, :comments] of Symbol, [] of Symbol, ["status"] of String]
    include_sets : Array(Array(Symbol) | Array(String) | Nil) = [nil, [:comments] of Symbol, [:author] of Symbol, [] of Symbol, ["comments", "author"] of String]
    roots : Array(String | Symbol | Bool | Nil) = [nil, false, true, "post", :post]
    transforms : Array(Symbol?) = [nil, :snake, :camel, :camel_upper, :pascal]

    only_sets.each do |only|
      except_sets.each do |except|
        include_sets.each do |include_set|
          roots.each do |root|
            transforms.each do |key_transform|
              serializer = JsonSpecPostSerializer.new(
                post,
                only: only,
                except: except,
                include: include_set,
                root: root,
                key_transform: key_transform,
              )
              expected = serializer.as_json.to_json
              serializer.to_json.should eq(expected)
              io = IO::Memory.new
              JSON.build(io) do |json|
                serializer.to_json(json)
              end
              io.to_s.should eq(expected)
            end
          end
        end
      end
    end
  end

  it "matches as_json for association fallbacks, inheritance and nil records" do
    plain = JsonSpecPlainPost.new(
      9_i64, "Plain",
      [json_spec_record(1_i64), json_spec_record(2_i64, blank: true)],
      json_spec_record(3_i64),
    )
    plain_serializer = JsonSpecPlainPostSerializer.new(plain)
    plain_serializer.to_json.should eq(plain_serializer.as_json.to_json)

    orphan_plain = JsonSpecPlainPost.new(10_i64, "Orphan", [] of JsonSpecRecord, nil)
    orphan_serializer = JsonSpecPlainPostSerializer.new(orphan_plain)
    orphan_serializer.to_json.should eq(orphan_serializer.as_json.to_json)

    child = JsonSpecChildSerializer.new(JSON_SPEC_POST)
    child.to_json.should eq(child.as_json.to_json)
    child.as_json.to_json.should contain("\"Summary\"")
    child.to_json.should contain("\"Summary\"")

    orphan = JsonSpecPostSerializer.new(JSON_SPEC_POST_ORPHAN)
    orphan.to_json.should eq(orphan.as_json.to_json)
    orphan.to_json.should contain("\"author\":null")
  end

  it "writes collections byte-for-byte for every option combination" do
    only_sets : Array(Array(Symbol) | Array(String) | Nil) = [nil, [:id, :title, :headline, :comments, :author] of Symbol, [] of Symbol, ["id", "title"] of String]
    except_sets : Array(Array(Symbol) | Array(String) | Nil) = [nil, [:status, :comments] of Symbol, [] of Symbol, ["status"] of String]
    include_sets : Array(Array(Symbol) | Array(String) | Nil) = [nil, [:comments] of Symbol, [:author] of Symbol, [] of Symbol, ["comments", "author"] of String]
    roots : Array(String | Symbol | Bool | Nil) = [nil, false, true, "posts", :posts]
    transforms : Array(Symbol?) = [nil, :snake, :camel, :camel_upper, :pascal]

    only_sets.each do |only|
      except_sets.each do |except|
        include_sets.each do |include_set|
          roots.each do |root|
            transforms.each do |key_transform|
              options = {
                only:          only,
                except:        except,
                include:       include_set,
                root:          root,
                key_transform: key_transform,
              }
              collection = JsonSpecPostSerializer.collection(JSON_SPEC_POSTS, **options)
              expected = collection.as_json.to_json
              collection.to_json.should eq(expected)
              io = IO::Memory.new
              JSON.build(io) do |json|
                collection.to_json(json)
              end
              io.to_s.should eq(expected)
              collection.size.should eq(2)
              collection.empty?.should be_false
            end
          end
        end
      end
    end

    empty = JsonSpecPostSerializer.collection([] of JsonSpecPost, root: true)
    empty.to_json.should eq(empty.as_json.to_json)
    empty.size.should eq(0)
    empty.empty?.should be_true
    built_items = JsonSpecPostSerializer.collection(JSON_SPEC_POSTS, only: [:id]).items
    built_items.should eq(JSON_SPEC_POSTS.map { |post| JsonSpecPostSerializer.new(post, only: [:id]).as_json })
  end

  it "writes records and serializer values byte-compatibly" do
    [JSON_SPEC_RECORD, JSON_SPEC_RECORD_BLANK].each do |record|
      expected = record.as_json.to_json
      record.to_json.should eq(expected)
      io = IO::Memory.new
      JSON.build(io) do |json|
        record.to_json(json)
      end
      io.to_s.should eq(expected)
    end

    assert_write_value(nil)
    assert_write_value("quote\"\\\n\t\u0001\u007f ção")
    assert_write_value(true)
    assert_write_value(false)
    assert_write_value(42_i64)
    assert_write_value(-7_i32)
    assert_write_value(1.5_f64)
    assert_write_value(0.1_f32)
    assert_write_value(JSON_SPEC_NOW)
    assert_write_value(JSON_SPEC_NOW.in(Time::Location.fixed(7200)))
    assert_write_value(Bytes[0_u8, 127_u8, 255_u8])
    assert_write_value(["a", "b"])
    assert_write_value([1_i64, 2_i64])
    assert_write_value([1.5_f64])
    assert_write_value({"k" => "v"})
    assert_write_value({:sym => "v"})
    assert_write_value(JSON::Any.new({"a" => JSON::Any.new([JSON::Any.new(1_i64), JSON::Any.new(nil), JSON::Any.new(true)])}))
    assert_write_value(JSON_SPEC_RECORD)
    assert_write_value(BigDecimal.new("12.34"))
    assert_write_value(UUID.new("ba714f86-cac6-42c7-8956-bcf5105e1b81"))
  end

  it "caches member metadata and transformed keys across renders" do
    members = JsonSpecPostSerializer.__saci_serializer_members
    JsonSpecPostSerializer.__saci_serializer_members.should be(members)
    created_at = members.find { |member| member.name == "created_at" }.not_nil!
    created_at.camel.should eq("createdAt")
    created_at.pascal.should eq("CreatedAt")

    child_members = JsonSpecChildSerializer.__saci_serializer_members.map(&.name)
    child_members.should eq(["id", "title", "status", "summary"])

    camel = JsonSpecPostSerializer.new(JSON_SPEC_POST, key_transform: :camel)
    parsed = JSON.parse(camel.to_json)
    parsed["createdAt"].as_s.should eq("2026-01-02T03:04:05Z")
    parsed["comments"].as_a.first["body"].as_s.should eq("First \"comment\"")
    parsed["author"]["name"].as_s.should eq("Ada Lovelace")
  end

  it "reuses default options and preserves filtered option getters" do
    first = JsonSpecPostSerializer.new(JSON_SPEC_POST)
    second = JsonSpecPostSerializer.new(JSON_SPEC_POST)
    first.options.should be(second.options)
    first.options.only.should be_nil
    first.options.except.should be_nil
    first.options.includes.should be_nil

    rooted = first.options.with_root("post")
    rooted.root.should eq("post")
    rooted.only.should be_nil

    filtered = JsonSpecPostSerializer.new(
      JSON_SPEC_POST,
      only: [:id, :title],
      except: [:title],
      include: [:comments],
      root: false,
      key_transform: :pascal,
    )
    filtered.options.only.should eq(Set{"id", "title"})
    filtered.options.except.should eq(Set{"title"})
    filtered.options.includes.should eq(Set{"comments"})
    filtered.options.key_transform.should eq(:pascal)
    JSON.parse(filtered.to_json).as_h.keys.should eq(["Id"])

    empty_only = JsonSpecPostSerializer.new(JSON_SPEC_POST, only: [] of Symbol)
    empty_only.to_json.should eq("{}")
  end

  it "serializes non-array enumerables and reuses array inputs in collections" do
    list = JsonSpecPostList.new(JSON_SPEC_POSTS)
    from_list = JsonSpecPostSerializer.collection(list, root: true)
    from_array = JsonSpecPostSerializer.collection(JSON_SPEC_POSTS, root: true)
    from_list.to_json.should eq(from_array.to_json)
    from_list.items.should eq(from_array.items)
    from_list.size.should eq(2)
  end

  it "builds member caches safely across fibers" do
    expected = JsonSpecConcurrentSerializer.new(JSON_SPEC_POST).to_json
    channel = Channel(String).new
    8.times do
      spawn do
        channel.send(JsonSpecConcurrentSerializer.new(JSON_SPEC_POST).to_json)
      end
    end
    8.times do
      channel.receive.should eq(expected)
    end
  end
end

class JsonSpecRenderController < Saci::Controller
  def show_record
    render json: JSON_SPEC_RECORD
  end

  def show_serializer
    render json: JSON_SPEC_POST_SERIALIZER
  end

  def show_collection
    render json: JsonSpecPostSerializer.collection(JSON_SPEC_POSTS, root: true, only: [:id, :title, :comments])
  end

  def show_hash
    render json: {ok: true, list: [1_i64, "x", nil, true], nested: {"a" => 1.5}}
  end

  def show_status
    render json: {created: true}, status: :created, location: "/x", content_type: "application/vnd.api+json"
  end

  def show_string
    render text: render_to_string(json: JSON_SPEC_POST_SERIALIZER)
  end
end

private def json_spec_render(action : Symbol) : {String, HTTP::Server::Response}
  io = IO::Memory.new
  request = HTTP::Request.new("GET", "/json")
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  controller = JsonSpecRenderController.new(context, Saci::Params.new, action)
  case action
  when :show_record     then controller.show_record
  when :show_serializer then controller.show_serializer
  when :show_collection then controller.show_collection
  when :show_hash       then controller.show_hash
  when :show_status     then controller.show_status
  when :show_string     then controller.show_string
  else                       raise "unknown action"
  end
  response.close
  raw = io.to_s
  body = raw.split("\r\n\r\n", 2).last
  {body, response}
end

describe "render json:" do
  it "renders models, serializers, collections and hashes byte-identically" do
    body, response = json_spec_render(:show_record)
    expected = JSON_SPEC_RECORD.as_json.to_json
    body.should eq(expected)
    response.headers["Content-Length"].should eq(expected.bytesize.to_s)
    response.headers["Transfer-Encoding"]?.should be_nil
    response.headers["Content-Type"].should eq("application/json; charset=utf-8")

    body, response = json_spec_render(:show_serializer)
    expected = JSON_SPEC_POST_SERIALIZER.as_json.to_json
    body.should eq(expected)
    response.headers["Content-Length"].should eq(expected.bytesize.to_s)

    body, response = json_spec_render(:show_collection)
    expected_collection = JsonSpecPostSerializer.collection(JSON_SPEC_POSTS, root: true, only: [:id, :title, :comments])
    expected = expected_collection.as_json.to_json
    body.should eq(expected)
    response.headers["Content-Length"].should eq(expected.bytesize.to_s)
    response.headers["Transfer-Encoding"]?.should be_nil

    body, response = json_spec_render(:show_hash)
    expected = %({"ok":true,"list":[1,"x",null,true],"nested":{"a":1.5}})
    body.should eq(expected)
    response.headers["Content-Length"].should eq(expected.bytesize.to_s)

    body, response = json_spec_render(:show_status)
    body.should eq(%({"created":true}))
    response.status_code.should eq(201)
    response.headers["Content-Type"].should eq("application/vnd.api+json")
    response.headers["Location"].should eq("/x")

    body, response = json_spec_render(:show_string)
    body.should eq(JSON_SPEC_POST_SERIALIZER.as_json.to_json)
    response.headers["Content-Type"].should eq("text/plain; charset=utf-8")
  end
end

private JSON_SPEC_WIRE_SECRET = "json-wire-spec-secret"

private def with_json_spec_secret(&)
  old_secret = ENV["SECRET_KEY_BASE"]?
  old_encrypt = Saci::Session.encrypt
  begin
    ENV["SECRET_KEY_BASE"] = JSON_SPEC_WIRE_SECRET
    yield
  ensure
    Saci::Session.encrypt = old_encrypt
    if old_secret
      ENV["SECRET_KEY_BASE"] = old_secret
    else
      ENV.delete("SECRET_KEY_BASE")
    end
  end
end

JSON_SPEC_SESSION_DATA = {
  "user_id" => JSON::Any.new(42_i64),
  "name"    => JSON::Any.new("Ada"),
  "admin"   => JSON::Any.new(true),
} of String => JSON::Any
JSON_SPEC_SESSION_SIGNED    = "eyJ1c2VyX2lkIjo0MiwibmFtZSI6IkFkYSIsImFkbWluIjp0cnVlfQ--e8c21b493fecd272ff483aa174f4cfbd9ecf63e7da5d74e6205e32093cd753f7"
JSON_SPEC_SESSION_ENCRYPTED = "r1irRn0pONQCTnUi--WQMGFPTyEi2IRLBScSN3aOWNejWYT66aFFXJgsi9EkGHCHKHAVCwCA==--dnyybHUJMXqndXOW8N2ajg=="

describe "CookieStore wire compatibility" do
  it "reads old signed and encrypted fixtures and keeps the signed wire format" do
    with_json_spec_secret do
      store = Saci::SessionStore::CookieStore.new
      Saci::Session.encrypt = false

      loaded = store.load(JSON_SPEC_SESSION_SIGNED)
      loaded.should_not be_nil
      loaded.not_nil!.id.should be_nil
      loaded.not_nil!.data.should eq(JSON_SPEC_SESSION_DATA)
      store.commit("", JSON_SPEC_SESSION_DATA).should eq(JSON_SPEC_SESSION_SIGNED)

      special_data = {
        "quote"  => JSON::Any.new("a\"b\\c\n\u0001"),
        "nested" => JSON::Any.new({
          "flag"  => JSON::Any.new(false),
          "nil"   => JSON::Any.new(nil),
          "float" => JSON::Any.new(1.25),
          "list"  => JSON::Any.new([JSON::Any.new("x"), JSON::Any.new(2_i64)]),
        }),
      } of String => JSON::Any
      signed_special = store.commit("", special_data)
      Saci::Secrets.verify_signed(signed_special).should eq(special_data.to_json)

      Saci::Session.encrypt = true
      encrypted = store.load(JSON_SPEC_SESSION_ENCRYPTED)
      encrypted.should_not be_nil
      encrypted.not_nil!.data.should eq(JSON_SPEC_SESSION_DATA)
    end
  end
end

JSON_SPEC_JWT_TOKEN = "eyJraWQiOiJrMSIsImN0eSI6IkpXVCIsImFsZyI6IkhTMjU2IiwidHlwIjoiSldUIn0.eyJzdWIiOiI0MiIsImlzcyI6InNhY2kiLCJpYXQiOjE3MDAwMDAwMDAsImFkbWluIjp0cnVlLCJuYW1lIjoiQWRhIExvdmVsYWNlIiwicm9sZXMiOlsiZWRpdG9yIiwiYWRtaW4iXSwibWV0YSI6eyJuIjo3LCJmIjoxLjUsIm9rIjp0cnVlLCJub25lIjpudWxsfX0.rGSYI7YnaCIfnp59E6keal9bcRmdwVzUdyYAeticWM0"

describe "JWT wire compatibility" do
  it "reads a fixture written by the old encoder" do
    token = JSON_SPEC_JWT_TOKEN
    decoded = Saci::JWT.decode(token, "json-wire-jwt-secret")
    decoded.should_not be_nil
    payload = decoded.not_nil!
    payload["sub"].as_s.should eq("42")
    payload["iss"].as_s.should eq("saci")
    payload["iat"].as_i64.should eq(1_700_000_000_i64)
    payload["admin"].as_bool.should be_true
    payload["name"].as_s.should eq("Ada Lovelace")
    payload["roles"].as_a.map(&.as_s).should eq(["editor", "admin"])
    payload["meta"]["n"].as_i64.should eq(7_i64)
    payload["meta"]["f"].as_f.should eq(1.5)
    payload["meta"]["ok"].as_bool.should be_true
    payload["meta"]["none"].raw.should be_nil

    with_header = Saci::JWT.decode_with_header(token, "json-wire-jwt-secret")
    with_header.header["kid"].as_s.should eq("k1")
    with_header.header["cty"].as_s.should eq("JWT")
    with_header.header["alg"].as_s.should eq("HS256")
    with_header.header["typ"].as_s.should eq("JWT")

    rebuilt = Saci::JWT.encode(
      {
        "sub"   => "42",
        "iss"   => "saci",
        "iat"   => 1_700_000_000_i64,
        "admin" => true,
        "name"  => "Ada Lovelace",
        "roles" => ["editor", "admin"],
        "meta"  => {"n" => 7, "f" => 1.5, "ok" => true, "none" => nil},
      },
      "json-wire-jwt-secret",
      headers: {"kid" => "k1", "cty" => "JWT"},
    )
    rebuilt.should eq(token)
  end

  it "keeps custom header order and typ semantics" do
    token = Saci::JWT.encode({"x" => 1}, "secret", headers: {"typ" => "custom", "kid" => "k1"})
    header_json = String.new(Saci::JWT.base64url_decode(token.split('.')[0]))
    header_json.should eq(%({"typ":"custom","kid":"k1","alg":"HS256"}))
    Saci::JWT.decode!(token, "secret")["x"].as_i.should eq(1)
  end

  it "encodes every supported value type like JSON::Any did" do
    time = Time.utc(2026, 1, 2, 3, 4, 5)
    token = Saci::JWT.encode(
      {
        "t"      => time,
        "nested" => {"list" => [1_i32, true, nil, "x\"y"]},
        "any"    => JSON::Any.new({"k" => JSON::Any.new(2_i64)}),
      },
      "secret",
    )
    parts = token.split('.')
    parts.size.should eq(3)
    payload_json = String.new(Saci::JWT.base64url_decode(parts[1]))
    payload_json.should eq(%({"t":"2026-01-02T03:04:05Z","nested":{"list":[1,true,null,"x\\"y"]},"any":{"k":2}}))
    Saci::JWT.decode(token, "secret").not_nil!["t"].as_s.should eq("2026-01-02T03:04:05Z")
  end
end

JSON_SPEC_AUDIT_DB            = "#{SPEC_TMP}/json_spec_audit.db"
JSON_SPEC_AUDIT_CHANGES_JSON  = %({"title":{"before":"Old","after":"New"},"views":{"before":1,"after":2},"published_at":{"before":null,"after":"2026-01-02T03:04:05Z"}})
JSON_SPEC_AUDIT_METADATA_JSON = %({"source":"spec","request_id":"req-1"})

describe "Audit wire compatibility" do
  previous_primary : DB::Database? = nil

  before_all do
    previous_primary = Saci::Record.configuration_names.includes?("primary") ? Saci::Record.database("primary") : nil
    File.delete(JSON_SPEC_AUDIT_DB) if File.exists?(JSON_SPEC_AUDIT_DB)
    Saci::Record::Base.connection = DB.open("sqlite3://#{JSON_SPEC_AUDIT_DB}")
    Saci::Audit.ensure_schema!
  end

  after_all do
    Saci::Record::Base.connection.as(DB::Database).close
    previous_primary.try { |db| Saci::Record.assign_primary(db) }
  end

  before_each do
    Saci::Record.connection.exec("DELETE FROM saci_audits")
    Saci::Audit.clear_context!
  end

  it "reads a stored row written by the old code and serializes identically" do
    conn = Saci::Record.connection
    conn.exec(
      "INSERT INTO saci_audits (auditable_type, auditable_id, action, changes, user_id, tenant_id, metadata, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
      "JsonSpecRecord", 1_i64, "update", JSON_SPEC_AUDIT_CHANGES_JSON, 7_i64, 9_i64,
      JSON_SPEC_AUDIT_METADATA_JSON, Saci::Record.to_db(JSON_SPEC_NOW, :sqlite),
    )
    entries = Saci::Audit.for_record("JsonSpecRecord", 1_i64)
    entries.size.should eq(1)
    entry = entries.first
    entry.action.should eq("update")
    entry.changes["title"]["after"].as_s.should eq("New")
    entry.changes["views"]["before"].as_i64.should eq(1_i64)
    entry.changes["published_at"]["after"].as_s.should eq("2026-01-02T03:04:05Z")
    entry.metadata["source"].as_s.should eq("spec")
    entry.created_at.should eq(JSON_SPEC_NOW)
    entry.to_json.should eq(entry.as_json.to_json)

    io = IO::Memory.new
    JSON.build(io) do |json|
      entry.to_json(json)
    end
    io.to_s.should eq(entry.as_json.to_json)

    nil_entry = Saci::Audit::Entry.new(
      2_i64, "JsonSpecRecord", nil, "destroy",
      {} of String => JSON::Any, nil, nil, {} of String => JSON::Any, nil,
    )
    nil_entry.to_json.should eq(nil_entry.as_json.to_json)
  end

  it "writes changes and merged metadata in the old byte format" do
    record = json_spec_record
    changes = {
      "title" => JSON::Any.new({"before" => JSON::Any.new("Old"), "after" => JSON::Any.new("New")}),
      "views" => JSON::Any.new({"before" => JSON::Any.new(1_i64), "after" => JSON::Any.new(2_i64)}),
    } of String => JSON::Any
    ctx_meta = {
      "source" => JSON::Any.new("ctx"),
      "a"      => JSON::Any.new("1"),
    } of String => JSON::Any
    arg_meta = {
      "source" => JSON::Any.new("arg"),
      "b"      => JSON::Any.new("2"),
    } of String => JSON::Any

    Saci::Audit.with_context(user_id: 7_i64, tenant_id: 9_i64, metadata: ctx_meta) do
      Saci::Audit.record(record, "update", changes, arg_meta)
    end
    conn = Saci::Record.connection
    id = conn.query_one("SELECT id FROM saci_audits ORDER BY id DESC LIMIT 1", as: Int64)
    raw_changes = conn.query_one("SELECT changes FROM saci_audits WHERE id = ?", id, as: String)
    raw_metadata = conn.query_one("SELECT metadata FROM saci_audits WHERE id = ?", id, as: String)
    raw_changes.should eq(changes.to_json)
    raw_metadata.should eq(%({"source":"arg","a":"1","b":"2"}))

    Saci::Audit.with_context(metadata: ctx_meta) do
      Saci::Audit.record(record, "update", changes)
    end
    id = conn.query_one("SELECT id FROM saci_audits ORDER BY id DESC LIMIT 1", as: Int64)
    conn.query_one("SELECT metadata FROM saci_audits WHERE id = ?", id, as: String).should eq(ctx_meta.to_json)

    Saci::Audit.with_context do
      Saci::Audit.record(record, "update", changes, arg_meta)
    end
    id = conn.query_one("SELECT id FROM saci_audits ORDER BY id DESC LIMIT 1", as: Int64)
    conn.query_one("SELECT metadata FROM saci_audits WHERE id = ?", id, as: String).should eq(arg_meta.to_json)

    Saci::Audit.with_context(metadata: ctx_meta) do
      Saci::Audit.record(record, "update", changes, {} of String => JSON::Any)
    end
    id = conn.query_one("SELECT id FROM saci_audits ORDER BY id DESC LIMIT 1", as: Int64)
    conn.query_one("SELECT metadata FROM saci_audits WHERE id = ?", id, as: String).should eq(ctx_meta.to_json)

    Saci::Audit.with_context do
      Saci::Audit.record(record, "update", changes)
    end
    id = conn.query_one("SELECT id FROM saci_audits ORDER BY id DESC LIMIT 1", as: Int64)
    conn.query_one?("SELECT metadata FROM saci_audits WHERE id = ?", id, as: String?).should be_nil
  end
end
