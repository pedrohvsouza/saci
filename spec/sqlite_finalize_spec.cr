require "spec"
require "../src/saci"
require "./support/spec_tmp"

describe "SQLite statement finalize" do
  it "closes a database whose statement hit SQLITE_BUSY" do
    path = File.join(SPEC_TMP, "saci_sqlite_finalize_#{Random.rand(1_000_000)}.db")
    db1 = DB.open("sqlite3://#{path}")
    db2 = DB.open("sqlite3://#{path}")
    begin
      db1.exec("CREATE TABLE finalize_probe (value TEXT)")
      db2.exec("BEGIN IMMEDIATE")
      db2.exec("INSERT INTO finalize_probe (value) VALUES ('held')")

      expect_raises(SQLite3::Exception, /locked/) do
        db1.exec("INSERT INTO finalize_probe (value) VALUES ('blocked')")
      end

      # Finalizing the failed statement reports SQLITE_BUSY even though it
      # freed the statement; closing must not raise or crash on a second close.
      db1.close
      db1.close
    ensure
      begin
        db2.exec("ROLLBACK")
      rescue
      end
      db2.close rescue nil
      File.delete(path) if File.exists?(path)
    end
  end
end
