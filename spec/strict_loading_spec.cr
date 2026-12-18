require "spec"
require "../src/saci"
require "./support/spec_tmp"

class SlAuthor < Saci::Record::Base
  column id : Int64, primary: true
  column name : String

  has_many :sl_posts
  has_one :sl_profile
end

class SlPost < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column sl_author_id : Int64

  belongs_to :sl_author
  has_many :sl_comments
end

class SlComment < Saci::Record::Base
  column id : Int64, primary: true
  column body : String
  column sl_post_id : Int64

  belongs_to :sl_post
end

class SlProfile < Saci::Record::Base
  column id : Int64, primary: true
  column bio : String
  column sl_author_id : Int64

  strict_loading_by_default
  belongs_to :sl_author
end

describe "strict loading" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_strict_loading_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE sl_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE sl_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, sl_author_id INTEGER)")
    db.exec("CREATE TABLE sl_comments (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT, sl_post_id INTEGER)")
    db.exec("CREATE TABLE sl_profiles (id INTEGER PRIMARY KEY AUTOINCREMENT, bio TEXT, sl_author_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each do
    Saci::Record.clean_database!
    author = SlAuthor.create!(name: "ann")
    post = SlPost.create!(title: "p", sl_author_id: author.id)
    SlComment.create!(body: "c", sl_post_id: post.id)
    SlProfile.create!(bio: "b", sl_author_id: author.id)
  end

  it "raises on lazy loads of records from a strict_loading query" do
    post = SlPost.strict_loading.to_a.first
    post.strict_loading?.should be_true
    ex = expect_raises(Saci::Record::StrictLoadingViolationError) { post.sl_author }
    ex.message.should eq("SlPost is marked for strict loading. The sl_author association cannot be lazily loaded.")
    expect_raises(Saci::Record::StrictLoadingViolationError) { post.sl_comments.to_a }
  end

  it "keeps the flag through chained scopes" do
    SlPost.strict_loading.where(title: "p").order(:id).first.not_nil!.strict_loading?.should be_true
    SlPost.where(title: "p").first.not_nil!.strict_loading?.should be_false
  end

  it "allows preloaded associations and makes preloaded records strict" do
    post = SlPost.strict_loading.includes(:sl_author, :sl_comments).to_a.first
    post.sl_author.not_nil!.name.should eq("ann")
    comments = post.sl_comments.to_a
    comments.size.should eq(1)
    comments.first.sl_post.should be(post)
    author = post.sl_author.not_nil!
    author.strict_loading?.should be_true
    expect_raises(Saci::Record::StrictLoadingViolationError) { author.sl_profile }
  end

  it "marks single records with strict_loading!" do
    author = SlAuthor.find(SlAuthor.all.to_a.first.id).strict_loading!
    expect_raises(Saci::Record::StrictLoadingViolationError) { author.sl_posts.to_a }
    author.strict_loading!(false)
    author.sl_posts.to_a.size.should eq(1)
  end

  it "applies strict_loading_by_default to every instance" do
    profile = SlProfile.all.to_a.first
    profile.strict_loading?.should be_true
    expect_raises(Saci::Record::StrictLoadingViolationError) { profile.sl_author }
    SlProfile.includes(:sl_author).to_a.first.sl_author.not_nil!.name.should eq("ann")
  end

  describe "mode: :n_plus_one_only" do
    it "lets a record loaded alone load its associations" do
      post = SlPost.strict_loading(mode: :n_plus_one_only).where(title: "p").to_a.first
      post.strict_loading_mode.should eq(:n_plus_one_only)
      post.sl_author.not_nil!.name.should eq("ann")
      post.sl_comments.to_a.size.should eq(1)
    end

    it "raises for records loaded together" do
      SlPost.create!(title: "q", sl_author_id: SlAuthor.all.to_a.first.id)
      posts = SlPost.strict_loading(mode: :n_plus_one_only).to_a
      posts.size.should eq(2)
      posts.first.strict_loading_mode.should eq(:all)
      expect_raises(Saci::Record::StrictLoadingViolationError) { posts.first.sl_author }
    end

    it "passes the mode down to what a record loads" do
      post = SlPost.find(SlPost.all.to_a.first.id).strict_loading!(mode: :n_plus_one_only)
      SlComment.create!(body: "d", sl_post_id: post.id)
      comments = post.sl_comments.to_a
      comments.size.should eq(2)
      comments.first.strict_loading_mode.should eq(:all)
      author = post.sl_author.not_nil!
      author.strict_loading_mode.should eq(:n_plus_one_only)
      author.sl_posts.to_a.first.strict_loading_mode.should eq(:n_plus_one_only)
    end

    it "rejects unknown modes" do
      expect_raises(ArgumentError, /:all or :n_plus_one_only/) { SlPost.strict_loading(mode: :sometimes) }
    end
  end

  it "does not get in the way of nil foreign keys or counts" do
    post = SlPost.strict_loading.to_a.first
    post.sl_comments.size.should eq(1)
  end
end
