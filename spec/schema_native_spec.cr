require "spec"
require "../src/saci"

{% if env("PG_URL") %}
  require "pg"
{% end %}

private def native_sqlite_db : DB::Database
  name = "native_spec_#{Random::Secure.hex(4)}"
  path = File.join(Dir.tempdir, "#{name}.db")
  Saci::Record.establish_connection(name, "sqlite3://#{path}")
end

describe "Saci::Record.quote with schema-qualified names" do
  it "quotes each part of a dotted name" do
    Saci::Record.quote("staging.sectors", :postgres).should eq(%("staging"."sectors"))
    Saci::Record.quote("staging.sectors", :mysql).should eq("`staging`.`sectors`")
    Saci::Record.quote("sectors", :postgres).should eq(%("sectors"))
  end

  it "doubles embedded quote characters" do
    Saci::Record.quote(%(we"ird), :postgres).should eq(%("we""ird"))
  end

  it "splits and slugs qualified names" do
    Saci::Record.split_qualified("staging.sectors").should eq({"staging", "sectors"})
    Saci::Record.split_qualified("sectors").should eq({nil, "sectors"})
    Saci::Record.identifier_slug("staging.sectors").should eq("staging_sectors")
  end

  it "keeps generated index and constraint names unqualified" do
    Saci::Record::Migration.index_name("staging.sectors", ["geom"]).should eq("index_staging_sectors_on_geom")
    Saci::Record::Migration.fk_constraint_name("staging.sectors", "city_id").should eq("fk_staging_sectors_on_city_id")
  end
end

describe "schemas in migrations" do
  it "renders CREATE/DROP SCHEMA on PostgreSQL" do
    Saci::Record::Migration.create_schema_sql(:postgres, :staging, if_not_exists: true).should eq(%(CREATE SCHEMA IF NOT EXISTS "staging"))
    Saci::Record::Migration.drop_schema_sql(:postgres, "staging", if_exists: true, cascade: true).should eq(%(DROP SCHEMA IF EXISTS "staging" CASCADE))
  end

  it "raises on SQLite and MySQL" do
    expect_raises(ArgumentError, /only supported on PostgreSQL/) { Saci::Record::Migration.create_schema_sql(:sqlite, :staging) }
    expect_raises(ArgumentError, /only supported on PostgreSQL/) { Saci::Record::Migration.drop_schema_sql(:mysql, :staging) }
  end

  it "builds qualified CREATE TABLE and index statements" do
    Saci::Record::Migration.create_index_sql(:postgres, "staging.sectors", ["geom"], "index_staging_sectors_on_geom", using: :gist)
      .should eq(%(CREATE INDEX "index_staging_sectors_on_geom" ON "staging"."sectors" USING gist ("geom")))
    Saci::Record::Migration.drop_index_sql(:postgres, "staging.sectors", "index_staging_sectors_on_geom", if_exists: true)
      .should eq(%(DROP INDEX IF EXISTS "staging"."index_staging_sectors_on_geom"))
    Saci::Record::Migration.rename_index_sql(:postgres, "staging.sectors", "a", "b")
      .should eq(%(ALTER INDEX "staging"."a" RENAME TO "b"))
  end

  it "builds the search_path statement" do
    Saci::Record.search_path_sql("staging, public").should eq(%(SET search_path TO "staging", "public"))
    Saci::Record.search_path_sql(["$user", "public"]).should eq(%(SET search_path TO "$user", "public"))
    expect_raises(ArgumentError) { Saci::Record.search_path_sql("") }
  end

  it "refuses search_path: on non-PostgreSQL connections" do
    expect_raises(ArgumentError, /only supported on PostgreSQL/) do
      Saci::Record.establish_connection("native_sp_sqlite", "sqlite3://#{File.join(Dir.tempdir, "native_sp.db")}", search_path: "staging")
    end
  end
end

describe "index methods, operator classes, expressions and covering columns" do
  it "renders every PostgreSQL option" do
    sql = Saci::Record::Migration.create_index_sql(:postgres, "schools", ["name"], "idx_trgm", using: :gin, opclass: {"name" => "gin_trgm_ops"})
    sql.should eq(%(CREATE INDEX "idx_trgm" ON "schools" USING gin ("name" gin_trgm_ops)))
    sql = Saci::Record::Migration.create_index_sql(:postgres, "orders", ["customer_id"], "idx_cov", unique: true, include: ["total", "status"], where: "total > 0")
    sql.should eq(%(CREATE UNIQUE INDEX "idx_cov" ON "orders" ("customer_id") INCLUDE ("total", "status") WHERE total > 0))
    sql = Saci::Record::Migration.create_index_sql(:postgres, "items", ["embedding"], "idx_vec", using: :ivfflat, opclass: {"embedding" => "vector_cosine_ops"}, with: "lists = 100")
    sql.should eq(%(CREATE INDEX "idx_vec" ON "items" USING ivfflat ("embedding" vector_cosine_ops) WITH (lists = 100)))
    Saci::Record::Migration.create_index_sql(:postgres, "items", ["embedding"], "idx_h", using: "hnsw").should contain("USING hnsw")
    Saci::Record::Migration.create_index_sql(:postgres, "readings", ["at"], "idx_b", using: :brin).should contain("USING brin")
    Saci::Record::Migration.create_index_sql(:postgres, "t", ["k"], "idx_hash", using: :hash).should contain("USING hash")
  end

  it "renders expression indexes on every adapter" do
    Saci::Record::Migration.create_index_sql(:postgres, "schools", ["lower(name)"], "i").should eq(%(CREATE INDEX "i" ON "schools" ((lower(name)))))
    Saci::Record::Migration.create_index_sql(:sqlite, "schools", ["lower(name)", "city"], "i").should eq(%(CREATE INDEX "i" ON "schools" ((lower(name)), "city")))
    Saci::Record::Migration.index_name("schools", ["lower(name)"]).should eq("index_schools_on_lower_name")
  end

  it "normalizes opclass: values" do
    Saci::Record::Migration.normalize_opclass(:gin_trgm_ops, ["a", "b"]).should eq({"a" => "gin_trgm_ops", "b" => "gin_trgm_ops"})
    Saci::Record::Migration.normalize_opclass({a: :jsonb_path_ops}, ["a"]).should eq({"a" => "jsonb_path_ops"})
    Saci::Record::Migration.normalize_opclass(nil, ["a"]).should be_nil
  end

  it "rejects unknown methods and opclasses for other columns" do
    expect_raises(ArgumentError, /Unknown index method/) { Saci::Record::Migration.create_index_sql(:postgres, "t", ["a"], "i", using: :gits) }
    expect_raises(ArgumentError, /not an indexed column/) { Saci::Record::Migration.create_index_sql(:postgres, "t", ["a"], "i", opclass: {"b" => "x_ops"}) }
  end

  it "raises for PostgreSQL-only options on SQLite and MySQL" do
    expect_raises(ArgumentError, /using: is only supported on PostgreSQL/) { Saci::Record::Migration.create_index_sql(:sqlite, "t", ["a"], "i", using: :gist) }
    expect_raises(ArgumentError, /opclass: is only supported on PostgreSQL/) { Saci::Record::Migration.create_index_sql(:mysql, "t", ["a"], "i", opclass: {"a" => "x_ops"}) }
    expect_raises(ArgumentError, /include: is only supported on PostgreSQL/) { Saci::Record::Migration.create_index_sql(:sqlite, "t", ["a"], "i", include: ["b"]) }
  end
end

describe "column types beyond the logical set" do
  it "renders sql_type verbatim and requires it for :custom" do
    Saci::Record::ColumnDef.new("geom", :custom, true, nil, false, sql_type: "geometry(MultiPolygon,4674)").to_sql(:postgres)
      .should eq(%("geom" geometry(MultiPolygon,4674)))
    expect_raises(ArgumentError, /needs sql_type/) { Saci::Record::ColumnDef.new("geom", :custom, true, nil, false) }
  end

  it "raises a clear error for SQL types SQLite cannot parse" do
    geom = Saci::Record::ColumnDef.new("geom", :custom, true, nil, false, sql_type: "geometry(MultiPolygon,4674)")
    expect_raises(ArgumentError, /column geom: SQL type geometry\(MultiPolygon,4674\) needs PostgreSQL/) { geom.to_sql(:sqlite) }
    Saci::Record::ColumnDef.new("code", :custom, true, nil, false, sql_type: "varchar(15)").to_sql(:sqlite).should eq(%("code" varchar(15)))
    Saci::Record::ColumnDef.new("n", :custom, true, nil, false, sql_type: "numeric(12, 2)").to_sql(:sqlite).should eq(%("n" numeric(12, 2)))
    Saci::Record::ColumnDef.new("name", :custom, true, nil, false, sql_type: "citext").to_sql(:sqlite).should eq(%("name" citext))
  end

  it "renders smallint, real, timestamptz and typed arrays per adapter" do
    Saci::Record.native_db_type(:smallint, :postgres).should eq("SMALLINT")
    Saci::Record.native_db_type(:smallint, :sqlite).should eq("INTEGER")
    Saci::Record.native_db_type(:real, :postgres).should eq("REAL")
    Saci::Record.native_db_type(:timestamptz, :postgres).should eq("TIMESTAMPTZ")
    Saci::Record.native_db_type(:timestamptz, :mysql).should eq("DATETIME")
    Saci::Record.native_db_type(:timestamptz, :sqlite).should eq("TEXT")
    Saci::Record::ColumnDef.new("at", :timestamptz, true, nil, false, nil, 3).to_sql(:postgres).should eq(%("at" TIMESTAMPTZ(3)))
    Saci::Record.native_db_type(:integer_array, :postgres).should eq("INTEGER[]")
    Saci::Record.native_db_type(:float_array, :postgres).should eq("DOUBLE PRECISION[]")
    Saci::Record.native_db_type(:bigint_array, :sqlite).should eq("TEXT")
    Saci::Record.native_db_type(:array, :postgres, :integer).should eq("INTEGER[]")
    Saci::Record.native_db_type(:array, :postgres, :timestamptz).should eq("TIMESTAMPTZ[]")
    Saci::Record.native_db_type(:array, :sqlite, :integer).should eq("TEXT")
    expect_raises(ArgumentError) { Saci::Record.native_db_type(:array, :postgres) }
  end

  it "maps PostgreSQL catalog types without falling back to text" do
    m = Saci::Record::TypeMapping
    m.pg_column_type("USER-DEFINED", "geometry", "geometry(MultiPolygon,4674)", nil, false).should eq({:custom, nil, "geometry(MultiPolygon,4674)"})
    m.pg_column_type("USER-DEFINED", "citext", "citext", nil, false).should eq({:custom, nil, "citext"})
    m.pg_column_type("smallint", "int2", "smallint", nil, false).should eq({:smallint, nil, nil})
    m.pg_column_type("timestamp with time zone", "timestamptz", nil, nil, false).should eq({:timestamptz, nil, nil})
    m.pg_column_type("timestamp without time zone", "timestamp", nil, nil, false).should eq({:datetime, nil, nil})
    m.pg_column_type("ARRAY", "_int4", "integer[]", nil, false).should eq({:integer_array, nil, nil})
    m.pg_column_type("ARRAY", "_int8", "bigint[]", nil, false).should eq({:bigint_array, nil, nil})
    m.pg_column_type("ARRAY", "_float8", "double precision[]", nil, false).should eq({:float_array, nil, nil})
    m.pg_column_type("ARRAY", "_timestamptz", "timestamp with time zone[]", nil, false).should eq({:array, :timestamptz, nil})
    m.pg_column_type("ARRAY", "_int2", "smallint[]", nil, false).should eq({:array, :smallint, nil})
    m.pg_column_type("ARRAY", "_text", "text[]", nil, false).should eq({:string_array, nil, nil})
    m.pg_column_type("ARRAY", "_geometry", "geometry[]", nil, false).should eq({:custom, nil, "geometry[]"})
    m.pg_column_type("USER-DEFINED", "text", "cpf_hash", nil, false, "cpf_hash").should eq({:custom, nil, "cpf_hash"})
    m.pg_logical("time without time zone", "time", nil, false).should eq({:custom, nil})
  end
end

class NativeSqliteIndexes < Saci::Record::Migration
  def change
    create_table :native_schools do |t|
      t.string :name
      t.string :city
      t.boolean :active
      t.index "lower(name)", name: "idx_native_lower_name"
    end
    add_index :native_schools, :city, where: "active = 1"
  end
end

describe "SQLite expression and partial indexes" do
  it "creates, introspects, dumps and reloads them" do
    db = native_sqlite_db
    Saci::Record::Migrator.migrate(db, [NativeSqliteIndexes] of Saci::Record::Migration.class)
    idx = Saci::Record::Introspection.indexes(db, "native_schools")
    lower = idx.find! { |i| i.name == "idx_native_lower_name" }
    lower.columns.should eq(["lower(name)"])
    lower.expression?.should be_true
    partial = idx.find! { |i| i.name == "index_native_schools_on_city" }
    partial.columns.should eq(["city"])
    partial.where.should eq("active = 1")

    tables = Saci::Record::Schema.introspect(db)
    dump = Saci::Record::Schema.dump(db)
    dump.should contain(%(Saci::Record::Schema::IndexInfo.new("idx_native_lower_name", ["lower(name)"] of String, false)))
    dump.should contain(%(where: "active = 1"))
    Saci::Record::Schema.load(db, tables)
    Saci::Record::Schema.dump(db).should eq(dump)
    expect_raises(ArgumentError, /only supported on PostgreSQL/) do
      Saci::Record::Migration.new(db).add_index(:native_schools, :name, using: :gin)
    end
    expect_raises(ArgumentError, /only supported on PostgreSQL/) do
      Saci::Record::Migration.new(db).create_schema(:staging)
    end
    db.close
  end

  it "refuses to load schema-qualified tables into SQLite" do
    db = native_sqlite_db
    table = Saci::Record::Schema::TableInfo.new("staging.sectors", [Saci::Record::ColumnDef.new("id", :serial, false, nil, true)])
    expect_raises(ArgumentError, /can only be loaded into PostgreSQL/) { Saci::Record::Schema.load(db, [table]) }
    db.close
  end
end

{% if env("PG_URL") %}
  PG_NATIVE_DB = "pg_schema_native_spec"

  class NativePgSector < Saci::Record::Base
    connects_to PG_NATIVE_DB
    table_name "native_staging.sectors"
    column id : Int64, primary: true
    column code : String
    column status : String
    column kind : String
  end

  class NativePgCreate < Saci::Record::Migration
    def change
      enable_extension :postgis
      enable_extension :pg_trgm
      enable_extension :citext
      create_schema :native_staging, if_not_exists: true
      execute "CREATE TYPE native_staging.sector_kind AS ENUM ('urban', 'rural')"
      execute "CREATE DOMAIN native_staging.ibge_code AS text NOT NULL CHECK (VALUE ~ '^[0-9]{15}$')"
      create_table "native_staging.sectors" do |t|
        t.column :code, sql_type: "native_staging.ibge_code"
        t.column :name, sql_type: "citext"
        t.smallint :population
        t.timestamptz :measured_at, precision: 3
        t.array :scores, of: :integer
        t.array :stamps, of: :timestamptz
        t.column :geom, sql_type: "geometry(MultiPolygon,4674)"
        t.enum :status, values: ["draft", "final"]
        t.column :kind, sql_type: "native_staging.sector_kind", default_sql: "'urban'::native_staging.sector_kind"
        t.decimal :area, precision: 12, scale: 2
        t.index :geom, using: :gist
        t.index :name, using: :gin, opclass: :gin_trgm_ops
      end
      add_index "native_staging.sectors", "lower(name)"
      add_index "native_staging.sectors", :measured_at, using: :brin
      add_index "native_staging.sectors", :code, unique: true, include: [:population], where: "population > 0"
    end
  end

  private def native_pg_reset(db) : Nil
    db.exec("DROP SCHEMA IF EXISTS native_staging CASCADE")
    db.exec("DELETE FROM schema_migrations WHERE name = 'NativePgCreate'") rescue nil
  end

  describe "PostgreSQL schemas, native types and index methods (live)" do
    it "round-trips PostGIS geometry, GiST/GIN/BRIN/expression/covering indexes, enums and domains through dump and load" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(PG_NATIVE_DB, url)
      begin
        native_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [NativePgCreate] of Saci::Record::Migration.class)

        Saci::Record::Introspection.table_exists?(db, "native_staging.sectors").should be_true
        cols = Saci::Record::Introspection.columns(db, "native_staging.sectors")
        geom = cols.find! { |c| c.name == "geom" }
        geom.type.should eq(:custom)
        geom.sql_type.should eq("geometry(MultiPolygon,4674)")
        cols.find! { |c| c.name == "name" }.sql_type.should eq("citext")
        cols.find! { |c| c.name == "code" }.sql_type.should eq("native_staging.ibge_code")
        cols.find! { |c| c.name == "population" }.type.should eq(:smallint)
        measured = cols.find! { |c| c.name == "measured_at" }
        measured.type.should eq(:timestamptz)
        measured.precision.should eq(3)
        scores = cols.find! { |c| c.name == "scores" }
        {scores.type, scores.subtype}.should eq({:integer_array, nil})
        stamps = cols.find! { |c| c.name == "stamps" }
        {stamps.type, stamps.subtype}.should eq({:array, :timestamptz})

        idx = Saci::Record::Introspection.indexes(db, "native_staging.sectors")
        gist = idx.find! { |i| i.name == "index_native_staging_sectors_on_geom" }
        gist.using.should eq("gist")
        gist.opclass.should be_nil
        trgm = idx.find! { |i| i.name == "index_native_staging_sectors_on_name" }
        {trgm.using, trgm.opclass}.should eq({"gin", {"name" => "gin_trgm_ops"}})
        idx.find! { |i| i.name == "index_native_staging_sectors_on_measured_at" }.using.should eq("brin")
        lower = idx.find! { |i| i.name == "index_native_staging_sectors_on_lower_name" }
        lower.expression?.should be_true
        covering = idx.find! { |i| i.name == "index_native_staging_sectors_on_code" }
        {covering.unique, covering.include, covering.where}.should eq({true, ["population"], "(population > 0)"})

        tables = Saci::Record::Schema.introspect(db)
        tables.map(&.name).should contain("native_staging.sectors")
        tables.map(&.name).should_not contain("spatial_ref_sys")
        Saci::Record::Schema.views(db).map(&.name).should_not contain("geometry_columns")
        Saci::Record::Schema.schemas(db).should contain("native_staging")
        Saci::Record::Schema.extensions(db).should contain("postgis")
        types = Saci::Record::Schema.types(db)
        types.map(&.name).should contain("native_staging.sector_kind")
        types.map(&.name).should contain("native_staging.ibge_code")
        types.map(&.name).should contain("native_staging.sectors_status_enum")

        dump = Saci::Record::Schema.dump(db, url)
        dump.should contain(%(sql_type: "geometry(MultiPolygon,4674)"))
        dump.should contain(%(using: "gist"))
        dump.should contain(%(opclass: {"name" => "gin_trgm_ops"}))
        dump.should contain(%(include: ["population"]))
        dump.should contain(%(Saci::Record::Schema.create_schemas(db, ["native_staging"] of String)))
        dump.should contain("Saci::Record::Schema.enable_extensions(db")
        dump.should_not contain(%(ColumnDef.new("geom", :text)))

        mine = tables.select(&.name.starts_with?("native_staging."))
        db.exec("DROP SCHEMA native_staging CASCADE")
        Saci::Record::Schema.enable_extensions(db, Saci::Record::Schema.extensions(db))
        Saci::Record::Schema.create_schemas(db, ["native_staging"])
        Saci::Record::Schema.load_types(db, types)
        Saci::Record::Schema.load(db, mine)
        Saci::Record::Schema.dump(db, url).should eq(dump)

        reloaded = Saci::Record::Introspection.columns(db, "native_staging.sectors")
        reloaded.find! { |c| c.name == "geom" }.sql_type.should eq("geometry(MultiPolygon,4674)")
        Saci::Record::Introspection.indexes(db, "native_staging.sectors").find! { |i| i.name == "index_native_staging_sectors_on_geom" }.using.should eq("gist")
      ensure
        native_pg_reset(db)
        db.close
        Saci::Record.remove_connection(PG_NATIVE_DB)
      end
    end

    it "maps models to schema-qualified tables, checks them and resolves search_path" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(PG_NATIVE_DB, url)
      begin
        native_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [NativePgCreate] of Saci::Record::Migration.class)
        db.exec("INSERT INTO native_staging.sectors (code, name, geom, kind) VALUES ('355620105000001', 'Centro', ST_Multi(ST_GeomFromText('POLYGON((0 0,1 0,1 1,0 0))', 4674)), 'rural')")

        Saci::Record.connected_to(PG_NATIVE_DB) do
          NativePgSector.table_name.should eq("native_staging.sectors")
          sector = NativePgSector.where(code: "355620105000001").first.not_nil!
          sector.kind.should eq("rural")
          sector.status = "final"
          sector.save!
          NativePgSector.count.should eq(1)
          NativePgSector.where(status: "final").count.should eq(1)
          NativePgSector.find(sector.id).status.should eq("final")
        end

        models = [NativePgSector] of Saci::Record::Base.class
        warnings = Saci::Record.check_schema!(db, models, PG_NATIVE_DB)
        mine = warnings.select(&.includes?("native_staging.sectors"))
        mine.any?(&.includes?("no matching table")).should be_false
        mine.any?(&.includes?("missing from table")).should be_false
        mine.any? { |w| w.includes?(%(column "geom" with no mapping)) }.should be_true
        notes = Saci::Record.check_schema_notes(db, models, PG_NATIVE_DB)
        notes.any? { |n| n.includes?(%("geom")) && n.includes?("geometry(MultiPolygon,4674)") }.should be_true
        notes.any? { |n| n.includes?(%("population")) }.should be_false

        Saci::Record.remove_connection(PG_NATIVE_DB)
        sp = Saci::Record.establish_connection(PG_NATIVE_DB, url, search_path: ["native_staging", "public"])
        Saci::Record::Introspection.table_exists?(sp, "sectors").should be_true
        Saci::Record::Introspection.pg_default_schema(sp).should eq("native_staging")
        Saci::Record::Schema.introspect(sp).map(&.name).should contain("sectors")
        Saci::Record.scalar_compat(sp, "SELECT COUNT(*) FROM sectors").should eq(1)
        sp.close
        Saci::Record.remove_connection(PG_NATIVE_DB)

        sep = url.includes?('?') ? '&' : '?'
        via_url = Saci::Record.establish_connection(PG_NATIVE_DB, "#{url}#{sep}search_path=native_staging,public")
        Saci::Record.scalar_compat(via_url, "SELECT COUNT(*) FROM sectors").should eq(1)
        via_url.close
        Saci::Record.remove_connection(PG_NATIVE_DB)

        db = Saci::Record.establish_connection(PG_NATIVE_DB, url)
        srid_rows = Saci::Record.scalar_compat(db, "SELECT COUNT(*) FROM spatial_ref_sys").as(Int64)
        Saci::Record.clean_database!(db)
        Saci::Record.scalar_compat(db, "SELECT COUNT(*) FROM native_staging.sectors").should eq(0)
        Saci::Record.scalar_compat(db, "SELECT COUNT(*) FROM spatial_ref_sys").should eq(srid_rows)
      ensure
        db = Saci::Record.establish_connection(PG_NATIVE_DB, url)
        native_pg_reset(db)
        db.close
        Saci::Record.remove_connection(PG_NATIVE_DB)
      end
    end

    it "drops and renames indexes of schema-qualified tables" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection(PG_NATIVE_DB, url)
      begin
        native_pg_reset(db)
        m = Saci::Record::Migration.new(db)
        m.create_schema(:native_staging)
        m.create_table("native_staging.things") { |t| t.string :name }
        m.add_index("native_staging.things", :name)
        m.rename_index("native_staging.things", "index_native_staging_things_on_name", "things_name")
        Saci::Record::Introspection.index_exists?(db, "native_staging.things", name: "things_name").should be_true
        m.remove_index("native_staging.things", "things_name")
        Saci::Record::Introspection.indexes(db, "native_staging.things").should be_empty
        m.drop_schema(:native_staging, cascade: true)
        Saci::Record::Introspection.table_exists?(db, "native_staging.things").should be_false
      ensure
        native_pg_reset(db)
        db.close
        Saci::Record.remove_connection(PG_NATIVE_DB)
      end
    end
  end
{% else %}
  pending "live PostgreSQL schemas/native types/index methods (set PG_URL at compile time, e.g. postgres://saci:saci@127.0.0.1:55432/saci_test)" do
    raise "needs PG_URL"
  end
{% end %}
