require "spec"
require "../src/saci"

{% if env("PG_URL") %}
  require "pg"
{% end %}

{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

class VecCreateItems < Saci::Record::Migration
  def change
    create_table :vec_items do |t|
      t.string :name
      t.vector :embedding, dimensions: 3
    end
  end
end

class VecItem < Saci::Record::Base
  table "vec_items"
  column id : Int64, primary: true
  column name : String
  column embedding : Saci::Vector
end

private def vec_sqlite(&)
  name = "vec_spec_#{Random::Secure.hex(4)}"
  path = File.join(Dir.tempdir, "#{name}.db")
  db = Saci::Record.establish_connection(name, "sqlite3://#{path}")
  begin
    Saci::Record::Migrator.migrate(db, [VecCreateItems] of Saci::Record::Migration.class)
    Saci::Record.connected_to(name) { yield db }
  ensure
    db.close
    File.delete(path) if File.exists?(path)
  end
end

describe Saci::Vector do
  it "builds from numbers and renders the pgvector text form" do
    v = Saci::Vector.new([1, 2.5, -0.25])
    v.dimensions.should eq(3)
    v.to_a.should eq([1.0_f32, 2.5_f32, -0.25_f32])
    v.to_s.should eq("[1.0,2.5,-0.25]")
    v.to_json.should eq("[1.0,2.5,-0.25]")
    v[1].should eq(2.5_f32)
    v.should eq(Saci::Vector.new([1.0_f32, 2.5_f32, -0.25_f32]))
    expect_raises(ArgumentError, /finite/) { Saci::Vector.new([Float64::NAN]) }
  end

  it "parses text and decodes the binary wire format" do
    Saci::Vector.parse?("[1,2,3]").should eq(Saci::Vector.new([1, 2, 3]))
    Saci::Vector.parse?(" [ 0.5 , 1e-3 ] ").should eq(Saci::Vector.new([0.5, 0.001]))
    Saci::Vector.parse?("[]").not_nil!.dimensions.should eq(0)
    Saci::Vector.parse?("[1,x]").should be_nil
    Saci::Vector.parse?("1,2").should be_nil
    io = IO::Memory.new
    io.write_bytes(2_u16, IO::ByteFormat::NetworkEndian)
    io.write_bytes(0_u16, IO::ByteFormat::NetworkEndian)
    io.write_bytes(1.5_f32, IO::ByteFormat::NetworkEndian)
    io.write_bytes(-2.0_f32, IO::ByteFormat::NetworkEndian)
    Saci::Vector.from_binary?(io.to_slice).should eq(Saci::Vector.new([1.5, -2.0]))
    Saci::Vector.from_binary?(Bytes[0, 3, 0, 0]).should be_nil
  end

  it "converts through the registered column type" do
    type = Saci::Record.type_for(Saci::Vector)
    type.db_type(:postgres).should eq("vector")
    type.db_type(:sqlite).should eq("TEXT")
    type.to_db(Saci::Vector.new([1, 2]), :postgres).should eq("[1.0,2.0]")
    type.from_db("[1,2]").should eq(Saci::Vector.new([1, 2]))
    type.from_db([1.0, 2.0]).should eq(Saci::Vector.new([1, 2]))
    type.from_db("nope").should be_nil
    type.from_db(42_i64).should be_nil
    type.as_json(Saci::Vector.new([1, 2])).to_json.should eq("[1.0,2.0]")
  end

  it "names operators and index operator classes" do
    Saci::Vector.operator(:cosine).should eq("<=>")
    Saci::Vector.operator(:l2).should eq("<->")
    Saci::Vector.operator(:inner_product).should eq("<#>")
    Saci::Vector.operator(:l1).should eq("<+>")
    expect_raises(ArgumentError, /Unknown vector distance/) { Saci::Vector.operator(:hamming) }
    Saci::Vector.opclass(:cosine).should eq("vector_cosine_ops")
    Saci::Vector.opclass(:inner_product).should eq("vector_ip_ops")
  end
end

describe "pgvector SQL" do
  it "renders vector columns" do
    t = Saci::Record::TableDefinition.new
    t.vector :embedding, dimensions: 1024
    t.vector :loose
    t.columns[0].to_sql(:postgres).should eq(%("embedding" VECTOR(1024)))
    t.columns[1].to_sql(:postgres).should eq(%("loose" VECTOR))
    t.columns[0].to_sql(:sqlite).should eq(%("embedding" TEXT))
    expect_raises(ArgumentError, /out of range/) { Saci::Record::NativeTypes.db_type(:vector, :postgres, size: 0) }
  end

  it "maps vector columns back from the PostgreSQL catalog" do
    Saci::Record::TypeMapping.pg_column_type("USER-DEFINED", "vector", "vector(3)", nil, false).should eq({:vector, nil, nil})
  end

  it "builds nearest-neighbor distance and ordering expressions" do
    v = Saci::Vector.new([1, 0, 0])
    Saci::Record.nearest_neighbors_sql(%("items"."embedding"), v, :cosine).should eq(
      { %(("items"."embedding" <=> '[1.0,0.0,0.0]')::float8), %("items"."embedding" <=> '[1.0,0.0,0.0]') }
    )
    Saci::Record.nearest_neighbors_sql("e", v, :l2)[1].should eq("e <-> '[1.0,0.0,0.0]'")
    Saci::Record.nearest_neighbors_sql("e", v, :inner_product)[0].should eq("((e <#> '[1.0,0.0,0.0]') * -1)::float8")
    Saci::Record.nearest_neighbors_sql("e", v, :l1)[1].should eq("e <+> '[1.0,0.0,0.0]'")
    expect_raises(ArgumentError, /empty/) { Saci::Record.nearest_neighbors_sql("e", Saci::Vector.new([] of Float32), :l2) }
  end

  it "builds HNSW and IVFFlat indexes with distance shorthands" do
    Saci::Record::Migration.create_index_sql(:postgres, "items", ["embedding"], "idx", using: :hnsw,
      opclass: Saci::Record::Migration.normalize_opclass(:cosine, ["embedding"]), with: "m = 16, ef_construction = 64")
      .should eq(%(CREATE INDEX "idx" ON "items" USING hnsw ("embedding" vector_cosine_ops) WITH (m = 16, ef_construction = 64)))
    Saci::Record::Migration.create_index_sql(:postgres, "items", ["embedding"], "idx", using: :ivfflat,
      opclass: {"embedding" => "inner_product"}, with: "lists = 100")
      .should eq(%(CREATE INDEX "idx" ON "items" USING ivfflat ("embedding" vector_ip_ops) WITH (lists = 100)))
    Saci::Record::Migration.create_index_sql(:postgres, "items", ["embedding"], "idx", using: :hnsw, opclass: {"embedding" => "vector_l1_ops"})
      .should eq(%(CREATE INDEX "idx" ON "items" USING hnsw ("embedding" vector_l1_ops)))
    Saci::Record::Migration.create_index_sql(:postgres, "items", ["name"], "idx", using: :gin, opclass: {"name" => "cosine"})
      .should eq(%(CREATE INDEX "idx" ON "items" USING gin ("name" cosine)))
  end
end

describe "Saci::Vector columns on SQLite" do
  it "round-trips through models, where, dirty tracking and JSON" do
    vec_sqlite do
      item = VecItem.create!(name: "a", embedding: Saci::Vector.new([0.5, 1, -1]))
      loaded = VecItem.find(item.id)
      loaded.embedding.should eq(Saci::Vector.new([0.5, 1, -1]))
      VecItem.where(embedding: Saci::Vector.new([0.5, 1, -1])).count.should eq(1)
      loaded.embedding = Saci::Vector.new([0, 0, 1])
      loaded.changed?.should be_true
      loaded.save!
      VecItem.find(item.id).embedding.not_nil![2].should eq(1.0_f32)
      JSON.parse(loaded.to_json)["embedding"].should eq(JSON.parse("[0.0,0.0,1.0]"))
      VecItem.create!(name: "nil").embedding.should be_nil
    end
  end

  it "refuses nearest_neighbors without PostgreSQL" do
    vec_sqlite do
      expect_raises(ArgumentError, /PostgreSQL with pgvector/) { VecItem.nearest_neighbors(:embedding, [1, 0, 0], k: 2) }
    end
  end
end

{% if env("PG_URL") %}
  class VecPgCreateItems < Saci::Record::Migration
    def change
      enable_extension :vector
      create_table :vec_pg_items do |t|
        t.string :name
        t.vector :embedding, dimensions: 3
        t.index :embedding, using: :hnsw, opclass: :cosine, with: "m = 16, ef_construction = 64"
      end
      add_index :vec_pg_items, :embedding, name: "vec_pg_items_l2", using: :ivfflat, opclass: :l2, with: "lists = 1"
    end
  end

  class VecPgItem < Saci::Record::Base
    table "vec_pg_items"
    column id : Int64, primary: true
    column name : String
    column embedding : Saci::Vector
  end

  describe "pgvector on PostgreSQL" do
    it "builds the k-NN query" do
      Saci::Record.establish_connection("vec_pg_sql", ENV["PG_URL"])
      begin
        Saci::Record.connected_to("vec_pg_sql") do
          sql = VecPgItem.where(name: "a").nearest_neighbors(:embedding, [1, 0, 0], k: 2, distance: :cosine).to_sql
          sql.should contain(%(("vec_pg_items"."embedding" <=> '[1.0,0.0,0.0]')::float8 AS neighbor_distance))
          sql.should contain(%("vec_pg_items"."embedding" IS NOT NULL))
          sql.should contain(%(ORDER BY "vec_pg_items"."embedding" <=> '[1.0,0.0,0.0]' LIMIT 2))
        end
      ensure
        Saci::Record.remove_connection("vec_pg_sql") rescue nil
      end
    end

    it "stores vectors and finds nearest neighbors (needs the pgvector extension)" do
      db = Saci::Record.establish_connection("vec_pg", ENV["PG_URL"])
      begin
        available = Saci::Record.select_value("SELECT 1 FROM pg_available_extensions WHERE name = 'vector'", db: db)
        pending!("pgvector is not installed on this server") if available.nil?
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS vec_pg_items")
        Saci::Record.exec_compat(db, "DELETE FROM schema_migrations WHERE name = 'VecPgCreateItems'") rescue nil
        Saci::Record::Migrator.migrate(db, [VecPgCreateItems] of Saci::Record::Migration.class)
        Saci::Record.connected_to("vec_pg") do
          VecPgItem.create!(name: "x", embedding: Saci::Vector.new([1, 0, 0]))
          VecPgItem.create!(name: "xy", embedding: Saci::Vector.new([1, 1, 0]))
          VecPgItem.create!(name: "z", embedding: Saci::Vector.new([0, 0, 2]))
          VecPgItem.create!(name: "none")
          VecPgItem.find_by!(name: "xy").embedding.should eq(Saci::Vector.new([1, 1, 0]))

          near = VecPgItem.nearest_neighbors(:embedding, [1, 0.1, 0], k: 2, distance: :cosine).to_a
          near.map(&.name).should eq(["x", "xy"])
          near[0].neighbor_distance.not_nil!.should be < near[1].neighbor_distance.not_nil!
          VecPgItem.nearest_neighbors(:embedding, [0, 0, 1], distance: :l2).map(&.name).should eq(["z", "x", "xy"])
          ip = VecPgItem.nearest_neighbors(:embedding, [0, 0, 1], k: 1, distance: :inner_product).first.not_nil!
          ip.name.should eq("z")
          ip.neighbor_distance.should eq(2.0)
          VecPgItem.where(name: ["x", "z"]).nearest_neighbors(:embedding, [1, 1, 0], distance: :l1).map(&.name).should eq(["x", "z"])
        end
        col = Saci::Record::Introspection.columns(db, "vec_pg_items").find! { |c| c.name == "embedding" }
        col.type.should eq(:vector)
        col.size.should eq(3)
        ixs = Saci::Record::Introspection.indexes(db, "vec_pg_items")
        hnsw = ixs.find! { |i| i.using == "hnsw" }
        hnsw.opclass.should eq({"embedding" => "vector_cosine_ops"})
        ixs.find! { |i| i.name == "vec_pg_items_l2" }.using.should eq("ivfflat")
        dump = Saci::Record::Schema.dump(db, ENV["PG_URL"])
        dump.should contain(%(Saci::Record::ColumnDef.new("embedding", :vector, true, nil, false, size: 3)))
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS vec_pg_items") rescue nil
        Saci::Record.remove_connection("vec_pg") rescue nil
      end
    end
  end
{% else %}
  describe "pgvector on PostgreSQL" do
    pending "live pgvector (set PG_URL at compile time; needs the vector extension)" do
    end
  end
{% end %}

{% if env("MYSQL_URL") %}
  describe "Saci::Vector columns on MySQL" do
    it "round-trips through models, where, dirty tracking and JSON" do
      url = ENV["MYSQL_URL"]
      db = Saci::Record.establish_connection("vec_mysql_spec", url)
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `vec_items`")
        Saci::Record.exec_compat(db, "DELETE FROM `schema_migrations` WHERE `name` = 'VecCreateItems'") rescue nil
        Saci::Record::Migrator.migrate(db, [VecCreateItems] of Saci::Record::Migration.class)
        Saci::Record.connected_to("vec_mysql_spec") do
          item = VecItem.create!(name: "a", embedding: Saci::Vector.new([0.5, 1, -1]))
          loaded = VecItem.find(item.id)
          loaded.embedding.should eq(Saci::Vector.new([0.5, 1, -1]))
          VecItem.where(embedding: Saci::Vector.new([0.5, 1, -1])).count.should eq(1)
          loaded.embedding = Saci::Vector.new([0, 0, 1])
          loaded.changed?.should be_true
          loaded.save!
          VecItem.find(item.id).embedding.not_nil![2].should eq(1.0_f32)
          JSON.parse(loaded.to_json)["embedding"].should eq(JSON.parse("[0.0,0.0,1.0]"))
          VecItem.create!(name: "nil").embedding.should be_nil
        end
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `vec_items`") rescue nil
        db.close
        Saci::Record.remove_connection("vec_mysql_spec")
      end
    end
  end
{% else %}
  describe "Saci::Vector columns on MySQL" do
    pending "live MySQL vector columns (set MYSQL_URL at compile time)" do
    end
  end
{% end %}
