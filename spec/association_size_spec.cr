require "spec"
require "../src/saci"
require "../src/saci/testing"
require "./support/spec_tmp"

class SzShelf < Saci::Record::Base
  column id : Int64, primary: true
  column label : String
  column sz_books_count : Int64, default: 0

  has_many :sz_books
end

class SzBook < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column sz_shelf_id : Int64

  belongs_to :sz_shelf, counter_cache: true
end

class SzBin < Saci::Record::Base
  column id : Int64, primary: true
  column label : String

  has_many :sz_items
end

class SzItem < Saci::Record::Base
  column id : Int64, primary: true
  column name : String
  column sz_bin_id : Int64

  belongs_to :sz_bin
end

private def sz_queries(&) : Int32
  Saci::Testing::Queries.measure { yield }[1]
end

describe "association size, empty? and any?" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_assoc_size_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE sz_shelves (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT, sz_books_count INTEGER NOT NULL DEFAULT 0)")
    db.exec("CREATE TABLE sz_books (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, sz_shelf_id INTEGER)")
    db.exec("CREATE TABLE sz_bins (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT)")
    db.exec("CREATE TABLE sz_items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, sz_bin_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "reads the counter cache without a query" do
    shelf = SzShelf.create!(label: "a")
    2.times { |i| SzBook.create!(title: "b#{i}", sz_shelf_id: shelf.id) }
    shelf = SzShelf.find(shelf.id)
    sz_queries do
      shelf.sz_books.size.should eq(2)
      shelf.sz_books.empty?.should be_false
      shelf.sz_books.any?.should be_true
      shelf.sz_books.none?.should be_false
    end.should eq(0)
  end

  it "uses preloaded records without a query" do
    bin = SzBin.create!(label: "x")
    3.times { |i| SzItem.create!(name: "i#{i}", sz_bin_id: bin.id) }
    SzBin.create!(label: "empty")
    bins = SzBin.includes(:sz_items).order(:id).to_a
    sz_queries do
      bins[0].sz_items.size.should eq(3)
      bins[1].sz_items.empty?.should be_true
      bins[1].sz_items.any?.should be_false
    end.should eq(0)
  end

  it "counts with one query when nothing is loaded and there is no counter cache" do
    bin = SzBin.create!(label: "x")
    2.times { |i| SzItem.create!(name: "i#{i}", sz_bin_id: bin.id) }
    sz_queries { bin.sz_items.size.should eq(2) }.should eq(1)
    sz_queries { bin.sz_items.empty?.should be_false }.should eq(1)
    sz_queries { bin.sz_items.any?.should be_true }.should eq(1)
  end

  it "ignores the counter cache on scopes chained from the association" do
    shelf = SzShelf.create!(label: "a")
    SzBook.create!(title: "keep", sz_shelf_id: shelf.id)
    SzBook.create!(title: "skip", sz_shelf_id: shelf.id)
    shelf = SzShelf.find(shelf.id)
    shelf.sz_books.where(title: "keep").size.should eq(1)
  end

  it "keeps the in-memory counter in step when creating through the association" do
    shelf = SzShelf.create!(label: "a")
    shelf.sz_books.create(title: "one")
    shelf.sz_books.create(title: "two")
    shelf.sz_books_count.should eq(2)
    shelf.changed?.should be_false
    sz_queries { shelf.sz_books.size.should eq(2) }.should eq(0)
    SzShelf.find(shelf.id).sz_books_count.should eq(2)
  end

  it "answers none relations without a query" do
    sz_queries do
      SzItem.none.size.should eq(0)
      SzItem.none.empty?.should be_true
    end.should eq(0)
  end
end
