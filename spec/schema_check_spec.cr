require "spec"
require "db"
require "sqlite3"
require "../src/saci"
require "../src/saci/job"
require "../src/saci/mailbox"
require "./support/spec_tmp"

{% if env("PG_URL") %}
  require "pg"
{% end %}

class SchemaCheckWidget < Saci::Record::Base
  table "sc_widgets"

  column id : Int64, primary: true
  column name : String
  timestamps
end

class SchemaCheckGadget < Saci::Record::Base
  table "sc_gadgets"

  column id : Int64, primary: true
  column code : String
end

# Column-less intermediate (the ApplicationRecord pattern) — registered like
# any model but skipped by the check (no columns = no table by design).
class SchemaCheckAbstract < Saci::Record::Base
end

class SchemaCheckTag < Saci::Record::Base
  table "sc_tags"

  column id : Int64, primary: true
end

class SchemaCheckPost < Saci::Record::Base
  table "sc_posts"

  column id : Int64, primary: true
  has_and_belongs_to_many :schema_check_tags, class_name: SchemaCheckTag
  has_and_belongs_to_many :labels, class_name: SchemaCheckTag, join_table: "sc_post_labels"
end

# Multi-database: an abstract base pinned to a named database (the
# `PlatformRecord` pattern); its subclasses inherit the database.
abstract class SchemaCheckPlatformRecord < Saci::Record::Base
  connects_to database: "sc_platform"
end

class SchemaCheckAccount < SchemaCheckPlatformRecord
  table "sc_accounts"

  column id : Int64, primary: true
  has_and_belongs_to_many :schema_check_roles, class_name: SchemaCheckRole
end

class SchemaCheckRole < SchemaCheckPlatformRecord
  table "sc_roles"

  column id : Int64, primary: true
end

class SchemaCheckCuratedTag < Saci::Record::Base
  table "curated.tags"

  column id : Int64, primary: true
  column label : String
end

class SchemaCheckCuratedSchool < Saci::Record::Base
  table "curated.schools"

  column id : Int64, primary: true
  column name : String
  has_and_belongs_to_many :curated_tags, class_name: SchemaCheckCuratedTag,
    foreign_key: "school_id", association_foreign_key: "tag_id"
end

class SchemaCheckCuratedSchoolView < Saci::Record::Base
  table "curated.school_totals"

  column id : Int64, primary: true
  column name : String
end

class SchemaCheckCuratedSchoolMatview < Saci::Record::Base
  table "curated.school_mv"

  column id : Int64, primary: true
  column name : String
end

SC_WIDGET_TABLE = "CREATE TABLE \"sc_widgets\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"name\" VARCHAR(255), \"created_at\" TEXT NOT NULL, \"updated_at\" TEXT NOT NULL)"
SC_GADGET_TABLE = "CREATE TABLE \"sc_gadgets\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"code\" VARCHAR(255))"

def sc_models(*klasses : Saci::Record::Base.class) : Array(Saci::Record::Base.class)
  out = [] of Saci::Record::Base.class
  klasses.each { |k| out << k }
  out
end

def with_sc_db(statements : Array(String), & : DB::Database -> T) : T forall T
  path = "#{SPEC_TMP}/saci_schema_check_#{Random.rand(1_000_000_000)}.db"
  File.delete(path) if File.exists?(path)
  db = DB.open("sqlite3://#{path}")
  begin
    statements.each { |sql| db.exec(sql) }
    yield db
  ensure
    db.close
    File.delete(path) if File.exists?(path)
  end
end

describe "Saci::Record.check_schema!" do
  it "auto-populates the model registry (deduped)" do
    Saci::Record.models.should contain(SchemaCheckWidget)
    Saci::Record.models.should contain(SchemaCheckGadget)
    Saci::Record.models.should contain(SchemaCheckAbstract)
    Saci::Record.models.select { |m| m == SchemaCheckWidget }.size.should eq(1)
  end

  it "is silent when the database matches the models" do
    with_sc_db([
      SC_WIDGET_TABLE,
      SC_GADGET_TABLE,
      "CREATE TABLE \"schema_migrations\" (\"name\" VARCHAR(255) PRIMARY KEY)",
      "CREATE TABLE \"saci_jobs\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"saci_dead_jobs\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      # Queue + migration bookkeeping tables have no models by design and
      # must not warn; the column-less intermediate owns no table either.
      Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget, SchemaCheckGadget, SchemaCheckAbstract)).should be_empty
    end
  end

  it "warns about tables with no registered model" do
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE TABLE \"sc_orphans\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget))
      warnings.size.should eq(1)
      warnings.first.should contain("sc_orphans")
      warnings.first.should contain("no registered model")
    end
  end

  it "warns about models whose table is missing from the database" do
    with_sc_db(["CREATE TABLE \"schema_migrations\" (\"name\" VARCHAR(255) PRIMARY KEY)"]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget, SchemaCheckGadget))
      warnings.size.should eq(2)
      warnings.any? { |w| w.includes?("SchemaCheckWidget") && w.includes?("sc_widgets") }.should be_true
      warnings.any? { |w| w.includes?("SchemaCheckGadget") && w.includes?("sc_gadgets") }.should be_true
    end
  end

  it "warns about database columns with no model mapping" do
    with_sc_db([
      "CREATE TABLE \"sc_widgets\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"name\" VARCHAR(255), \"created_at\" TEXT NOT NULL, \"updated_at\" TEXT NOT NULL, \"stray\" TEXT)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget))
      warnings.size.should eq(1)
      warnings.first.should contain("stray")
      warnings.first.should contain("SchemaCheckWidget")
    end
  end

  it "warns about model columns missing from the database table" do
    with_sc_db([
      "CREATE TABLE \"sc_widgets\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"created_at\" TEXT NOT NULL, \"updated_at\" TEXT NOT NULL)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget))
      warnings.size.should eq(1)
      warnings.first.should contain("\"name\"")
      warnings.first.should contain("SchemaCheckWidget")
    end
  end

  it "ignores framework models whose feature was never set up" do
    with_sc_db([SC_WIDGET_TABLE]) do |db|
      models = sc_models(SchemaCheckWidget, Saci::Mailbox::InboundEmail)
      Saci::Record.check_schema!(db, models).should be_empty
    end
  end

  it "still checks a framework model once its table exists" do
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE TABLE \"saci_inbound_emails\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget, Saci::Mailbox::InboundEmail))
      warnings.should_not be_empty
      warnings.all?(&.includes?("saci_inbound_emails")).should be_true
    end
  end

  it "ignores framework-owned saci_* tables without a model" do
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE TABLE \"saci_cable_messages\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"saci_job_processes\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget)).should be_empty
    end
  end

  it "reports every drift kind at once" do
    with_sc_db([
      "CREATE TABLE \"sc_widgets\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"created_at\" TEXT NOT NULL, \"updated_at\" TEXT NOT NULL, \"stray\" TEXT)",
      "CREATE TABLE \"sc_orphans\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget, SchemaCheckGadget))
      warnings.size.should eq(4)
      warnings.any?(&.includes?("sc_orphans")).should be_true
      warnings.any?(&.includes?("sc_gadgets")).should be_true
      warnings.any?(&.includes?("stray")).should be_true
      warnings.any? { |w| w.includes?("\"name\"") }.should be_true
    end
  end

  it "ignores SQLite virtual tables and their shadow tables" do
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE VIRTUAL TABLE \"sc_search\" USING fts5(body)",
      "CREATE VIRTUAL TABLE \"sc_legacy\" USING fts4(body)",
      "CREATE VIRTUAL TABLE \"sc_boxes\" USING rtree(id, min_x, max_x)",
    ]) do |db|
      Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget)).should be_empty
    end
  end

  it "still warns about a plain table named like a shadow table" do
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE VIRTUAL TABLE \"sc_search\" USING fts5(body)",
      "CREATE TABLE \"sc_widgets_data\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget))
      warnings.size.should eq(1)
      warnings.first.should contain("sc_widgets_data")
    end
  end

  it "treats has_and_belongs_to_many join tables as known" do
    with_sc_db([
      "CREATE TABLE \"sc_tags\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"sc_posts\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"sc_posts_sc_tags\" (\"sc_post_id\" INTEGER, \"sc_tag_id\" INTEGER)",
      "CREATE TABLE \"sc_post_labels\" (\"sc_post_id\" INTEGER, \"sc_tag_id\" INTEGER)",
    ]) do |db|
      Saci::Record.check_schema!(db, sc_models(SchemaCheckPost, SchemaCheckTag)).should be_empty
      # Only join tables of the checked models count as known.
      Saci::Record.check_schema!(db, sc_models(SchemaCheckTag)).size.should eq(3)
    end
  end

  it "ignores configured schemas and tables" do
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE TABLE \"raw_imports\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"legacy_events\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
    ]) do |db|
      warnings = Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget))
      warnings.map { |w| w }.sort.should eq([
        "Table \"legacy_events\" exists in the database but has no registered model (missing model?)",
        "Table \"raw_imports\" exists in the database but has no registered model (missing model?)",
      ])
      Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget), ignore: ["raw_imports", "legacy_events"]).should be_empty
      previous = Saci::Record.schema_check_ignore.dup
      begin
        Saci::Record.schema_check_ignore = ["raw_imports", "legacy_events"]
        Saci::Record.check_schema!(db, sc_models(SchemaCheckWidget)).should be_empty
      ensure
        Saci::Record.schema_check_ignore = previous
      end
    end
  end

  {% if env("PG_URL") %}
    it "summarizes a PostgreSQL schema without models" do
      db = Saci::Record.establish_connection("sc_summary_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS sc_etl CASCADE")
        Saci::Record.exec_compat(db, "CREATE SCHEMA sc_etl")
        %w(a b c d).each { |t| Saci::Record.exec_compat(db, "CREATE TABLE sc_etl.#{t} (id SERIAL PRIMARY KEY)") }
        none = [] of Saci::Record::Base.class
        Saci::Record.check_schema!(db, none, "primary").select(&.includes?("sc_etl")).should eq([
          "Schema \"sc_etl\" has 4 tables and no registered model (a, b, c, ...); add it to Saci::Record.schema_check_ignore if that is intended",
        ])
        Saci::Record.check_schema!(db, none, "primary", summarize: false).count(&.includes?("sc_etl.")).should eq(4)
      ensure
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS sc_etl CASCADE")
        Saci::Record.remove_connection("sc_summary_pg")
      end
    end

    it "ignores a configured PostgreSQL schema" do
      db = Saci::Record.establish_connection("sc_ignore_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS sc_raw CASCADE")
        Saci::Record.exec_compat(db, "CREATE SCHEMA sc_raw")
        Saci::Record.exec_compat(db, "CREATE TABLE sc_raw.orphans (id SERIAL PRIMARY KEY)")
        warnings = Saci::Record.check_schema!(db, [] of Saci::Record::Base.class, "primary")
        warnings.any?(&.includes?("sc_raw.orphans")).should be_true
        Saci::Record.check_schema!(db, [] of Saci::Record::Base.class, "primary", ignore: ["sc_raw"]).should be_empty
        Saci::Record.check_schema!(db, [] of Saci::Record::Base.class, "primary", ignore: ["sc_raw.orphans"]).should be_empty
        previous = Saci::Record.schema_check_ignore.dup
        begin
          Saci::Record.schema_check_ignore = ["sc_raw"]
          Saci::Record.check_schema!(db, [] of Saci::Record::Base.class, "primary").should be_empty
        ensure
          Saci::Record.schema_check_ignore = previous
        end
      ensure
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS sc_raw CASCADE") rescue nil
        Saci::Record.remove_connection("sc_ignore_pg")
      end
    end

    it "checks schema-qualified models, views, HABTM join tables and custom schemas" do
      db = Saci::Record.establish_connection("sc_curated_pg", ENV["PG_URL"])
      begin
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS curated CASCADE") rescue nil
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS raw CASCADE") rescue nil
        Saci::Record.exec_compat(db, "CREATE SCHEMA curated")
        Saci::Record.exec_compat(db, "CREATE SCHEMA raw")
        Saci::Record.exec_compat(db, "CREATE TABLE curated.schools (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        Saci::Record.exec_compat(db, "CREATE TABLE curated.tags (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
        Saci::Record.exec_compat(db, "CREATE TABLE curated.schools_tags (school_id BIGINT, tag_id BIGINT)")
        Saci::Record.exec_compat(db, "CREATE VIEW curated.school_totals AS SELECT id, name FROM curated.schools")
        Saci::Record.exec_compat(db, "CREATE MATERIALIZED VIEW curated.school_mv AS SELECT id, name FROM curated.schools WITH DATA")
        Saci::Record.exec_compat(db, "CREATE TABLE curated.extra (id BIGSERIAL PRIMARY KEY)")
        Saci::Record.exec_compat(db, "CREATE TABLE curated.saci_audit (id BIGSERIAL PRIMARY KEY)")
        Saci::Record.exec_compat(db, "CREATE TABLE curated.schema_migrations (name TEXT PRIMARY KEY)")
        Saci::Record.exec_compat(db, "CREATE TABLE raw.imports (id BIGSERIAL PRIMARY KEY)")
        Saci::Record.exec_compat(db, "CREATE TABLE raw.orphans (id BIGSERIAL PRIMARY KEY)")

        Saci::Record.habtm_join_table("curated.schools", "curated.tags").should eq("curated.schools_tags")
        Saci::Record.habtm_join_table("curated.tags", "curated.schools").should eq("curated.schools_tags")
        Saci::Record.habtm_join_table("sc_posts", "sc_tags").should eq("sc_posts_sc_tags")
        Saci::Record.habtm_join_table("curated.courses", "topics").should eq("curated.courses_topics")
        Saci::Record.habtm_join_table("public.courses", "curated.topics").should eq("curated.courses_topics")

        names = Saci::Record::Schema.introspect(db).map(&.name)
        names.should contain("curated.schools")
        names.should contain("curated.schools_tags")
        names.should contain("raw.imports")
        names.should_not contain("curated.schema_migrations")
        names.none? { |n| n == "schema_migrations" || n.ends_with?(".schema_migrations") }.should be_true

        curated_models = [
          SchemaCheckCuratedSchool,
          SchemaCheckCuratedTag,
          SchemaCheckCuratedSchoolView,
          SchemaCheckCuratedSchoolMatview,
        ] of Saci::Record::Base.class
        Saci::Record.habtm_join_tables(curated_models, db).should eq(["curated.schools_tags"])
        Saci::Record.habtm_join_tables([SchemaCheckCuratedSchool] of Saci::Record::Base.class, db).should eq(["curated.schools_tags"])

        warnings = Saci::Record.check_schema!(db, curated_models, "primary", ignore: ["raw"])
        warnings.any? { |w| w.includes?("curated.schools_tags") }.should be_false
        warnings.any? { |w| w.includes?("SchemaCheckCurated") }.should be_false
        warnings.any? { |w| w.includes?("curated.saci_audit") }.should be_false
        warnings.any? { |w| w.includes?("curated.extra") }.should be_true

        filtered = Saci::Record.check_schema!(db, curated_models, "primary", ignore: ["raw", "curated.extra"])
        filtered.any? { |w| w.includes?("curated.") || w.includes?("SchemaCheckCurated") }.should be_false
        wildcard = Saci::Record.check_schema!(db, curated_models, "primary", ignore: ["raw.*", "curated.extra"])
        wildcard.any? { |w| w.includes?("curated.") || w.includes?("raw.") || w.includes?("SchemaCheckCurated") }.should be_false
        table_ignored = Saci::Record.check_schema!(db, curated_models, "primary", ignore: ["raw.imports", "raw.orphans", "curated.extra", "saci_audit"])
        table_ignored.any? { |w| w.includes?("curated.extra") || w.includes?("raw.") }.should be_false
        Saci::Record.schema_check_ignored?("curated.schools", ["curated"]).should be_true
        Saci::Record.schema_check_ignored?("curated.schools", ["curated.*"]).should be_true
        Saci::Record.schema_check_ignored?("curated.schools", ["curated.schools"]).should be_true
        Saci::Record.schema_check_ignored?("curated.schools", ["schools"]).should be_true
        Saci::Record.schema_check_ignored?("curated.schools", ["raw"]).should be_false
        Saci::Record.schema_check_ignored?("raw.imports", ["raw.imports"]).should be_true
        Saci::Record.schema_check_ignored?("raw.imports", ["raw.*"]).should be_true

        # Tables in the current schema are unqualified for introspection, so
        # canonicalized model and join-table names must match them too.
        sp = Saci::Record.establish_connection("sc_curated_sp_pg", ENV["PG_URL"], search_path: ["curated", "public"])
        begin
          Saci::Record::Introspection.pg_default_schema(sp).should eq("curated")
          Saci::Record.habtm_join_tables(curated_models, sp).should eq(["schools_tags"])
          sp_names = Saci::Record::Schema.introspect(sp).map(&.name)
          sp_names.should contain("schools")
          sp_names.should contain("schools_tags")
          sp_names.should_not contain("schema_migrations")
          sp_names.any? { |n| n.ends_with?(".schema_migrations") }.should be_false
          sp_warnings = Saci::Record.check_schema!(sp, curated_models, "primary", ignore: ["raw", "curated.extra"])
          sp_warnings.any? { |w| w.includes?("SchemaCheckCurated") || w.includes?("schools_tags") }.should be_false
        ensure
          Saci::Record.remove_connection("sc_curated_sp_pg")
        end

        # HABTM reads and writes through the schema-qualified join table.
        Saci::Record.connected_to("sc_curated_pg") do
          school = SchemaCheckCuratedSchool.create!(name: "Central")
          tag = SchemaCheckCuratedTag.create!(label: "science")
          school.add_curated_tags(tag)
          SchemaCheckCuratedSchool.find(school.id).curated_tags.compact_map(&.label).should eq(["science"])
          tag2 = SchemaCheckCuratedTag.create!(label: "math")
          school.add_curated_tags(tag2)
          SchemaCheckCuratedSchool.find(school.id).curated_tags.compact_map(&.label).sort.should eq(["math", "science"])
        end
      ensure
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS curated CASCADE") rescue nil
        Saci::Record.exec_compat(db, "DROP SCHEMA IF EXISTS raw CASCADE") rescue nil
        Saci::Record.remove_connection("sc_curated_pg")
      end
    end
  {% end %}

  it "checks each model only against its own database (connects_to)" do
    models = sc_models(SchemaCheckWidget, SchemaCheckPlatformRecord, SchemaCheckAccount, SchemaCheckRole, SchemaCheckPost, SchemaCheckTag)
    SchemaCheckWidget.__saci_database_name.should eq("primary")
    SchemaCheckAccount.__saci_database_name.should eq("sc_platform")
    with_sc_db([
      SC_WIDGET_TABLE,
      "CREATE TABLE \"sc_tags\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"sc_posts\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)",
      "CREATE TABLE \"sc_posts_sc_tags\" (\"sc_post_id\" INTEGER, \"sc_tag_id\" INTEGER)",
    ]) do |primary|
      path = "#{SPEC_TMP}/saci_schema_check_platform_#{Random.rand(1_000_000_000)}.db"
      platform = Saci::Record.establish_connection("sc_platform", "sqlite3://#{path}")
      begin
        platform.exec("CREATE TABLE \"sc_accounts\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)")
        platform.exec("CREATE TABLE \"sc_accounts_sc_roles\" (\"sc_account_id\" INTEGER, \"sc_role_id\" INTEGER)")

        # An unregistered database counts as primary; a registered one is
        # resolved by name. Neither reports the other database's models.
        Saci::Record.check_schema!(primary, models).should be_empty
        Saci::Record.check_schema!(platform, models).should eq([
          "Model SchemaCheckRole (table \"sc_roles\") has no matching table in the database (missing migration?)",
        ])
        platform.exec("CREATE TABLE \"sc_roles\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT)")
        Saci::Record.check_schema!(platform, models).should be_empty

        # A join table is known only in its owner's database.
        primary.exec("CREATE TABLE \"sc_accounts_sc_roles\" (\"sc_account_id\" INTEGER, \"sc_role_id\" INTEGER)")
        Saci::Record.check_schema!(primary, models).should eq([
          "Table \"sc_accounts_sc_roles\" exists in the database but has no registered model (missing model?)",
        ])
        platform.exec("CREATE TABLE \"sc_posts_sc_tags\" (\"sc_post_id\" INTEGER, \"sc_tag_id\" INTEGER)")
        Saci::Record.check_schema!(platform, models).should eq([
          "Table \"sc_posts_sc_tags\" exists in the database but has no registered model (missing model?)",
        ])

        # Framework-only named databases (the jobs/cache split) never see
        # the app's models.
        jobs_path = "#{SPEC_TMP}/saci_schema_check_jobs_#{Random.rand(1_000_000_000)}.db"
        jobs = Saci::Record.establish_connection("sc_jobs", "sqlite3://#{jobs_path}")
        begin
          Saci::Job::Db.ensure_schema!(jobs)
          Saci::Cache::DbStore.ensure_schema!(jobs)
          jobs.exec("CREATE TABLE \"schema_migrations\" (\"name\" VARCHAR(255) PRIMARY KEY)")
          Saci::Record.check_schema!(jobs).should be_empty
        ensure
          Saci::Record.remove_connection("sc_jobs")
          File.delete(jobs_path) if File.exists?(jobs_path)
        end

        # An explicit database name wins over the registry lookup.
        Saci::Record.check_schema!(primary, models, database_name: "sc_platform").should contain(
          "Model SchemaCheckRole (table \"sc_roles\") has no matching table in the database (missing migration?)")
      ensure
        Saci::Record.remove_connection("sc_platform")
        File.delete(path) if File.exists?(path)
      end
    end
  end
end
