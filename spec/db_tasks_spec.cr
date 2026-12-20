require "spec"
require "../src/saci/db_tasks"
require "./support/spec_tmp"

{% if env("PG_URL") %}
  require "pg"
{% end %}
{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

describe "Saci::DBTasks.create_database" do
  it "creates a SQLite database once and reports existing files as not created" do
    path = File.join(SPEC_TMP, "db_tasks_create_#{Process.pid}_#{Random.rand(1_000_000)}.db")
    url = "sqlite3://#{path}"
    begin
      Saci::DBTasks.create_database(url).should be_true
      File.exists?(path).should be_true
      Saci::DBTasks.create_database(url).should be_false
    ensure
      [path, "#{path}-wal", "#{path}-shm"].each { |p| File.delete(p) if File.exists?(p) }
    end
  end

  {% if env("PG_URL") %}
    it "is idempotent on PostgreSQL" do
      url = ENV["PG_URL"]?
      next if url.nil?
      begin
        DB.open(url) { }
      rescue
        next
      end
      Saci::DBTasks.create_database(url).should be_false

      name = "saci_db_create_spec_#{Process.pid}_#{Random.rand(1_000_000)}"
      uri = URI.parse(url)
      uri.path = "/#{name}"
      target = uri.to_s
      begin
        Saci::DBTasks.create_database(target).should be_true
        Saci::DBTasks.create_database(target).should be_false
      ensure
        Saci::DBTasks.drop_database(target)
      end
    end
  {% else %}
    pending "live PostgreSQL db:create idempotence (set PG_URL at compile time)" do
    end
  {% end %}

  {% if env("MYSQL_URL") %}
    it "is idempotent on MySQL" do
      url = ENV["MYSQL_URL"]?
      next if url.nil?
      begin
        DB.open(url) { }
      rescue
        next
      end
      Saci::DBTasks.create_database(url).should be_false
      Saci::DBTasks.create_database(url).should be_false
    end
  {% else %}
    pending "live MySQL db:create idempotence (set MYSQL_URL at compile time)" do
    end
  {% end %}
end
