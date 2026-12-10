require "spec"
require "../src/saci"
require "../src/saci/support/instrumentation"

{% if env("PG_URL") %}
  require "pg"
{% end %}

COPY_DB_PATH = "/tmp/saci_copy_from_spec_#{Process.pid}.db"

class CopySchool < Saci::Record::Base
  table "copy_schools"
  column id : Int64, primary: true
  column code : String
  column name : String
  column capacity : Int32
  column area : Float64
  column budget : Decimal
  column public : Bool
  column opened_at : Time
  column tags : Array(String)
  column status : Int32
  timestamps

  model_enum status: {planned: 0, open: 1}
end

class CopyNote < Saci::Record::Base
  table "copy_notes"
  column id : Int64, primary: true
  column body : String
end

private def copy_sqlite : DB::Database
  Saci::Record.connection.as(DB::Database)
end

private def copy_csv(rows : Int32) : IO::Memory
  io = IO::Memory.new
  io << "code,name,capacity\n"
  rows.times { |i| io << i << ",\"School, #" << i << "\"," << (i % 500) << '\n' }
  io.rewind
  io
end

describe "Saci::Record.copy_from" do
  previous_primary = nil.as(DB::Database?)

  before_all do
    previous_primary = Saci::Record.database("primary") rescue nil
    File.delete(COPY_DB_PATH) if File.exists?(COPY_DB_PATH)
    Saci::Record.connection = DB.open("sqlite3://#{COPY_DB_PATH}")
    copy_sqlite.exec("CREATE TABLE copy_schools (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT, name TEXT, capacity INTEGER, area REAL, budget TEXT_DECIMAL, public INTEGER, opened_at TEXT, tags TEXT, status INTEGER, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)")
    copy_sqlite.exec("CREATE TABLE copy_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT)")
  end

  after_all do
    previous_primary.try { |db| Saci::Record.assign_primary(db) }
    File.delete(COPY_DB_PATH) if File.exists?(COPY_DB_PATH)
  end

  before_each do
    copy_sqlite.exec("DELETE FROM copy_schools")
    copy_sqlite.exec("DELETE FROM copy_notes")
  end

  describe "on SQLite (batched INSERT fallback)" do
    it "loads row arrays and tuples, keeping nil as NULL" do
      n = Saci::Record.copy_from("copy_notes", [:body], [{"a"}, {nil}, {"c, \"quoted\""}])
      n.should eq(3)
      CopyNote.all.order(:id).map(&.body).should eq(["a", nil, "c, \"quoted\""])
    end

    it "loads tens of thousands of CSV rows in batches" do
      Saci::Record.copy_from("copy_notes", ["body"], (1..30_000).map { |i| ["note #{i}"] }, batch_size: 700).should eq(30_000)
      CopyNote.count.should eq(30_000)
      CopyNote.where(body: "note 29999").exists?.should be_true
    end

    it "parses CSV IO with a header, quotes, delimiters and NULL markers" do
      io = IO::Memory.new("body\n\"x;y\"\n\nNA\nplain\n")
      Saci::Record.copy_from(:copy_notes, [:body], io, header: true).should eq(3)
      CopyNote.all.order(:id).map(&.body).should eq(["x;y", "NA", "plain"])
      copy_sqlite.exec("DELETE FROM copy_notes")
      Saci::Record.copy_from(:copy_notes, [:body], IO::Memory.new("a\nNA\n"), null: "NA").should eq(2)
      CopyNote.all.order(:id).map(&.body).should eq(["a", nil])
    end

    it "parses the text format (tabs, \\N and escapes)" do
      io = IO::Memory.new("x\\ty\n\\N\nline\\nbreak\n\\.\nignored\n")
      Saci::Record.copy_from(:copy_notes, [:body], io, format: :text).should eq(3)
      CopyNote.all.order(:id).map(&.body).should eq(["x\ty", nil, "line\nbreak"])
    end

    it "rejects binary, unknown formats, bad row widths and empty column lists" do
      expect_raises(ArgumentError, /binary needs PostgreSQL/) do
        Saci::Record.copy_from(:copy_notes, [:body], IO::Memory.new(""), format: :binary)
      end
      expect_raises(ArgumentError, /Unknown copy_from format/) do
        Saci::Record.copy_from(:copy_notes, [:body], IO::Memory.new(""), format: :json)
      end
      expect_raises(ArgumentError, /expected 1/) do
        Saci::Record.copy_from(:copy_notes, [:body], [{"a", "b"}])
      end
      expect_raises(ArgumentError, /at least one column/) do
        Saci::Record.copy_from(:copy_notes, [] of String, [{"a"}])
      end
    end

    it "is atomic: a failing batch loads nothing" do
      copy_sqlite.exec("CREATE TABLE IF NOT EXISTS copy_strict (v INTEGER NOT NULL)")
      expect_raises(Exception) do
        Saci::Record.copy_from(:copy_strict, [:v], (1..2_000).map { |i| [i == 1_500 ? nil : i] }, batch_size: 100)
      end
      Saci::Record.select_value("SELECT count(*) FROM copy_strict").should eq(0)
    end

    it "converts values to the model's column types" do
      CopySchool.copy_from([
        {code: "1", name: "Central", capacity: "300", area: "2.5", budget: "1234.56", public: "t", opened_at: "2024-05-01 10:30:00", tags: %(["a","b"]), status: "open"},
        {code: "2", name: "Norte", capacity: "", area: nil, budget: "", public: "false", opened_at: "2024-06-01", tags: nil, status: :planned},
      ]).should eq(2)
      central, norte = CopySchool.order(:code).to_a
      central.capacity.should eq(300)
      central.area.should eq(2.5)
      central.budget.should eq(BigDecimal.new("1234.56"))
      central.public.should be_true
      central.opened_at.should eq(Time.utc(2024, 5, 1, 10, 30))
      central.tags.should eq(["a", "b"])
      central.open?.should be_true
      central.created_at.should_not be_nil
      norte.capacity.should be_nil
      norte.budget.should be_nil
      norte.public.should be_false
      norte.opened_at.should eq(Time.utc(2024, 6, 1))
      norte.planned?.should be_true
    end

    it "accepts positional rows with columns:, hashes with string keys and streamed rows" do
      CopySchool.copy_from([{"3", "A"}, ["4", "B"]], columns: [:code, :name]).should eq(2)
      CopySchool.copy_from([{"code" => "5", "capacity" => 10}]).should eq(1)
      CopySchool.copy_from((6..8).each.map { |i| {code: i.to_s} }, columns: %w[code]).should eq(3)
      CopySchool.order(:code).map(&.code).should eq(%w[3 4 5 6 7 8])
      CopySchool.find_by!(code: "5").capacity.should eq(10)
    end

    it "loads a CSV file through the model, naming columns from the header" do
      CopySchool.copy_from(copy_csv(20_000), header: true).should eq(20_000)
      CopySchool.count.should eq(20_000)
      school = CopySchool.find_by!(code: "19999")
      school.name.should eq("School, #19999")
      school.capacity.should eq(19999 % 500)
    end

    it "raises on unknown columns, unconvertible values and missing columns" do
      expect_raises(Saci::Record::UnknownAttributeError, /nope/) do
        CopySchool.copy_from([{nope: 1}])
      end
      expect_raises(ArgumentError, /cannot convert "many" to Int32/) do
        CopySchool.copy_from([{capacity: "many"}])
      end
      expect_raises(ArgumentError, /cannot convert "someday" to Time/) do
        CopySchool.copy_from([{opened_at: "someday"}])
      end
      expect_raises(ArgumentError, /is not a valid status/) do
        CopySchool.copy_from([{status: "closed"}])
      end
      expect_raises(ArgumentError, /columns: or header: true/) do
        CopySchool.copy_from(IO::Memory.new("1\n"))
      end
      CopySchool.count.should eq(0)
    end

    it "joins an open transaction" do
      Saci::Record.transaction do
        Saci::Record.copy_from(:copy_notes, [:body], [{"inside"}])
        CopyNote.count.should eq(1)
        raise DB::Rollback.new
      end
      CopyNote.count.should eq(0)
    end
  end

  {% if env("PG_URL") %}
    describe "on PostgreSQL (COPY FROM STDIN)" do
      it "streams CSV, text and rows through COPY with type round-trips" do
        Saci::Record.establish_connection("copy_pg", ENV["PG_URL"])
        begin
          Saci::Record.connected_to("copy_pg") do
            conn = Saci::Record.connection
            Saci::Record.exec_compat(conn, "DROP TABLE IF EXISTS copy_schools")
            Saci::Record.exec_compat(conn, "DROP TABLE IF EXISTS copy_notes")
            Saci::Record.exec_compat(conn, "CREATE TABLE copy_schools (id BIGSERIAL PRIMARY KEY, code TEXT, name TEXT, capacity INTEGER, area DOUBLE PRECISION, budget NUMERIC(12,2), public BOOLEAN, opened_at TIMESTAMP, tags TEXT[], status INTEGER, created_at TIMESTAMP NOT NULL, updated_at TIMESTAMP NOT NULL)")
            Saci::Record.exec_compat(conn, "CREATE TABLE copy_notes (id BIGSERIAL PRIMARY KEY, body TEXT, data BYTEA, n INTEGER CHECK (n < 100000))")

            seen = [] of String
            sub = Saci::Notifications.subscribe("sql.saci") { |e| seen << e["sql"].to_s }
            begin
              Saci::Record.copy_from("copy_notes", %w[body], IO::Memory.new("body\nhello\n\"a,b\"\n\n\"\"\n"), header: true).should eq(4)
            ensure
              Saci::Notifications.unsubscribe(sub)
            end
            seen.should eq([%(COPY "copy_notes" ("body") FROM STDIN WITH (FORMAT csv, HEADER true))])
            Saci::Record.select_values("SELECT body FROM copy_notes ORDER BY id").should eq(["hello", "a,b", nil, ""] of Saci::Record::Value)

            Saci::Record.exec_compat(conn, "TRUNCATE copy_notes")
            Saci::Record.copy_from("copy_notes", %w[body n], IO::Memory.new("x\\ty|1\n\\N|2\n"), format: :text, delimiter: '|').should eq(2)
            Saci::Record.select_rows("SELECT body, n FROM copy_notes ORDER BY id").should eq([["x\ty", 1] of Saci::Record::Value, [nil, 2] of Saci::Record::Value])

            Saci::Record.exec_compat(conn, "TRUNCATE copy_notes")
            Saci::Record.copy_from("copy_notes", %w[body data n], [{"q\"uote", Bytes[0, 255, 10], 7}, {nil, nil, nil}]).should eq(2)
            Saci::Record.select_rows("SELECT body, data, n FROM copy_notes ORDER BY id").should eq([["q\"uote", Bytes[0, 255, 10], 7] of Saci::Record::Value, [nil, nil, nil] of Saci::Record::Value])

            CopySchool.copy_from([
              {code: "1", name: "Central", capacity: "300", area: "2.5", budget: "1234.56", public: "t", opened_at: "2024-05-01 10:30:00.123456", tags: %w[a b,c "d"], status: "open"},
              {code: "2", name: nil, capacity: 5, area: 1.0 / 3, budget: BigDecimal.new("0.10"), public: false, opened_at: Time.utc(2020, 1, 1), tags: [] of String, status: 0},
            ]).should eq(2)
            central, other = CopySchool.order(:code).to_a
            central.capacity.should eq(300)
            central.budget.should eq(BigDecimal.new("1234.56"))
            central.public.should be_true
            central.opened_at.should eq(Time.utc(2024, 5, 1, 10, 30, 0, nanosecond: 123_456_000))
            central.tags.should eq(["a", "b,c", "\"d\""])
            central.open?.should be_true
            other.name.should be_nil
            other.area.should eq(1.0 / 3)
            other.opened_at.should eq(Time.utc(2020, 1, 1))
            other.tags.should eq([] of String)
          end
        ensure
          Saci::Record.remove_connection("copy_pg")
        end
      end

      it "loads tens of thousands of rows and stays usable after errors" do
        Saci::Record.establish_connection("copy_pg", ENV["PG_URL"])
        begin
          Saci::Record.connected_to("copy_pg") do
            conn = Saci::Record.connection
            Saci::Record.exec_compat(conn, "TRUNCATE copy_schools")
            CopySchool.copy_from(copy_csv(50_000), header: true).should eq(50_000)
            Saci::Record.select_value("SELECT count(*) FROM copy_schools WHERE created_at IS NOT NULL").should eq(50_000)
            CopySchool.find_by!(code: "49999").name.should eq("School, #49999")

            Saci::Record.exec_compat(conn, "TRUNCATE copy_notes")
            Saci::Record.copy_from("copy_notes", %w[n], (1..60_000).each.map { |i| {i} }).should eq(60_000)
            Saci::Record.select_value("SELECT sum(n) FROM copy_notes").to_s.should eq((60_000_i64 * 60_001 // 2).to_s)

            Saci::Record.exec_compat(conn, "TRUNCATE copy_notes")
            expect_raises(Exception, /copy_notes_n_check/) do
              Saci::Record.copy_from("copy_notes", %w[n], (99_990..100_010).map { |i| [i] })
            end
            expect_raises(Exception, /boom/) do
              Saci::Record.copy_from("copy_notes", %w[n], (1..10).each.map { |i| i == 5 ? raise("boom") : {i} })
            end
            Saci::Record.select_value("SELECT count(*) FROM copy_notes").should eq(0)
            Saci::Record.select_value("SELECT 1").should eq(1)

            Saci::Record.transaction do
              Saci::Record.copy_from("copy_notes", %w[n], [{1}, {2}])
              Saci::Record.select_value("SELECT count(*) FROM copy_notes").should eq(2)
              raise DB::Rollback.new
            end
            Saci::Record.select_value("SELECT count(*) FROM copy_notes").should eq(0)
            Saci::Record.exec_compat(conn, "DROP TABLE copy_notes")
            Saci::Record.exec_compat(conn, "DROP TABLE copy_schools")
          end
        ensure
          Saci::Record.remove_connection("copy_pg")
        end
      end
    end
  {% end %}
end
