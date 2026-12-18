require "spec"
require "../src/saci"
require "./support/spec_tmp"

describe "Saci::Record.connection= with a closed database" do
  it "raises instead of touching the freed handles" do
    db = DB.open("sqlite3://#{SPEC_TMP}/saci_closed_db_test.db")
    Saci::Record.connection = db
    db.saci_closed?.should be_false
    db.close
    db.saci_closed?.should be_true
    expect_raises(ArgumentError, /closed database/) { Saci::Record.connection = db }
    expect_raises(ArgumentError, /closed database/) { Saci::Record::Base.connection = db }

    fresh = DB.open("sqlite3://#{SPEC_TMP}/saci_closed_db_test.db")
    Saci::Record.connection = fresh
    Saci::Record.connection.scalar("SELECT 1").should eq(1)
    fresh.close
  end
end
