require "spec"
require "../src/saci"
require "../src/saci/search"

{% if env("PG_URL") %}
  require "pg"
{% end %}

class TsCreateDocs < Saci::Record::Migration
  def change
    create_table :ts_docs do |t|
      t.string :title, null: false
      t.text :body
      t.string :status
    end
    add_search_index :ts_docs, {title: "A", body: "B"}, unaccent: true
  end
end

class TsDoc < Saci::Record::Base
  table "ts_docs"
  column id : Int64, primary: true
  column title : String
  column body : String
  column status : String

  search_scope :search, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true, prefix: true,
    highlight: {max_words: 8, min_words: 3}
  search_scope :search_exact, against: {title: "A", body: "B"}
  search_scope :search_any, against: {title: "A", body: "B"}, any_word: true
end

private def ts_sqlite(&)
  name = "ts_spec_#{Random::Secure.hex(4)}"
  path = File.join(Dir.tempdir, "#{name}.db")
  db = Saci::Record.establish_connection(name, "sqlite3://#{path}")
  begin
    Saci::Record::Migrator.migrate(db, [TsCreateDocs] of Saci::Record::Migration.class)
    Saci::Record.connected_to(name) { yield db }
  ensure
    db.close
    File.delete(path) if File.exists?(path)
  end
end

private def ts_seed : Nil
  TsDoc.create!(title: "Creche municipal", body: "Vagas na educação infantil", status: "open")
  TsDoc.create!(title: "Orçamento", body: "Reforma da creche do bairro", status: "open")
  TsDoc.create!(title: "Escola estadual", body: "Merenda escolar <script>alert(1)</script>", status: "closed")
end

describe "Saci::Record::TextSearch SQL" do
  it "builds weighted, immutable tsvector expressions" do
    against = Saci::Record::TextSearch.normalize_against({title: "A", body: "b"})
    Saci::Record::TextSearch.vector_sql(against, "portuguese").should eq(
      %(setweight(to_tsvector('portuguese'::regconfig, coalesce("title"::text, '')), 'A') || ) +
      %(setweight(to_tsvector('portuguese'::regconfig, coalesce("body"::text, '')), 'B'))
    )
    plain = Saci::Record::TextSearch.normalize_against([:title, :body])
    Saci::Record::TextSearch.vector_sql(plain, "simple", "docs").should eq(
      %(to_tsvector('simple'::regconfig, coalesce("docs"."title"::text, '')) || to_tsvector('simple'::regconfig, coalesce("docs"."body"::text, '')))
    )
  end

  it "rejects bad weights, configs and empty column lists" do
    expect_raises(ArgumentError, /weight/) { Saci::Record::TextSearch.normalize_against({title: "E"}) }
    expect_raises(ArgumentError, /at least one column/) { Saci::Record::TextSearch.normalize_against([] of Symbol) }
    expect_raises(ArgumentError, /Invalid text search configuration/) { Saci::Record::TextSearch.validate_config!("x'; DROP TABLE y") }
    expect_raises(ArgumentError, /ranked_by/) { Saci::Record::TextSearch::Options.new([:title], ranked_by: :bm25) }
  end

  it "quotes every word of a user query" do
    words = Saci::Record::TextSearch.terms(%(  creche "d'água" a\\b & | !x:*  ))
    words.should eq(["creche", "d'água", "a\\b", "&", "|", "!x:*"])
    Saci::Record::TextSearch.pg_tsquery_text(words, prefix: true).should eq(
      %('creche':* & 'd''água':* & 'a\\\\b':* & '&':* & '|':* & '!x:*':*)
    )
    Saci::Record::TextSearch.pg_tsquery_text(["a", "b"], any_word: true).should eq("'a' | 'b'")
    Saci::Record::TextSearch.fts5_query_text(["cre", "NEAR(x"], prefix: true).should eq(%q{"cre"* AND "NEAR(x"*})
    Saci::Record::TextSearch.fts5_query_text(["a", "b"], any_word: true).should eq(%("a" OR "b"))
  end

  it "renders SQL literals that survive placeholder rewriting" do
    lit = Saci::Record::TextSearch.literal(%('a' ? b\\), :postgres)
    lit.should eq(%(E'''a'' ? b\\\\'))
    Saci::Record.apply_placeholders("SELECT #{lit} WHERE x = ?", :postgres).should eq("SELECT #{lit} WHERE x = $1")
    Saci::Record::TextSearch.literal("it's", :sqlite).should eq("'it''s'")
  end

  it "renders t.tsvector as a stored generated column on PostgreSQL" do
    t = Saci::Record::TableDefinition.new
    t.tsvector :search_vector, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true
    t.tsvector :plain_vector
    t.unaccent_configs.should eq(["portuguese"])
    t.columns[0].to_sql(:postgres).should eq(
      %q{"search_vector" TSVECTOR GENERATED ALWAYS AS (setweight(to_tsvector('portuguese_unaccent'::regconfig, coalesce("title"::text, '')), 'A') || } +
      %q{setweight(to_tsvector('portuguese_unaccent'::regconfig, coalesce("body"::text, '')), 'B')) STORED}
    )
    t.columns[1].to_sql(:postgres).should eq(%("plain_vector" TSVECTOR))
    expect_raises(ArgumentError, /PostgreSQL-only.*add_search_index/) { t.columns[1].to_sql(:sqlite) }
  end

  it "maps tsvector columns back from the PostgreSQL catalog" do
    Saci::Record::TypeMapping.pg_column_type("USER-DEFINED", "tsvector", "tsvector", nil, false).should eq({:tsvector, nil, nil})
  end

  it "creates the unaccent configuration from the base one's word dictionaries" do
    sqls = Saci::Record::TextSearch.unaccent_config_sql("portuguese")
    sqls[0].should eq("CREATE EXTENSION IF NOT EXISTS unaccent")
    sqls[1].should contain(%(CREATE TEXT SEARCH CONFIGURATION "portuguese_unaccent" (COPY = portuguese)))
    sqls[1].should contain("ALTER MAPPING FOR hword, hword_part, word WITH ")
    Saci::Record::TextSearch.unaccent_config_name("pg_catalog.Portuguese").should eq("portuguese_unaccent")
  end
end

describe "search_scope on SQLite (FTS5)" do
  it "finds, ranks and chains" do
    ts_sqlite do
      ts_seed
      results = TsDoc.search("creche").to_a
      results.map(&.title).should eq(["Creche municipal", "Orçamento"])
      results[0].search_rank.not_nil!.should be > results[1].search_rank.not_nil!
      TsDoc.search("creche").where(status: "open").count.should eq(2)
      TsDoc.where(status: "closed").search("creche").to_a.should be_empty
      TsDoc.search("creche").pluck(:title).should eq(["Creche municipal", "Orçamento"])
      TsDoc.search("creche").limit(1).map(&.title).should eq(["Creche municipal"])
      TsDoc.search({"q[title_cont]" => "Escola"}).result.map(&.title).should eq(["Escola estadual"])
    end
  end

  it "matches prefixes, accents and any word" do
    ts_sqlite do
      ts_seed
      TsDoc.search("cre").count.should eq(2)
      TsDoc.search_exact("cre").count.should eq(0)
      TsDoc.search("educacao").map(&.title).should eq(["Creche municipal"])
      TsDoc.search_exact("creche escola").count.should eq(0)
      TsDoc.search_any("creche escola").count.should eq(3)
    end
  end

  it "treats operator syntax as words and blank queries as no match" do
    ts_sqlite do
      ts_seed
      TsDoc.search(%q{creche" OR NEAR( *}).to_a.should be_empty
      TsDoc.search("   ").count.should eq(0)
      TsDoc.search("").to_a.should be_empty
    end
  end

  it "highlights with escaped HTML" do
    ts_sqlite do
      ts_seed
      doc = TsDoc.search("merenda", highlight: :body).first.not_nil!
      html = doc.search_highlight(:body).not_nil!
      html.should contain("<mark>Merenda</mark>")
      html.should contain("&lt;script&gt;")
      html.should_not contain("<script>")
      doc.search_highlight(:body, start: "<b>", stop: "</b>").not_nil!.should contain("<b>Merenda</b>")
      doc.search_highlight(:title).should be_nil
      TsDoc.find(doc.id).search_rank.should be_nil
      expect_raises(ArgumentError, /not one of the searched columns/) { TsDoc.search("x", highlight: :status) }
    end
  end

  it "rolls the FTS index back" do
    ts_sqlite do |db|
      Saci::Record::Migrator.rollback(db, [TsCreateDocs] of Saci::Record::Migration.class)
      Saci::Record::Introspection.table_exists?(db, "ts_docs_fts").should be_false
    end
  end
end

{% if env("PG_URL") %}
  class TsPgCreateBills < Saci::Record::Migration
    def change
      create_table :ts_pg_bills do |t|
        t.string :title, null: false
        t.text :body
        t.tsvector :search_vector, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true
        t.index :search_vector, using: :gin
      end
      create_table :ts_pg_notes do |t|
        t.string :title
      end
      add_search_index :ts_pg_notes, [:title], config: "portuguese", unaccent: true, column: :tsv
    end
  end

  class TsPgBill < Saci::Record::Base
    table "ts_pg_bills"
    column id : Int64, primary: true
    column title : String
    column body : String

    search_scope :search, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true, prefix: true, column: :search_vector
    search_scope :search_computed, against: {title: "A", body: "B"}, config: "portuguese", unaccent: true, ranked_by: :rank_cd,
      highlight: {max_words: 10, min_words: 3}
    search_scope :search_simple, against: [:title, :body]
  end

  class TsPgNote < Saci::Record::Base
    table "ts_pg_notes"
    column id : Int64, primary: true
    column title : String

    search_scope :search, against: [:title], config: "portuguese", unaccent: true, column: :tsv
  end

  private def ts_pg_reset(db) : Nil
    Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS ts_pg_bills")
    Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS ts_pg_notes")
    Saci::Record.exec_compat(db, "DROP TEXT SEARCH CONFIGURATION IF EXISTS portuguese_unaccent")
    Saci::Record.exec_compat(db, "DELETE FROM schema_migrations WHERE name = 'TsPgCreateBills'") rescue nil
  end

  describe "search_scope on PostgreSQL (tsvector)" do
    it "searches stored and computed vectors with ranking, unaccent and highlights" do
      db = Saci::Record.establish_connection("ts_pg", ENV["PG_URL"])
      begin
        ts_pg_reset(db)
        Saci::Record::Migrator.migrate(db, [TsPgCreateBills] of Saci::Record::Migration.class)
        Saci::Record.connected_to("ts_pg") do
          TsPgBill.create!(title: "Creches municipais", body: "Vagas na Educação Infantil")
          TsPgBill.create!(title: "Orçamento", body: "Reforma da creche do bairro")
          TsPgBill.create!(title: "Merenda", body: "Escola <b>estadual</b> R&D")

          TsPgBill.search("creche").map(&.title).should eq(["Creches municipais", "Orçamento"])
          TsPgBill.search("cre").count.should eq(2)
          TsPgBill.search("educacao infantil").map(&.title).should eq(["Creches municipais"])
          TsPgBill.search("EDUCAÇÃO").map(&.title).should eq(["Creches municipais"])
          TsPgBill.search(%(creche' & !:* | "x)).to_a.should be_empty
          TsPgBill.search("").to_a.should be_empty
          ranked = TsPgBill.search("creche").to_a
          ranked[0].search_rank.not_nil!.should be > ranked[1].search_rank.not_nil!
          TsPgBill.search("creche").pluck(:title).size.should eq(2)
          TsPgBill.where(title: "Orçamento").search("creche").count.should eq(1)

          TsPgBill.search_computed("educacao").map(&.title).should eq(["Creches municipais"])
          TsPgBill.search_simple("creche").map(&.title).should eq(["Orçamento"])

          bill = TsPgBill.search_computed("educacao", highlight: [:body, :title]).first.not_nil!
          bill.search_highlight(:body).not_nil!.should contain("<mark>Educação</mark>")
          bill.search_highlight(:title).should eq("Creches municipais")
          esc = TsPgBill.search_computed("escola", highlight: :body).first.not_nil!.search_highlight(:body).not_nil!
          esc.should contain("<mark>Escola</mark>")
          esc.should_not contain("<b>")
          esc.should contain("R&amp;D")

          TsPgNote.create!(title: "Saúde da família")
          TsPgNote.search("saude").count.should eq(1)
        end

        col = Saci::Record::Introspection.columns(db, "ts_pg_bills").find! { |c| c.name == "search_vector" }
        col.type.should eq(:tsvector)
        col.generated.should be_true
        col.generated_as.not_nil!.should contain("portuguese_unaccent")
        ix = Saci::Record::Introspection.indexes(db, "ts_pg_bills").find! { |i| i.name == "index_ts_pg_bills_on_search_vector" }
        ix.using.should eq("gin")
        Saci::Record::Introspection.indexes(db, "ts_pg_notes").map(&.name).should contain("index_ts_pg_notes_on_tsv")

        Saci::Record.check_schema!(db, [TsPgBill, TsPgNote] of Saci::Record::Base.class, "primary")
          .select(&.includes?("ts_pg_")).should be_empty

        dump = Saci::Record::Schema.dump(db, ENV["PG_URL"])
        dump.should contain("Saci::Record::ColumnDef.new(\"search_vector\", :tsvector, true, nil, false, generated_as: ")
        dump.should contain("Saci::Record::Schema::TypeInfo.new(\"portuguese_unaccent\", \"CREATE TEXT SEARCH CONFIGURATION \\\"portuguese_unaccent\\\" (PARSER = pg_catalog.\\\"default\\\"); ")
        dump.should contain("ADD MAPPING FOR word WITH unaccent, portuguese_stem")

        types = Saci::Record::Schema.types(db).select { |t| t.name == "portuguese_unaccent" }
        tables = Saci::Record::Schema.introspect(db).select(&.name.starts_with?("ts_pg_"))
        ts_pg_reset(db)
        Saci::Record::Schema.load_types(db, types)
        Saci::Record::Schema.load_types(db, types)
        Saci::Record::Schema.load(db, tables)
        Saci::Record.connected_to("ts_pg") do
          TsPgBill.create!(title: "Atenção básica", body: "Posto de saúde")
          TsPgBill.search("atencao").count.should eq(1)
        end
        Saci::Record::Schema.introspect(db).select(&.name.starts_with?("ts_pg_")).map(&.columns.map(&.to_sql(:postgres)))
          .should eq(tables.map(&.columns.map(&.to_sql(:postgres))))
      ensure
        ts_pg_reset(db)
        Saci::Record.remove_connection("ts_pg") rescue nil
      end
    end
  end
{% else %}
  describe "search_scope on PostgreSQL (tsvector)" do
    pending "live PostgreSQL full-text search (set PG_URL at compile time)" do
    end
  end
{% end %}
