require "spec"
require "file"
require "../src/saci"
require "../src/saci/audit"
require "../src/saci/recurring"
require "../src/saci/geo"
require "./support/spec_tmp"

class CompileLazyPost < Saci::Record::Base
  table "compile_lazy_posts"
  column id : Int64, primary: true
  column title : String
end

class CompileLazyNote < Saci::Record::Base
  table "compile_lazy_notes"
  column id : Int64, primary: true
  column body : String
  column notable_id : Int64
  column notable_type : String

  belongs_to :notable, polymorphic: true
end

module CompileLazyNamespace
  class CompileLazyUniqueEntry < Saci::Record::Base
    table "compile_lazy_entries"
    column id : Int64, primary: true
    column name : String
  end
end

class CompileLazyManualTarget < Saci::Record::Base
  table "compile_lazy_manual_targets"
  column id : Int64, primary: true
  column name : String
end

class CompileLazyBase < Saci::Record::Base
  table "compile_lazy_vehicles"
  column id : Int64, primary: true
  column type : String
  column name : String
end

class CompileLazyCar < CompileLazyBase
end

class CompileLazyCacheModel < Saci::Record::Base
  table "compile_lazy_cache_models"
  column id : Int64, primary: true
  column name : String
end

class CompileLazyVectorModel < Saci::Record::Base
  table "compile_lazy_vector_models"
  column id : Int64, primary: true
  column embedding : Saci::Vector
end

class CompileLazyGeoModel < Saci::Record::Base
  table "compile_lazy_geo_models"
  column id : Int64, primary: true
  column geom : Saci::Geo::Geometry
end

COMPILE_LAZY_DB_PATH = "#{SPEC_TMP}/saci_compile_lazy_spec.db"

private def compile_lazy_db : DB::Database
  Saci::Record::Base.connection.as(DB::Database)
end

describe "lazy model and column registries" do
  before_all do
    File.delete(COMPILE_LAZY_DB_PATH) if File.exists?(COMPILE_LAZY_DB_PATH)
    Saci::Record::Base.connection = DB.open("sqlite3://#{COMPILE_LAZY_DB_PATH}")
    db = compile_lazy_db
    db.exec("CREATE TABLE compile_lazy_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)")
    db.exec("CREATE TABLE compile_lazy_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, notable_id INTEGER, notable_type TEXT)")
    db.exec("CREATE TABLE compile_lazy_entries (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE compile_lazy_manual_targets (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE compile_lazy_vehicles (id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT, name TEXT)")
    db.exec("CREATE TABLE compile_lazy_cache_models (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE compile_lazy_vector_models (id INTEGER PRIMARY KEY AUTOINCREMENT, embedding TEXT)")
    db.exec("CREATE TABLE compile_lazy_geo_models (id INTEGER PRIMARY KEY AUTOINCREMENT, geom BLOB)")
  end

  after_all do
    compile_lazy_db.close
    File.delete(COMPILE_LAZY_DB_PATH) if File.exists?(COMPILE_LAZY_DB_PATH)
  end

  it "resolves polymorphic models by full and short class name" do
    post = CompileLazyPost.create!(title: "hello")
    found = Saci::Record.resolve_polymorphic("CompileLazyPost", post.id)
    found.should be_a(CompileLazyPost)
    found.as(CompileLazyPost).title.should eq("hello")

    entry = CompileLazyNamespace::CompileLazyUniqueEntry.create!(name: "nested")
    short = Saci::Record.resolve_polymorphic("CompileLazyUniqueEntry", entry.id)
    short.should be_a(CompileLazyNamespace::CompileLazyUniqueEntry)
    short.as(CompileLazyNamespace::CompileLazyUniqueEntry).name.should eq("nested")

    many = Saci::Record.resolve_polymorphic_many("CompileLazyPost", [post.id] of Saci::Record::Value)
    many[post.id].as(CompileLazyPost).title.should eq("hello")
  end

  it "lets a manual polymorphic registration override the automatic one" do
    target = CompileLazyManualTarget.create!(name: "x")
    calls = 0
    Saci::Record.register_polymorphic("CompileLazyManualTarget") do |_ids|
      calls += 1
      [] of Saci::Record::Base
    end
    expect_raises(Saci::Record::RecordNotFound) do
      Saci::Record.resolve_polymorphic("CompileLazyManualTarget", target.id)
    end
    calls.should eq(1)
  end

  it "builds STI factories and columns lazily" do
    car = CompileLazyCar.create!(name: "Fusca")
    loaded = CompileLazyBase.find(car.id)
    loaded.should be_a(CompileLazyCar)
    loaded.as(CompileLazyCar).name.should eq("Fusca")

    entry = Saci::Record.sti_class("CompileLazyCar").not_nil!
    entry.factory.call.should be_a(CompileLazyCar)
    entry.columns.call.map(&.[0]).should contain("name")

    explicit_factory = -> { CompileLazyCar.new.as(Saci::Record::Base) }
    explicit_columns = -> { Array(Tuple(String, String)).new(1, {"id", "Int64"}) }
    Saci::Record.register_sti_class(
      "CompileLazyExplicit",
      [] of String,
      explicit_factory,
      explicit_columns)
    explicit = Saci::Record.sti_class("CompileLazyExplicit").not_nil!
    explicit.factory.call.should be_a(CompileLazyCar)
    explicit.columns.call.map(&.[0]).should eq(["id"])
  end

  it "creates each model's SQL cache on first use and clears it safely" do
    model = CompileLazyCacheModel
    model.clear_sql_cache
    model.__saci_sql_cache.size.should eq(0)
    model.__saci_sql_cache.object_id.should_not eq(CompileLazyPost.__saci_sql_cache.object_id)
  end

  it "registers vector and geometry column types on first use" do
    Saci::Record.registered_type?(Saci::Vector.name).should_not be_nil
    Saci::Record.registered_type?("Saci::Geo::Geometry").should_not be_nil
    Saci::Record.registered_type?("Saci::Geo::Point").should_not be_nil

    vector_type = Saci::Record.type_for(Saci::Vector)
    vector_type.from_db("[1,2]").should eq(Saci::Vector.new([1, 2]))

    row = CompileLazyVectorModel.create!(embedding: Saci::Vector.new([1, 2, 3]))
    found = CompileLazyVectorModel.find(row.id)
    found.embedding.should eq(Saci::Vector.new([1, 2, 3]))
    found.embedding_was.should eq(Saci::Vector.new([1, 2, 3]))
    found.embedding = Saci::Vector.new([4, 5, 6])
    found.embedding_changed?.should be_true
    found.embedding_was.should eq(Saci::Vector.new([1, 2, 3]))

    point = Saci::Geo::Point.new(1.0, 2.0)
    geo_row = CompileLazyGeoModel.create!(geom: point)
    geo_found = CompileLazyGeoModel.find(geo_row.id)
    geo_found.geom.should eq(point)
    geo_found.geom_was.should eq(point)
    geo_found.geom = Saci::Geo::LineString.new([[0.0, 0.0], [1.0, 1.0]] of Saci::Geo::Position)
    geo_found.geom_changed?.should be_true
    geo_found.geom_was.should eq(point)

    geo_type = Saci::Record.type_for(Saci::Geo::Point)
    geo_type.to_db(point, :sqlite).should_not be_nil
  end

  it "initializes lazy module state on first access" do
    Saci::Auth.reset!
    Saci::Auth.scopes.should contain(Saci::Auth::DEFAULT_SCOPE)

    Saci::Recurring.reset!
    Saci::Recurring.time_zone.name.should eq("UTC")
    Saci::Recurring.store.should eq(:memory)
    Saci::Recurring::Db.run_retention.should eq(Saci::Recurring::Db::DEFAULT_RUN_RETENTION)
    Saci::Recurring::Db.lock_timeout.should eq(Saci::Recurring::Db::DEFAULT_LOCK_TIMEOUT)

    Saci::Cache.reset!
    Saci::Cache.store.should be_a(Saci::Cache::MemoryStore)

    Saci::Throttle.reset!
    Saci::Throttle.store.should be_a(Saci::Throttle::MemoryStore)

    Saci::Audit.current_user.should be_nil
    Saci::Audit.clear_context!

    Saci::Cable.writer_pool_size.should eq(32)
    Saci::Cable.write_timeout.should eq(10.seconds)
  end
end
