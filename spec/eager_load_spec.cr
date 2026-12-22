require "spec"
require "../src/saci"
require "../src/saci/testing"
require "./support/spec_tmp"

class ElAuthor < Saci::Record::Base
  column id : Int64, primary: true
  column name : String

  has_many :el_posts
  has_one :el_profile
end

class ElPost < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column el_author_id : Int64

  belongs_to :el_author
  has_many :el_comments
  has_many :el_visible_comments, foreign_key: "el_post_id"
end

class ElComment < Saci::Record::Base
  column id : Int64, primary: true
  column body : String
  column el_post_id : Int64
  column hidden : Bool

  belongs_to :el_post
end

class ElProfile < Saci::Record::Base
  column id : Int64, primary: true
  column bio : String
  column el_author_id : Int64

  belongs_to :el_author
end

class ElVisibleComment < Saci::Record::Base
  table "el_comments"
  column id : Int64, primary: true
  column body : String
  column el_post_id : Int64
  column hidden : Bool

  default_scope { where(hidden: false) }
end

private def el_selects(&) : Int32
  Saci::Testing::Queries.measure { yield }[1]
end

private def el_seed : Nil
  ann = ElAuthor.create!(name: "ann")
  bob = ElAuthor.create!(name: "bob")
  ElAuthor.create!(name: "cy")
  ElProfile.create!(bio: "a", el_author_id: ann.id)
  p1 = ElPost.create!(title: "p1", el_author_id: ann.id)
  p2 = ElPost.create!(title: "p2", el_author_id: ann.id)
  ElPost.create!(title: "p3", el_author_id: bob.id)
  ElComment.create!(body: "c1", el_post_id: p1.id, hidden: false)
  ElComment.create!(body: "c2", el_post_id: p1.id, hidden: true)
  ElComment.create!(body: "c3", el_post_id: p2.id, hidden: false)
end

describe "eager_load" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_eager_load_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE el_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE el_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, el_author_id INTEGER)")
    db.exec("CREATE TABLE el_comments (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, el_post_id INTEGER, hidden INTEGER)")
    db.exec("CREATE TABLE el_profiles (id INTEGER PRIMARY KEY AUTOINCREMENT, bio TEXT, el_author_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each do
    Saci::Record.clean_database!
    el_seed
  end

  it "loads a belongs_to in the same query" do
    posts = [] of ElPost
    el_selects { posts = ElPost.eager_load(:el_author).order(:id).to_a }.should eq(1)
    el_selects { posts.map { |p| p.el_author.not_nil!.name }.should eq(["ann", "ann", "bob"]) }.should eq(0)
    posts[0].el_author.should be(posts[1].el_author)
  end

  it "loads a has_many in the same query and merges repeated rows" do
    authors = [] of ElAuthor
    el_selects { authors = ElAuthor.eager_load(:el_posts).order(:id).to_a }.should eq(1)
    authors.map(&.name).should eq(["ann", "bob", "cy"])
    el_selects do
      authors.map { |a| a.el_posts.to_a.map(&.title.to_s).sort }.should eq([["p1", "p2"], ["p3"], [] of String])
      authors[0].el_posts.to_a.first.el_author.should be(authors[0])
    end.should eq(0)
  end

  it "loads a has_one and several associations at once" do
    authors = [] of ElAuthor
    el_selects { authors = ElAuthor.eager_load(:el_posts, :el_profile).to_a }.should eq(1)
    authors.size.should eq(3)
    el_selects do
      authors[0].el_profile.not_nil!.bio.should eq("a")
      authors[0].el_posts.size.should eq(2)
      authors[1].el_profile.should be_nil
      authors[2].el_posts.to_a.should be_empty
    end.should eq(0)
  end

  it "filters and counts on the joined table" do
    query = ElPost.eager_load(:el_author).where("el_authors.name = ?", "bob")
    query.to_a.map(&.title).should eq(["p3"])
    query.count.should eq(1)
  end

  it "keeps includes and nested includes working beside it" do
    posts = ElPost.eager_load(:el_author).includes(:el_comments).order(:id).to_a
    el_selects do
      posts.map(&.el_comments.to_a.size).should eq([2, 1, 0])
      posts[0].el_author.not_nil!.name.should eq("ann")
    end.should eq(0)
  end

  it "preloads has_many groups with empty and uneven child counts" do
    authors = ElAuthor.includes(:el_posts).order(:id).to_a
    el_selects do
      authors.map { |a| a.el_posts.to_a.map(&.title.to_s).sort }.should eq([["p1", "p2"], ["p3"], [] of String])
    end.should eq(0)
  end

  it "falls back to a preload query for targets with a default scope" do
    posts = ElPost.eager_load(:el_visible_comments).order(:id).to_a
    posts.map(&.title).should eq(["p1", "p2", "p3"])
    el_selects { posts.map(&.el_visible_comments.to_a.map(&.body)).should eq([["c1"], ["c3"], [] of String]) }.should eq(0)
  end

  it "falls back for a has_many with a limit" do
    authors = ElAuthor.eager_load(:el_posts).order(:id).limit(1).to_a
    authors.first.el_posts.to_a.size.should eq(2)
  end

  it "is dropped by without" do
    posts = ElPost.eager_load(:el_author).without(:el_author).to_a
    el_selects { posts.first.el_author }.should eq(1)
  end
end
