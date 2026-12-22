require "spec"
require "file"
require "../src/saci"
require "../src/saci/testing"
require "./support/spec_tmp"

{% if env("PG_URL") %}
  require "pg"
{% end %}
{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

class AaAuthor < Saci::Record::Base
  table "v014a_authors"
  column id : Int64, primary: true
  column name : String

  has_many :aa_posts
  has_one :aa_profile
  has_many :aa_comments, through: :aa_posts
  has_many :aa_notes, as: :notable
  has_one :aa_account
  has_one :aa_badge, through: :aa_account
  has_many :aa_pets
end

class AaPost < Saci::Record::Base
  table "v014a_posts"
  column id : Int64, primary: true
  column title : String
  column aa_author_id : Int64

  belongs_to :aa_author
  has_many :aa_comments
  has_many :aa_visible_comments, class_name: "AaVisibleComment", foreign_key: "aa_post_id"
  has_many :aa_notes, as: :notable
  has_one :aa_highlight, as: :highlightable
  has_many :aa_taggings
  has_many :aa_tags, through: :aa_taggings
end

class AaComment < Saci::Record::Base
  table "v014a_comments"
  column id : Int64, primary: true
  column body : String
  column aa_post_id : Int64
  column approved : Bool

  belongs_to :aa_post
end

class AaVisibleComment < Saci::Record::Base
  table "v014a_comments"
  column id : Int64, primary: true
  column body : String
  column aa_post_id : Int64
  column approved : Bool

  default_scope { where(approved: true) }
end

class AaProfile < Saci::Record::Base
  table "v014a_profiles"
  column id : Int64, primary: true
  column bio : String
  column aa_author_id : Int64

  belongs_to :aa_author
end

class AaAccount < Saci::Record::Base
  table "v014a_accounts"
  column id : Int64, primary: true
  column label : String
  column aa_author_id : Int64

  belongs_to :aa_author
  has_one :aa_badge
end

class AaBadge < Saci::Record::Base
  table "v014a_badges"
  column id : Int64, primary: true
  column title : String
  column aa_account_id : Int64

  belongs_to :aa_account
end

class AaNote < Saci::Record::Base
  table "v014a_notes"
  column id : Int64, primary: true
  column body : String
  column notable_id : Int64
  column notable_type : String

  belongs_to :notable, polymorphic: true
end

class AaHighlight < Saci::Record::Base
  table "v014a_highlights"
  column id : Int64, primary: true
  column label : String
  column highlightable_id : Int64
  column highlightable_type : String

  belongs_to :highlightable, polymorphic: true
end

class AaPet < Saci::Record::Base
  table "v014a_pets"
  column id : Int64, primary: true
  column type : String
  column name : String
  column aa_author_id : Int64

  belongs_to :aa_author
end

class AaDog < AaPet
end

class AaTag < Saci::Record::Base
  table "v014a_tags"
  column id : Int64, primary: true
  column name : String

  has_many :aa_taggings
  has_many :aa_posts, through: :aa_taggings
end

class AaTagging < Saci::Record::Base
  table "v014a_taggings"
  column id : Int64, primary: true
  column aa_post_id : Int64
  column aa_tag_id : Int64

  belongs_to :aa_post
  belongs_to :aa_tag
end

class AaNetwork < Saci::Record::Base
  table "v014a_networks"
  column id : Int64, primary: true
  column name : String

  has_many :aa_schools
end

class AaSchool < Saci::Record::Base
  table "v014a_schools"
  column id : Int64, primary: true
  column name : String
  column aa_network_id : Int64
  column tenant_id : Int64

  belongs_to :aa_network
  acts_as_tenant :tenant_id
end

V014A_TABLES = %w[
  v014a_schools v014a_networks v014a_taggings v014a_tags v014a_pets
  v014a_highlights v014a_notes v014a_badges v014a_accounts v014a_profiles
  v014a_comments v014a_posts v014a_authors
]

private def v014a_queries(&) : Int32
  Saci::Testing::Queries.measure { yield }[1]
end

private def v014a_drop_tables(db : DB::Database | DB::Connection, ad : Saci::Record::Adapter) : Nil
  V014A_TABLES.each do |t|
    Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS #{Saci::Record.quote(t, ad)}")
  end
end

private def v014a_create_tables(db : DB::Database | DB::Connection, ad : Saci::Record::Adapter) : Nil
  pk = case ad
       when :postgres then "BIGSERIAL PRIMARY KEY"
       when :mysql    then "BIGINT AUTO_INCREMENT PRIMARY KEY"
       else                "INTEGER PRIMARY KEY AUTOINCREMENT"
       end
  str = ad == :mysql ? "VARCHAR(255)" : "TEXT"
  big = ad == :sqlite ? "INTEGER" : "BIGINT"
  bool = ad == :postgres ? "BOOLEAN" : (ad == :mysql ? "BOOLEAN" : "INTEGER")
  [
    "CREATE TABLE v014a_authors (id #{pk}, name #{str})",
    "CREATE TABLE v014a_posts (id #{pk}, title #{str}, aa_author_id #{big})",
    "CREATE TABLE v014a_comments (id #{pk}, body #{str}, aa_post_id #{big}, approved #{bool})",
    "CREATE TABLE v014a_profiles (id #{pk}, bio #{str}, aa_author_id #{big})",
    "CREATE TABLE v014a_accounts (id #{pk}, label #{str}, aa_author_id #{big})",
    "CREATE TABLE v014a_badges (id #{pk}, title #{str}, aa_account_id #{big})",
    "CREATE TABLE v014a_notes (id #{pk}, body #{str}, notable_id #{big}, notable_type #{str})",
    "CREATE TABLE v014a_highlights (id #{pk}, label #{str}, highlightable_id #{big}, highlightable_type #{str})",
    "CREATE TABLE v014a_pets (id #{pk}, type #{str}, name #{str}, aa_author_id #{big})",
    "CREATE TABLE v014a_tags (id #{pk}, name #{str})",
    "CREATE TABLE v014a_taggings (id #{pk}, aa_post_id #{big}, aa_tag_id #{big})",
    "CREATE TABLE v014a_networks (id #{pk}, name #{str})",
    "CREATE TABLE v014a_schools (id #{pk}, name #{str}, aa_network_id #{big}, tenant_id #{big})",
  ].each { |sql| Saci::Record.exec_compat(db, sql) }
end

private def v014a_clear_tables : Nil
  conn = Saci::Record.connection
  V014A_TABLES.each do |t|
    Saci::Record.exec_compat(conn, "DELETE FROM #{Saci::Record.quote(t, Saci::Record.adapter_of(conn))}")
  end
end

private def v014a_setup_db(conn_name : String, ad : Saci::Record::Adapter) : DB::Database
  url = case ad
        when :sqlite   then "sqlite3://#{SPEC_TMP}/v014a_#{conn_name}.db"
        when :postgres then ENV["PG_URL"]
        when :mysql    then ENV["MYSQL_URL"]
        else                raise "unsupported adapter"
        end
  db = Saci::Record.establish_connection(conn_name, url)
  v014a_drop_tables(db, ad)
  v014a_create_tables(db, ad)
  db
end

private def v014a_teardown_db(conn_name : String, ad : Saci::Record::Adapter) : Nil
  begin
    db = Saci::Record.database(conn_name)
    v014a_drop_tables(db, ad)
  rescue
  end
  Saci::Record.remove_connection(conn_name)
end

private def v014a_seed : Nil
  ann = AaAuthor.create!(name: "ann")
  bob = AaAuthor.create!(name: "bob")
  cy = AaAuthor.create!(name: "cy")
  AaProfile.create!(bio: "ann-bio", aa_author_id: ann.id)
  p1 = AaPost.create!(title: "p1", aa_author_id: ann.id)
  p2 = AaPost.create!(title: "p2", aa_author_id: ann.id)
  p3 = AaPost.create!(title: "p3", aa_author_id: bob.id)
  AaPost.create!(title: "p-orphan", aa_author_id: nil)
  AaPost.create!(title: "p-dangling", aa_author_id: 999_999_i64)
  AaComment.create!(body: "c1", aa_post_id: p1.id, approved: true)
  AaComment.create!(body: "c2", aa_post_id: p1.id, approved: false)
  AaComment.create!(body: "c3", aa_post_id: p2.id, approved: true)
  AaNote.create!(body: "n-ann", notable_id: ann.id, notable_type: "AaAuthor")
  AaNote.create!(body: "n-post", notable_id: p1.id, notable_type: "AaPost")
  AaNote.create!(body: "n-none", notable_id: nil, notable_type: nil)
  AaNote.create!(body: "n-dangling", notable_id: 999_999_i64, notable_type: "AaAuthor")
  AaHighlight.create!(label: "h1", highlightable_id: p1.id, highlightable_type: "AaPost")
  account = AaAccount.create!(label: "acc", aa_author_id: ann.id)
  AaBadge.create!(title: "gold", aa_account_id: account.id)
  AaDog.create!(name: "rex", aa_author_id: ann.id)
  t1 = AaTag.create!(name: "t1")
  t2 = AaTag.create!(name: "t2")
  AaTagging.create!(aa_post_id: p1.id, aa_tag_id: t1.id)
  AaTagging.create!(aa_post_id: p1.id, aa_tag_id: t2.id)
  AaTagging.create!(aa_post_id: p3.id, aa_tag_id: t1.id)
end

private def v014a_check_distinct_counts : Nil
  v014a_seed
  AaPost.joins(:aa_comments).count.should eq(3)
  AaPost.joins(:aa_comments).distinct.count.should eq(2)
  AaPost.associated(:aa_comments).count.should eq(2)
  AaPost.distinct.count.should eq(5)
  AaPost.select(:title).distinct.count.should eq(5)
  AaPost.select(:aa_author_id).distinct.count.should eq(3)
  AaPost.where("aa_author_id IS NOT NULL").select(:aa_author_id, :title).distinct.count.should eq(4)
  AaPost.eager_load(:aa_comments).count.should eq(5)
  AaAuthor.eager_load(:aa_posts).count.should eq(3)
end

private def v014a_check_eager_basics : Nil
  v014a_seed
  posts = [] of AaPost
  v014a_queries { posts = AaPost.eager_load(:aa_author).order(:id).to_a }.should eq(1)
  posts.map(&.title).should eq(["p1", "p2", "p3", "p-orphan", "p-dangling"])
  v014a_queries do
    posts.map { |p| p.aa_author.try(&.name) }.should eq(["ann", "ann", "bob", nil, nil])
  end.should eq(0)
  posts[0].aa_author.should be(posts[1].aa_author)

  posts[3].aa_author_id = posts[0].aa_author_id
  v014a_queries { posts[3].aa_author.not_nil!.name.should eq("ann") }.should eq(1)
  posts[4].aa_author_id = nil
  v014a_queries { posts[4].aa_author.should be_nil }.should eq(0)

  authors = [] of AaAuthor
  v014a_queries { authors = AaAuthor.eager_load(:aa_profile).order(:id).to_a }.should eq(1)
  authors.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    authors.map { |a| a.aa_profile.try(&.bio) }.should eq(["ann-bio", nil, nil])
  end.should eq(0)

  v014a_queries { authors = AaAuthor.eager_load(:aa_posts).order(:id).to_a }.should eq(1)
  authors.size.should eq(3)
  v014a_queries do
    authors.map { |a| a.aa_posts.to_a.map(&.title.to_s).sort }.should eq([["p1", "p2"], ["p3"], [] of String])
    authors[0].aa_posts.to_a.first.aa_author.should be(authors[0])
  end.should eq(0)

  nested = [] of AaPost
  v014a_queries { nested = AaPost.eager_load(aa_author: :aa_profile).order(:id).to_a }.should eq(2)
  nested.size.should eq(5)
  v014a_queries do
    nested.map { |p| p.aa_author.try(&.aa_profile.try(&.bio)) }.should eq(["ann-bio", "ann-bio", nil, nil, nil])
  end.should eq(0)

  filtered = AaPost.eager_load(:aa_comments).where(v014a_comments: {approved: true}).order(:id).to_a
  filtered.map(&.title).should eq(["p1", "p2"])
  v014a_queries do
    filtered.map { |p| p.aa_comments.to_a.map(&.body) }.should eq([["c1"], ["c3"]])
  end.should eq(0)

  bob_posts = AaPost.eager_load(:aa_author).where(v014a_authors: {name: "bob"}).order(:id).to_a
  bob_posts.map(&.title).should eq(["p3"])

  limited = AaAuthor.eager_load(:aa_posts).order(:id).limit(2).to_a
  limited.map(&.name).should eq(["ann", "bob"])
  limited.map { |a| a.aa_posts.to_a.map(&.title.to_s).sort }.should eq([["p1", "p2"], ["p3"]])
  shifted = AaAuthor.eager_load(:aa_posts).order(:id).offset(1).limit(1).to_a
  shifted.map(&.name).should eq(["bob"])
  tail = AaAuthor.eager_load(:aa_posts).order(:id).offset(2).limit(1).to_a
  tail.map(&.name).should eq(["cy"])
  v014a_queries { tail.first.aa_posts.to_a.should be_empty }.should eq(0)

  AaPost.joins(:aa_comments).to_sql.should contain("INNER JOIN")
  AaPost.joins(:aa_comments).to_sql.should_not contain("LEFT OUTER JOIN")
  AaPost.eager_load(:aa_comments).to_sql.should contain("LEFT OUTER JOIN")
  AaPost.eager_load(:aa_comments).to_sql.should_not contain("INNER JOIN")
  AaPost.includes(:aa_comments).to_sql.should_not contain("JOIN")
  AaPost.eager_load(:aa_comments).count.should eq(5)
  AaAuthor.eager_load(:aa_posts).count.should eq(3)

  highlighted = AaPost.eager_load(:aa_highlight).order(:id).to_a
  highlighted.size.should eq(5)
  v014a_queries do
    highlighted.map { |p| p.aa_highlight.try(&.label) }.should eq(["h1", nil, nil, nil, nil])
  end.should eq(0)
end

private def v014a_check_eager_fallbacks : Nil
  v014a_seed
  authors = AaAuthor.eager_load(:aa_comments).order(:id).to_a
  authors.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    authors.map { |a| a.aa_comments.to_a.map(&.body.to_s).sort }.should eq([["c1", "c2", "c3"], [] of String, [] of String])
  end.should eq(0)

  authors = AaAuthor.eager_load(:aa_badge).order(:id).to_a
  authors.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    authors.map { |a| a.aa_badge.try(&.title) }.should eq(["gold", nil, nil])
  end.should eq(0)

  notes = AaNote.eager_load(:notable).order(:id).to_a
  notes.map(&.body).should eq(["n-ann", "n-post", "n-none", "n-dangling"])
  v014a_queries do
    notes.map { |n| n.notable.try(&.class.name) }.should eq(["AaAuthor", "AaPost", nil, nil])
  end.should eq(0)

  posts = AaPost.eager_load(:aa_visible_comments).order(:id).to_a
  posts.map(&.title).should eq(["p1", "p2", "p3", "p-orphan", "p-dangling"])
  v014a_queries do
    posts.map { |p| p.aa_visible_comments.to_a.map(&.body.to_s).sort }.should eq([["c1"], ["c3"], [] of String, [] of String, [] of String])
  end.should eq(0)

  authors = AaAuthor.eager_load(:aa_pets).order(:id).to_a
  authors.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    authors.map { |a| a.aa_pets.to_a.size }.should eq([1, 0, 0])
    authors[0].aa_pets.to_a.first.class.name.should eq("AaDog")
  end.should eq(0)

  selected = AaAuthor.select(:id, :name).eager_load(:aa_profile).order(:id).to_a
  selected.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    selected.map { |a| a.aa_profile.try(&.bio) }.should eq(["ann-bio", nil, nil])
  end.should eq(0)

  selected_many = AaAuthor.select(:id, :name).eager_load(:aa_posts).order(:id).to_a
  selected_many.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    selected_many.map { |a| a.aa_posts.to_a.size }.should eq([2, 1, 0])
  end.should eq(0)

  grouped = AaAuthor.eager_load(:aa_profile).group(:id).order(:id).to_a
  grouped.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries { grouped.map { |a| a.aa_profile.try(&.bio) }.should eq(["ann-bio", nil, nil]) }.should eq(0)

  distinct = AaAuthor.eager_load(:aa_posts).distinct.order(:id).to_a
  distinct.map(&.name).should eq(["ann", "bob", "cy"])
  v014a_queries do
    distinct.map { |a| a.aa_posts.to_a.size }.should eq([2, 1, 0])
  end.should eq(0)

  limited = AaPost.eager_load(:aa_visible_comments).order(:id).limit(2).to_a
  limited.map(&.title).should eq(["p1", "p2"])
  v014a_queries do
    limited.map { |p| p.aa_visible_comments.to_a.map(&.body.to_s).sort }.should eq([["c1"], ["c3"]])
  end.should eq(0)
end

private def v014a_check_inverses : Nil
  v014a_seed
  author = AaAuthor.find_by!(name: "ann")
  notes = author.aa_notes.to_a
  notes.size.should eq(1)
  v014a_queries { notes.each { |n| n.notable.should be(author) } }.should eq(0)

  loaded_authors = AaAuthor.includes(:aa_notes).order(:id).to_a
  v014a_queries do
    loaded_authors.each do |a|
      a.aa_notes.to_a.each { |n| n.notable.should be(a) }
    end
  end.should eq(0)

  eager_authors = AaAuthor.eager_load(:aa_notes).order(:id).to_a
  v014a_queries do
    eager_authors.each do |a|
      a.aa_notes.to_a.each { |n| n.notable.should be(a) }
    end
  end.should eq(0)

  post = AaPost.find_by!(title: "p1")
  post_notes = post.aa_notes.to_a
  post_notes.size.should eq(1)
  v014a_queries { post_notes.each { |n| n.notable.should be(post) } }.should eq(0)

  AaNote.create!(body: "n-ann-2", notable_id: author.id, notable_type: "AaAuthor")
  polymorphic_notes = AaNote.where(body: ["n-ann", "n-post"]).includes(:notable).order(:id).to_a
  ann_note = polymorphic_notes.find { |n| n.body == "n-ann" }.not_nil!
  ann_target = ann_note.notable.not_nil!.as(AaAuthor)
  v014a_queries do
    ann_target.aa_notes.to_a.map(&.body.to_s).sort.should eq(["n-ann", "n-ann-2"])
  end.should eq(1)

  eager_poly_notes = AaNote.eager_load(:notable).order(:id).to_a
  post_note = eager_poly_notes.find { |n| n.body == "n-post" }.not_nil!
  v014a_queries do
    post_note.notable.not_nil!.as(AaPost).title.should eq("p1")
  end.should eq(0)

  highlighted_post = AaPost.includes(:aa_highlight).where(title: "p1").first!
  highlight = highlighted_post.aa_highlight.not_nil!
  v014a_queries { highlight.highlightable.should be(highlighted_post) }.should eq(0)

  reverse_highlight = AaHighlight.where(label: "h1").includes(:highlightable).first!
  highlightable = reverse_highlight.highlightable.not_nil!.as(AaPost)
  v014a_queries { highlightable.aa_highlight.not_nil!.id.should eq(reverse_highlight.id) }.should eq(1)

  comments = author.aa_comments.to_a
  comments.map(&.body.to_s).sort.should eq(["c1", "c2", "c3"])
  v014a_queries do
    comments.each { |c| c.aa_post.not_nil!.aa_author.should be(author) }
  end.should eq(0)

  loaded = AaAuthor.includes(:aa_comments).order(:id).to_a
  v014a_queries do
    loaded.each do |a|
      a.aa_comments.to_a.each { |c| c.aa_post.not_nil!.aa_author.should be(a) }
    end
  end.should eq(0)

  loaded_posts = AaPost.includes(:aa_tags).order(:id).to_a
  tagged = loaded_posts.find { |p| p.title == "p1" }.not_nil!
  tagged.aa_tags.to_a.map(&.name.to_s).sort.should eq(["t1", "t2"])
  v014a_queries do
    tagged.aa_taggings.to_a.each { |tg| tg.aa_tag.should_not be_nil }
  end.should eq(0)

  badge_authors = AaAuthor.includes(:aa_badge).order(:id).to_a
  v014a_queries do
    badge_authors.each do |a|
      if badge = a.aa_badge
        badge.aa_account.not_nil!.aa_author.should be(a)
      end
    end
  end.should eq(0)
end

private def v014a_check_tenant : Nil
  Saci::Tenant.without_tenant do
    net1 = AaNetwork.create!(name: "net1")
    net2 = AaNetwork.create!(name: "net2")
    AaNetwork.create!(name: "net3")
    Saci::Tenant.with_tenant(1_i64) do
      AaSchool.create!(name: "n1-t1", aa_network_id: net1.id)
      AaSchool.create!(name: "n2-t1", aa_network_id: net2.id)
    end
    Saci::Tenant.with_tenant(2_i64) do
      AaSchool.create!(name: "n1-t2", aa_network_id: net1.id)
      AaSchool.create!(name: "n2-t2", aa_network_id: net2.id)
    end
  end
  Saci::Tenant.with_tenant(1_i64) do
    sql = AaNetwork.eager_load(:aa_schools).to_sql
    sql.should contain("LEFT OUTER JOIN")
    sql.should contain("tenant_id")
    on_index = sql.index(" ON ")
    tenant_index = sql.index("tenant_id")
    on_index.should_not be_nil
    tenant_index.should_not be_nil
    (tenant_index.not_nil! > on_index.not_nil!).should be_true
    networks = AaNetwork.eager_load(:aa_schools).order(:id).to_a
    networks.map(&.name).should eq(["net1", "net2", "net3"])
    v014a_queries do
      networks.map { |n| n.aa_schools.to_a.map(&.name) }.should eq([["n1-t1"], ["n2-t1"], [] of String])
    end.should eq(0)
    AaNetwork.joins(:aa_schools).count.should eq(2)
    AaNetwork.left_joins(:aa_schools).count.should eq(3)
  end
  Saci::Tenant.without_tenant do
    networks = AaNetwork.eager_load(:aa_schools).order(:id).to_a
    v014a_queries do
      networks.map { |n| n.aa_schools.to_a.map(&.name.to_s).sort }.should eq([["n1-t1", "n1-t2"], ["n2-t1", "n2-t2"], [] of String])
    end.should eq(0)
  end
end

macro v014a_adapter_specs(label, conn_name, adapter)
  describe "eager_load and inverse associations on #{ {{label}} }" do
    before_all do
      v014a_setup_db({{conn_name}}, {{adapter}})
    end

    after_all do
      v014a_teardown_db({{conn_name}}, {{adapter}})
    end

    before_each do
      Saci::Record.connected_to({{conn_name}}) { v014a_clear_tables }
    end

    it "eager-loads associations keeping base rows" do
      Saci::Record.connected_to({{conn_name}}) { v014a_check_eager_basics }
    end

    it "counts distinct rows and selected columns" do
      Saci::Record.connected_to({{conn_name}}) { v014a_check_distinct_counts }
    end

    it "keeps base rows on every eager_load fallback path" do
      Saci::Record.connected_to({{conn_name}}) { v014a_check_eager_fallbacks }
    end

    it "reuses inverse associations without extra queries" do
      Saci::Record.connected_to({{conn_name}}) { v014a_check_inverses }
    end

    it "keeps tenant scoping in the outer join ON clause" do
      Saci::Record.connected_to({{conn_name}}) { v014a_check_tenant }
    end
  end
end

v014a_adapter_specs("SQLite", "v014a_sqlite", :sqlite)

{% if env("PG_URL") %}
  v014a_adapter_specs("PostgreSQL", "v014a_pg", :postgres)
{% else %}
  pending "eager_load and inverse associations on PostgreSQL (set PG_URL at compile time)" do
    raise "needs PG_URL"
  end
{% end %}

{% if env("MYSQL_URL") %}
  v014a_adapter_specs("MySQL", "v014a_mysql", :mysql)
{% else %}
  pending "eager_load and inverse associations on MySQL (set MYSQL_URL at compile time)" do
    raise "needs MYSQL_URL"
  end
{% end %}
