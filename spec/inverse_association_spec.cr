require "spec"
require "../src/saci"
require "../src/saci/testing"
require "./support/spec_tmp"

class InvAuthor < Saci::Record::Base
  column id : Int64, primary: true
  column name : String

  has_many :inv_posts
  has_one :inv_profile
  has_many :inv_notes, as: :notable
end

class InvPost < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column inv_author_id : Int64

  belongs_to :inv_author
end

class InvProfile < Saci::Record::Base
  column id : Int64, primary: true
  column bio : String
  column inv_author_id : Int64

  belongs_to :inv_author
end

class InvNote < Saci::Record::Base
  column id : Int64, primary: true
  column body : String
  column notable_id : Int64
  column notable_type : String

  belongs_to :notable, polymorphic: true
end

class InvCategory < Saci::Record::Base
  column id : Int64, primary: true
  column name : String
  column parent_id : Int64

  belongs_to :parent, class_name: "InvCategory", foreign_key: "parent_id"
  has_many :children, class_name: "InvCategory", foreign_key: "parent_id"
end

private def inv_queries(&) : Int32
  Saci::Testing::Queries.measure { yield }[1]
end

private def inv_seed : InvAuthor
  author = InvAuthor.create!(name: "ann")
  3.times { |i| InvPost.create!(title: "p#{i}", inv_author_id: author.id) }
  InvProfile.create!(bio: "hi", inv_author_id: author.id)
  2.times { |i| InvNote.create!(body: "n#{i}", notable_id: author.id, notable_type: "InvAuthor") }
  author
end

describe "automatic inverse associations" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_inverse_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE inv_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE inv_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, inv_author_id INTEGER)")
    db.exec("CREATE TABLE inv_profiles (id INTEGER PRIMARY KEY AUTOINCREMENT, bio TEXT, inv_author_id INTEGER)")
    db.exec("CREATE TABLE inv_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, notable_id INTEGER, notable_type TEXT)")
    db.exec("CREATE TABLE inv_categories (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, parent_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "fills belongs_to on records loaded through has_many" do
    author = inv_seed
    posts = author.inv_posts.to_a
    inv_queries { posts.each { |p| p.inv_author.not_nil!.name.should eq("ann") } }.should eq(0)
    posts.first.inv_author.should be(author)
  end

  it "fills belongs_to while iterating the association" do
    author = inv_seed
    inv_queries { author.inv_posts.each { |p| p.inv_author.not_nil!.id.should eq(author.id) } }.should eq(1)
  end

  it "fills belongs_to on has_many children preloaded with includes" do
    inv_seed
    authors = InvAuthor.includes(:inv_posts).to_a
    inv_queries do
      authors.each { |a| a.inv_posts.each { |p| p.inv_author.should be(a) } }
    end.should eq(0)
  end

  it "fills belongs_to on has_one, loaded and preloaded" do
    author = inv_seed
    profile = author.inv_profile.not_nil!
    inv_queries { profile.inv_author.should be(author) }.should eq(0)

    preloaded = InvAuthor.includes(:inv_profile).to_a.first
    inv_queries { preloaded.inv_profile.not_nil!.inv_author.should be(preloaded) }.should eq(0)
  end

  it "fills a polymorphic belongs_to through has_many as:" do
    author = inv_seed
    notes = author.inv_notes.to_a
    notes.size.should eq(2)
    inv_queries { notes.each { |n| n.notable.should be(author) } }.should eq(0)
  end

  it "fills self-referential parents" do
    root = InvCategory.create!(name: "root")
    InvCategory.create!(name: "leaf", parent_id: root.id)
    kids = root.children.to_a
    inv_queries { kids.first.parent.should be(root) }.should eq(0)
  end

  it "stops using the cached parent when the foreign key changes" do
    author = inv_seed
    other = InvAuthor.create!(name: "bob")
    post = author.inv_posts.to_a.first
    post.inv_author_id = other.id
    post.inv_author.not_nil!.name.should eq("bob")
    post.inv_author_id = nil
    post.inv_author.should be_nil
  end

  it "does not fill the inverse on scoped queries built from the association" do
    author = inv_seed
    posts = author.inv_posts.where(title: "p1").to_a
    posts.size.should eq(1)
    posts.first.inv_author.not_nil!.id.should eq(author.id)
  end
end

describe "polymorphic belongs_to cache" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_inverse_poly_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE inv_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE inv_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, notable_id INTEGER, notable_type TEXT)")
  end

  after_all do
    Saci::Record.connection.close
  end

  it "stops using the cached record when the type or id changes" do
    ann = InvAuthor.create!(name: "ann")
    bob = InvAuthor.create!(name: "bob")
    InvNote.create!(body: "n", notable_id: ann.id, notable_type: "InvAuthor")
    note = ann.inv_notes.to_a.first
    note.notable.should be(ann)
    note.notable_id = bob.id
    note.notable.as(InvAuthor).name.should eq("bob")
  end
end

describe "reload and associations" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_reload_assoc_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE inv_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE inv_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, inv_author_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  it "drops preloaded associations" do
    author = InvAuthor.create!(name: "ann")
    InvPost.create!(title: "p0", inv_author_id: author.id)
    loaded = InvAuthor.includes(:inv_posts).to_a.first
    InvPost.create!(title: "p1", inv_author_id: author.id)
    loaded.inv_posts.to_a.size.should eq(1)
    loaded.reload.inv_posts.to_a.size.should eq(2)
  end
end
