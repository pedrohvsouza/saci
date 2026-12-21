require "spec"
require "file"
require "../src/saci"
require "./support/spec_tmp"

class CreatePaginationItems < Saci::Record::Migration
  def change
    create_table :pagination_items do |t|
      t.string :title, null: false
      t.boolean :published, default: false
      t.timestamps
    end
  end
end

class PaginateItem < Saci::Record::Base
  table "pagination_items"

  column id : Int64, primary: true
  column title : String
  column published : Bool, default: false
  timestamps
end

PAGINATION_DB_PATH = "#{SPEC_TMP}/saci_pagination_test.db"

def seed_paginate_items(n : Int32, published : Bool = true) : Nil
  n.times do |i|
    PaginateItem.create!(title: "item-%03d" % i, published: published)
  end
end

class PaginationDemoController < Saci::Controller
  def index
    page_num = params.int("page", 1) || 1
    per = params.int("per_page", 5) || 5
    page = Saci::Pagination.paginate(
      PaginateItem.where(published: true).order(:id),
      page: page_num,
      per_page: per
    )
    render html: page.records.map { |r| r.title.to_s }.join(",") +
                 Saci::Pagination.paginate_nav(page, "/items")
  end
end

def pagination_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/items", PaginationDemoController, :index
  end
end

describe "Saci::Pagination.paginate" do
  before_all do
    File.delete(PAGINATION_DB_PATH) if File.exists?(PAGINATION_DB_PATH)
    Saci::Record::Base.connection = DB.open("sqlite3://#{PAGINATION_DB_PATH}")
    Saci::Record::Migrator.migrate(
      Saci::Record::Base.connection.as(DB::Database),
      [CreatePaginationItems] of Saci::Record::Migration.class
    )
  end

  after_all do
    Saci::Record::Base.connection.as(DB::Database).close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "divides exact counts into full pages" do
    seed_paginate_items(50)
    first = Saci::Pagination.paginate(PaginateItem.all, page: 1, per_page: 25)
    first.total_count.should eq(50_i64)
    first.total_pages.should eq(2)
    first.current_page.should eq(1)
    first.per_page.should eq(25)
    first.records.size.should eq(25)
    first.next_page.should eq(2)
    first.prev_page.should be_nil

    second = Saci::Pagination.paginate(PaginateItem.all, page: 2, per_page: 25)
    second.records.size.should eq(25)
    second.next_page.should be_nil
    second.prev_page.should eq(1)
  end

  it "puts the remainder on the last page" do
    seed_paginate_items(53)
    page = Saci::Pagination.paginate(PaginateItem.all, page: 3, per_page: 25)
    page.total_count.should eq(53_i64)
    page.total_pages.should eq(3)
    page.records.size.should eq(3)
    page.next_page.should be_nil
    page.prev_page.should eq(2)
  end

  it "handles an empty result set" do
    page = Saci::Pagination.paginate(PaginateItem.all, page: 1, per_page: 25)
    page.total_count.should eq(0_i64)
    page.total_pages.should eq(0)
    page.current_page.should eq(1)
    page.records.should be_empty
    page.next_page.should be_nil
    page.prev_page.should be_nil
  end

  it "preserves ordering across pages" do
    seed_paginate_items(30)
    page = Saci::Pagination.paginate(PaginateItem.order(title: :desc), page: 1, per_page: 10)
    page.records.map { |r| r.title.to_s }.should eq((20...30).to_a.reverse.map { |i| "item-%03d" % i })
    second = Saci::Pagination.paginate(PaginateItem.order(title: :desc), page: 2, per_page: 10)
    second.records.map { |r| r.title.to_s }.should eq((10...20).to_a.reverse.map { |i| "item-%03d" % i })
  end

  it "preserves filters" do
    seed_paginate_items(10, published: true)
    seed_paginate_items(5, published: false)
    page = Saci::Pagination.paginate(PaginateItem.where(published: true), page: 1, per_page: 25)
    page.total_count.should eq(10_i64)
    page.records.all? { |r| r.published == true }.should be_true
  end

  it "clamps page 0 and negative pages to the first page" do
    seed_paginate_items(30)
    Saci::Pagination.paginate(PaginateItem.all, page: 0, per_page: 10).current_page.should eq(1)
    Saci::Pagination.paginate(PaginateItem.all, page: -7, per_page: 10).current_page.should eq(1)
  end

  it "clamps out-of-range pages to the last page (pinned)" do
    seed_paginate_items(53)
    page = Saci::Pagination.paginate(PaginateItem.all, page: 9999, per_page: 25)
    page.current_page.should eq(3)
    page.records.size.should eq(3)
    page.next_page.should be_nil
    page.prev_page.should eq(2)
  end

  it "caps per_page at 100 (pinned)" do
    seed_paginate_items(5)
    page = Saci::Pagination.paginate(PaginateItem.all, page: 1, per_page: 1000)
    page.per_page.should eq(100)
    page.records.size.should eq(5)
  end

  it "allows raising the cap with max_per_page" do
    seed_paginate_items(500)
    page = Saci::Pagination.paginate(PaginateItem.order(:id), page: 1, per_page: 500, max_per_page: 500)
    page.total_count.should eq(500_i64)
    page.per_page.should eq(500)
    page.total_pages.should eq(1)
    page.records.size.should eq(500)
    page.records.first.title.should eq("item-000")
    page.records.last.title.should eq("item-499")

    capped = Saci::Pagination.paginate(PaginateItem.order(:id), page: 1, per_page: 600, max_per_page: 500)
    capped.per_page.should eq(500)
    capped.records.size.should eq(500)

    lower = Saci::Pagination.paginate(PaginateItem.order(:id), page: 1, per_page: 50, max_per_page: 10)
    lower.per_page.should eq(10)
    lower.records.size.should eq(10)
  end

  it "falls back to the default per_page for zero/negative values (pinned)" do
    seed_paginate_items(5)
    Saci::Pagination.paginate(PaginateItem.all, page: 1, per_page: 0).per_page.should eq(25)
    Saci::Pagination.paginate(PaginateItem.all, page: 1, per_page: -3).per_page.should eq(25)
  end
end

describe "Saci::Pagination.paginate_sql" do
  before_all do
    File.delete(PAGINATION_DB_PATH) if File.exists?(PAGINATION_DB_PATH)
    Saci::Record::Base.connection = DB.open("sqlite3://#{PAGINATION_DB_PATH}")
    Saci::Record::Migrator.migrate(
      Saci::Record::Base.connection.as(DB::Database),
      [CreatePaginationItems] of Saci::Record::Migration.class
    )
  end

  after_all do
    Saci::Record::Base.connection.as(DB::Database).close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "paginates a grouped raw SQL query with a wrapped count" do
    seed_paginate_items(45)
    sql = "SELECT title, COUNT(*) AS total FROM pagination_items GROUP BY title ORDER BY title"
    page = Saci::Pagination.paginate_sql(sql, [] of Saci::Record::Value, page: 3, per: 20)
    page.total_count.should eq(45_i64)
    page.total_pages.should eq(3)
    page.current_page.should eq(3)
    page.per_page.should eq(20)
    page.records.size.should eq(5)
    page.next_page.should be_nil
    page.prev_page.should eq(2)
    page.records.first["title"].should eq("item-040")
    page.records.first["total"].should eq(1_i64)

    filtered = Saci::Pagination.paginate_sql(
      "SELECT title, COUNT(*) AS total FROM pagination_items WHERE published = ? GROUP BY title ORDER BY title;",
      [true],
      page: 1, per: 10
    )
    filtered.total_count.should eq(45_i64)
    filtered.records.size.should eq(10)
  end

  it "reads typed rows with as:" do
    seed_paginate_items(3)
    page = Saci::Pagination.paginate_sql(
      "SELECT title, COUNT(*) AS total FROM pagination_items GROUP BY title ORDER BY title",
      [] of Saci::Record::Value,
      as: {title: String, total: Int64},
      page: 1, per: 2
    )
    page.total_count.should eq(3_i64)
    page.records.size.should eq(2)
    page.records.first[:title].should eq("item-000")
    page.records.first[:total].should eq(1_i64)
  end
end

describe "Saci::Pagination.page_url" do
  it "builds page links keeping the other query parameters" do
    request = HTTP::Request.new("GET", "/items?year=2026&q=x")
    Saci::Pagination.page_url(request, 2).should eq("/items?year=2026&q=x&page=2")
    Saci::Pagination.page_url(request, 1).should eq("/items?year=2026&q=x&page=1")

    current = HTTP::Request.new("GET", "/items?year=2026&page=1&q=x%20y&d=1;2")
    Saci::Pagination.page_url(current, 3).should eq("/items?year=2026&q=x%20y&d=1;2&page=3")
    Saci::Pagination.page_url(HTTP::Request.new("GET", "/items"), 4).should eq("/items?page=4")

    context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
    Saci::Pagination.page_url(context, 5).should eq("/items?year=2026&q=x&page=5")
  end

  it "keeps query parameters in paginate_nav links" do
    page = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 75_i64, 3_i32, 2_i32, 25_i32, 3, 1)
    request = HTTP::Request.new("GET", "/items?year=2026&q=x")
    out = Saci::Pagination.paginate_nav(page, Saci::Pagination.page_url(request, 2))
    out.should contain("year=2026")
    out.should contain("q=x")
    out.should contain("page=3")
  end
end

describe "Saci::Pagination.paginate_nav" do
  it "renders nothing for a single page or an empty set" do
    single = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 5_i64, 1_i32, 1_i32, 25_i32, nil, nil)
    Saci::Pagination.paginate_nav(single, "/items").should eq("")
    empty = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 0_i64, 0_i32, 1_i32, 25_i32, nil, nil)
    Saci::Pagination.paginate_nav(empty, "/items").should eq("")
  end

  it "links pages with a current marker and prev/next" do
    page = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 125_i64, 5_i32, 2_i32, 25_i32, 3, 1)
    out = Saci::Pagination.paginate_nav(page, "/items")
    out.should contain(%(<nav class="pagination">))
    out.should contain(%(href="/items"))
    out.should contain(%(href="/items/page/3"))
    out.should contain(%(<span class="current" aria-current="page">2</span>))
    out.should contain(%(rel="prev"))
    out.should contain(%(rel="next"))
  end

  it "windows numbers with ellipsis on many pages" do
    page = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 250_i64, 10_i32, 5_i32, 25_i32, 6, 4)
    out = Saci::Pagination.paginate_nav(page, "/items")
    out.should contain(%(href="/items"))
    out.should contain(%(href="/items/page/10"))
    out.should contain(%(<span class="current" aria-current="page">5</span>))
    out.scan(%(<span class="gap">…</span>)).size.should eq(2)
    out.should_not contain(%(>2<))
    out.should_not contain(%(>8<))
  end

  it "omits prev on the first page and next on the last page" do
    first = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 50_i64, 2_i32, 1_i32, 25_i32, 2, nil)
    out = Saci::Pagination.paginate_nav(first, "/items")
    out.should_not contain(%(rel="prev"))
    out.should contain(%(rel="next"))
    last = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 50_i64, 2_i32, 2_i32, 25_i32, nil, 1)
    out = Saci::Pagination.paginate_nav(last, "/items")
    out.should contain(%(rel="prev"))
    out.should_not contain(%(rel="next"))
  end

  it "honors :page placeholders and query-string bases" do
    page = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 75_i64, 3_i32, 2_i32, 25_i32, 3, 1)
    Saci::Pagination.paginate_nav(page, "/active/page/:page").should contain(%(href="/active/page/1"))
    Saci::Pagination.paginate_nav(page, "/items?tag=x").should contain(%(href="/items?tag=x&amp;page=1"))
  end

  it "translates the link texts through Saci::I18n" do
    page = Saci::Pagination::Page(PaginateItem).new([] of PaginateItem, 250_i64, 10_i32, 5_i32, 25_i32, 6, 4)
    Saci::Pagination.paginate_nav(page, "/items").should contain("« Prev")

    dir = "#{SPEC_TMP}/saci-pagination-i18n-#{Random.rand(1_000_000)}"
    Dir.mkdir_p(dir)
    path = File.join(dir, "pt-BR.yml")
    File.write(path, <<-YAML)
      pt-BR:
        saci:
          pagination:
            prev: "← mais novos"
            next: "mais antigos →"
            gap: "<…>"
            label: "Páginas"
      YAML
    old_path = Saci::I18n.load_path.dup
    old_locale = Saci::I18n.locale
    begin
      Saci::I18n.load_path.replace([path])
      Saci::I18n.reload!
      Saci::I18n.locale = "pt-BR"
      out = Saci::Pagination.paginate_nav(page, "/items")
      out.should contain(%(<nav class="pagination" aria-label="Páginas">))
      out.should contain(%(rel="prev">← mais novos</a>))
      out.should contain(%(rel="next">mais antigos →</a>))
      out.should contain(%(<span class="gap">&lt;…&gt;</span>))
      out.should_not contain("Prev")
      Saci::Views.page_numbers(5, 10, "/items").should contain(%(rel="next">mais antigos →</a>))
    ensure
      Saci::I18n.load_path.replace(old_path)
      Saci::I18n.reload!
      Saci::I18n.locale = old_locale
      File.delete(path) if File.exists?(path)
      Dir.delete(dir) if Dir.exists?(dir)
    end
  end
end

describe "pagination integration" do
  before_all do
    File.delete(PAGINATION_DB_PATH) if File.exists?(PAGINATION_DB_PATH)
    Saci::Record::Base.connection = DB.open("sqlite3://#{PAGINATION_DB_PATH}")
    Saci::Record::Migrator.migrate(
      Saci::Record::Base.connection.as(DB::Database),
      [CreatePaginationItems] of Saci::Record::Migration.class
    )
  end

  after_all do
    Saci::Record::Base.connection.as(DB::Database).close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "paginates a real model through TestSession get" do
    seed_paginate_items(12)
    Saci::TestSession.serve(pagination_router) do |app|
      resp = app.get("/items?page=2&per_page=5")
      resp.status_code.should eq(200)
      resp.body.should contain("item-005")
      resp.body.should contain("item-009")
      resp.body.should_not contain("item-000,")
      resp.body.should contain(%(<span class="current" aria-current="page">2</span>))
      resp.body.should contain(%(rel="prev"))
      resp.body.should contain(%(rel="next"))
    end
  end

  it "falls back gracefully for non-numeric page params via params.int" do
    seed_paginate_items(12)
    Saci::TestSession.serve(pagination_router) do |app|
      resp = app.get("/items?page=abc&per_page=xyz")
      resp.status_code.should eq(200)
      resp.body.should contain("item-000")
      resp.body.should contain(%(<span class="current" aria-current="page">1</span>))
    end
  end
end
