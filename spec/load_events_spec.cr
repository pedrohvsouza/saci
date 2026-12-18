require "spec"
require "../src/saci"
require "./support/spec_tmp"

class LeAuthor < Saci::Record::Base
  column id : Int64, primary: true
  column name : String

  has_many :le_posts
  has_one :le_profile
  has_many :le_post_tags, through: :le_posts
  has_and_belongs_to_many :le_groups, join_table: "le_authors_groups"
end

class LePost < Saci::Record::Base
  column id : Int64, primary: true
  column title : String
  column le_author_id : Int64

  belongs_to :le_author
  has_many :le_post_tags
end

class LePostTag < Saci::Record::Base
  column id : Int64, primary: true
  column label : String
  column le_post_id : Int64

  belongs_to :le_post
end

class LeProfile < Saci::Record::Base
  column id : Int64, primary: true
  column bio : String
  column le_author_id : Int64

  belongs_to :le_author
end

class LeGroup < Saci::Record::Base
  column id : Int64, primary: true
  column name : String
end

class LeRecorder < Saci::Record::LoadListener
  getter events = [] of String

  def records_loaded(klass : Saci::Record::Base.class, records : Array(Saci::Record::Base)) : Nil
    @events << "loaded #{klass.name} #{records.size}"
  end

  def lazy_load(owner : Saci::Record::Base, assoc : String) : Nil
    @events << "lazy #{owner.class.name}.#{assoc}"
  end

  def lazy_count(owner : Saci::Record::Base, assoc : String) : Nil
    @events << "count #{owner.class.name}.#{assoc}"
  end

  def preloaded(klass : Saci::Record::Base.class, owners : Array(Saci::Record::Base), assoc : String) : Nil
    @events << "preloaded #{klass.name}.#{assoc} #{owners.size}"
  end

  def preloaded_read(owner : Saci::Record::Base, assoc : String) : Nil
    @events << "read #{owner.class.name}.#{assoc}"
  end
end

private def le_record(&) : Array(String)
  recorder = LeRecorder.new
  Saci::Record.add_load_listener(recorder)
  begin
    yield
  ensure
    Saci::Record.remove_load_listener(recorder)
  end
  recorder.events
end

private def le_seed : LeAuthor
  author = LeAuthor.create!(name: "ann")
  2.times do |i|
    post = LePost.create!(title: "p#{i}", le_author_id: author.id)
    LePostTag.create!(label: "t#{i}", le_post_id: post.id)
  end
  LeProfile.create!(bio: "hi", le_author_id: author.id)
  group = LeGroup.create!(name: "g")
  Saci::Record.connection.exec("INSERT INTO le_authors_groups (le_author_id, le_group_id) VALUES (?, ?)", author.id, group.id)
  author
end

describe "Saci::Record load events" do
  before_all do
    Saci::Record::Base.connection = DB.open("sqlite3://#{SPEC_TMP}/saci_load_events_test.db")
    db = Saci::Record.connection
    db.exec("CREATE TABLE le_authors (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE le_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT, le_author_id INTEGER)")
    db.exec("CREATE TABLE le_post_tags (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT, le_post_id INTEGER)")
    db.exec("CREATE TABLE le_profiles (id INTEGER PRIMARY KEY AUTOINCREMENT, bio TEXT, le_author_id INTEGER)")
    db.exec("CREATE TABLE le_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
    db.exec("CREATE TABLE le_authors_groups (le_author_id INTEGER, le_group_id INTEGER)")
  end

  after_all do
    Saci::Record.connection.close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "reports every materialized query" do
    le_seed
    le_record { LePost.all.to_a }.should eq(["loaded LePost 2"])
  end

  it "reports lazy loads for every association kind" do
    author = LeAuthor.find(le_seed.id)
    post = LePost.find(LePost.all.to_a.first.id)
    events = le_record do
      post.le_author
      author.le_profile
      author.le_posts.to_a
      author.le_post_tags.to_a
      author.le_groups.to_a
    end
    events.should contain("lazy LePost.le_author")
    events.should contain("lazy LeAuthor.le_profile")
    events.should contain("lazy LeAuthor.le_posts")
    events.should contain("lazy LeAuthor.le_post_tags")
    events.should contain("lazy LeAuthor.le_groups")
  end

  it "reports a has_many lazy load when the query runs, not when the reader returns" do
    author = le_seed
    le_record { author.le_posts }.should be_empty
    le_record { author.le_posts.each { } }.should eq(["lazy LeAuthor.le_posts", "loaded LePost 2"])
  end

  it "reports lazy loads from first, last, take and find_nth" do
    author = le_seed
    events = le_record do
      author.le_posts.first
      author.le_posts.last
      author.le_posts.take(1)
      author.le_posts.second
    end
    events.count("lazy LeAuthor.le_posts").should eq(4)
  end

  it "answers first, take and find_nth from preloaded records" do
    le_seed
    author = LeAuthor.includes(:le_posts).to_a.first
    events = le_record do
      author.le_posts.first.not_nil!.title.should eq("p0")
      author.le_posts.take(1).size.should eq(1)
      author.le_posts.second.not_nil!.title.should eq("p1")
    end
    events.none?(&.starts_with?("lazy")).should be_true
    events.none?(&.starts_with?("loaded")).should be_true
  end

  it "reports preloads and the reads they serve" do
    le_seed
    events = le_record do
      authors = LeAuthor.includes(:le_posts, :le_profile).to_a
      authors.first.le_posts.to_a
      authors.first.le_profile
    end
    events.should contain("preloaded LeAuthor.le_posts 1")
    events.should contain("preloaded LeAuthor.le_profile 1")
    events.should contain("read LeAuthor.le_posts")
    events.should contain("read LeAuthor.le_profile")
    events.none?(&.starts_with?("lazy")).should be_true
  end

  it "reports counts that need SQL" do
    author = le_seed
    le_record { author.le_posts.size }.should eq(["count LeAuthor.le_posts"])
    preloaded = LeAuthor.includes(:le_posts).to_a.first
    le_record { preloaded.le_posts.size }.should eq(["read LeAuthor.le_posts"])
  end

  it "reports nothing without a listener" do
    Saci::Record.load_events?.should be_false
  end
end
