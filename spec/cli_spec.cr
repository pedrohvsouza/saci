require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/cli/util"
require "../src/saci/cli/new_command"
require "../src/saci/cli/generate_command"
require "../src/saci/cli/serve_command"
require "../src/saci/cli/inspect_command"
require "../src/saci/cli/schema_command"
require "../src/saci/cli/schema_check_command"
require "../src/saci/cli/test_command"
require "../src/saci/cli/secret_command"
require "../src/saci/cli/credentials_command"
require "../src/saci/cli/inspect_command"
require "../src/saci/cli"
require "./support/framework_lib"
require "./support/spec_tmp"

def with_tmp_app(name : String = "cli_test_app", & : String ->) : Nil
  dir = File.join(SPEC_TMP, "saci-cli-#{name}-#{Random.rand(1_000_000)}")
  begin
    Saci::CLI::New.create(name, dir: dir, skip_shards: true, skip_git: true)
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

def with_adapter_app(name : String = "adapter_app", & : String ->) : Nil
  dir = File.join(SPEC_TMP, "saci-adapter-#{name}-#{Random.rand(1_000_000)}")
  begin
    Dir.mkdir_p(File.join(dir, "src"))
    File.write(File.join(dir, "shard.yml"), "name: #{name}\n")
    File.write(File.join(dir, "src", "#{name}.cr"), "require \"saci\"\n")
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe "CLI help topics" do
  it "lists all saci new flags" do
    help = Saci::CLI.help_text("new")
    help.should contain("--geo")
    help.should contain("--frontend=solid")
    help.should contain("--devcontainer")
  end

  it "lists otp in generate help" do
    Saci::CLI.help_text("generate").should contain("otp")
  end

  it "prints importmap help for saci help importmap" do
    help = Saci::CLI.help_text("importmap")
    help.should eq(Saci::CLI::ImportmapCommand.help)
    help.should contain("importmap:install")
    help.should contain("importmap:pin_all_from")
  end
end

describe "database task SQL logging" do
  it "silences query logs for db tasks unless --verbose or SACI_LOG_QUERIES is given" do
    previous = ENV["SACI_LOG_QUERIES"]?
    begin
      ENV.delete("SACI_LOG_QUERIES")
      Saci::CLI.quiet_sql_logs("db:migrate", ["--all"]).should eq(["--all"])
      ENV["SACI_LOG_QUERIES"].should eq("0")

      ENV.delete("SACI_LOG_QUERIES")
      Saci::CLI.quiet_sql_logs("db:migrate", ["--verbose", "--", "--verbose"]).should eq(["--", "--verbose"])
      ENV["SACI_LOG_QUERIES"].should eq("1")

      ENV["SACI_LOG_QUERIES"] = "1"
      Saci::CLI.quiet_sql_logs("db:rollback", [] of String)
      ENV["SACI_LOG_QUERIES"].should eq("1")

      ENV.delete("SACI_LOG_QUERIES")
      Saci::CLI.quiet_sql_logs("serve", ["--verbose"]).should eq(["--verbose"])
      ENV.has_key?("SACI_LOG_QUERIES").should be_false
    ensure
      previous ? (ENV["SACI_LOG_QUERIES"] = previous) : ENV.delete("SACI_LOG_QUERIES")
    end
  end
end

describe "Saci::CLI::Util" do
  it "validates app names" do
    Saci::CLI::Util.check_app_name!("blog").should eq("blog")
    expect_raises(Saci::CLI::Error) { Saci::CLI::Util.check_app_name!("Blog") }
    expect_raises(Saci::CLI::Error) { Saci::CLI::Util.check_app_name!("has-dash") }
  end

  it "converts names" do
    Saci::CLI::Util.class_name("blog_post").should eq("BlogPost")
    Saci::CLI::Util.file_name("BlogPost").should eq("blog_post")
  end

  it "parses fields and rejects bad ones" do
    Saci::CLI::Generate.parse_fields(["title:string", "n:integer", "token:uuid"]).should eq([{"title", "string"}, {"n", "integer"}, {"token", "uuid"}])
    Saci::CLI::Generate.parse_fields(["id:uuid"]).should eq([{"id", "uuid"}])
    expect_raises(Saci::CLI::Error) { Saci::CLI::Generate.parse_fields(["title"]) }
    expect_raises(Saci::CLI::Error) { Saci::CLI::Generate.parse_fields(["title:money"]) }
  end
end

describe "database adapter detection" do
  it "reads the current env adapter from config/database.yml" do
    with_adapter_app("adapter_yml") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("config")
        File.write("config/database.yml", <<-YAML)
          default: &default
            adapter: sqlite3
            pool: 5
          development:
            <<: *default
          test:
            <<: *default
            adapter: postgres
          production:
            adapter: mysql
          YAML
        previous = ENV["APP_ENV"]?
        begin
          ENV.delete("APP_ENV")
          Saci::CLI::Util.db_kind("adapter_yml").should eq("sqlite")
          ENV["APP_ENV"] = "test"
          Saci::CLI::Util.db_kind("adapter_yml").should eq("postgres")
          ENV["APP_ENV"] = "production"
          Saci::CLI::Util.db_kind("adapter_yml").should eq("mysql")
        ensure
          if previous
            ENV["APP_ENV"] = previous
          else
            ENV.delete("APP_ENV")
          end
        end
      end
    end
  end

  it "reads driver dependencies from shard.yml" do
    with_adapter_app("adapter_shard") do |dir|
      Dir.cd(dir) do
        File.write("shard.yml", <<-YAML)
          name: adapter_shard
          dependencies:
            saci:
              github: pedrohvsouza/saci
            pg:
              github: will/crystal-pg
          YAML
        Saci::CLI::Util.db_kind("adapter_shard").should eq("postgres")
        File.write("shard.yml", <<-YAML)
          name: adapter_shard
          dependencies:
            mysql:
              github: crystal-lang/crystal-mysql
          YAML
        Saci::CLI::Util.db_kind("adapter_shard").should eq("mysql")
        File.write("shard.yml", <<-YAML)
          name: adapter_shard
          dependencies:
            saci:
              github: pedrohvsouza/saci
            # pg:
            #   github: will/crystal-pg
            # mysql:
            #   github: crystal-lang/crystal-mysql
          YAML
        Saci::CLI::Util.db_kind("adapter_shard").should eq("sqlite")
      end
    end
  end

  it "falls back to the entrypoint's driver require" do
    with_adapter_app("adapter_entry") do |dir|
      Dir.cd(dir) do
        File.write("src/adapter_entry.cr", "require \"pg\"\nrequire \"saci\"\n")
        Saci::CLI::Util.db_kind("adapter_entry").should eq("postgres")
        File.write("src/adapter_entry.cr", "require \"mysql\"\nrequire \"saci\"\n")
        Saci::CLI::Util.db_kind("adapter_entry").should eq("mysql")
        File.write("src/adapter_entry.cr", "require \"saci\"\n")
        Saci::CLI::Util.db_kind("adapter_entry").should eq("sqlite")
      end
    end
  end

  it "prefers database.yml over shard.yml and the entrypoint" do
    with_adapter_app("adapter_order") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("config")
        File.write("src/adapter_order.cr", "require \"pg\"\n")
        File.write("shard.yml", "name: adapter_order\ndependencies:\n  mysql:\n    github: crystal-lang/crystal-mysql\n")
        File.write("config/database.yml", "development:\n  adapter: sqlite3\n")
        Saci::CLI::Util.db_kind("adapter_order").should eq("sqlite")
        File.delete("config/database.yml")
        Saci::CLI::Util.db_kind("adapter_order").should eq("mysql")
        File.write("shard.yml", "name: adapter_order\n")
        Saci::CLI::Util.db_kind("adapter_order").should eq("postgres")
      end
    end
  end

  it "uses the shared detection in generated runners" do
    with_adapter_app("adapter_inspect") do |dir|
      Dir.cd(dir) do
        File.write("shard.yml", "name: adapter_inspect\ndependencies:\n  pg:\n    github: will/crystal-pg\n")
        Saci::CLI::Inspect::Runner.db_kind("adapter_inspect").should eq("postgres")
        Saci::CLI::Inspect::Runner.driver_require_line("adapter_inspect").should contain("require \"pg\"")
        Saci::CLI::Inspect::Runner.db_default("adapter_inspect").should start_with("postgres://localhost/adapter_inspect_")
      end
    end
  end
end

describe "saci new" do
  it "generates a complete skeleton" do
    with_tmp_app do |dir|
      File.exists?(File.join(dir, "shard.yml")).should be_true
      File.read(File.join(dir, "shard.yml")).should contain("name: cli_test_app")
      File.exists?(File.join(dir, "src", "cli_test_app.cr")).should be_true
      File.exists?(File.join(dir, "src", "controllers", "home_controller.cr")).should be_true
      File.exists?(File.join(dir, "src", "channels", "application_channel.cr")).should be_true
      File.exists?(File.join(dir, "src", "jobs", "application_job.cr")).should be_true
      File.exists?(File.join(dir, "src", "mailers", "application_mailer.cr")).should be_true
      File.exists?(File.join(dir, "src", "models", "application_record.cr")).should be_true
      File.exists?(File.join(dir, "db", "migrate.cr")).should be_true
      File.exists?(File.join(dir, "db", "migrations.cr")).should be_true
      File.exists?(File.join(dir, "config", "environments", "development.cr")).should be_true
      File.exists?(File.join(dir, "config", "environments", "test.cr")).should be_true
      File.exists?(File.join(dir, "config", "environments", "production.cr")).should be_true
      File.exists?(File.join(dir, "config", "locales", "en.yml")).should be_true
      File.exists?(File.join(dir, "config", "master.key")).should be_true
      File.exists?(File.join(dir, "config", "credentials.yml.enc")).should be_true
      File.exists?(File.join(dir, "src", "views", "layouts", "application.ecr")).should be_true
      File.exists?(File.join(dir, "src", "views", "home", "index.ecr")).should be_true
      File.read(File.join(dir, ".gitignore")).should contain("/config/master.key")
      File.read(File.join(dir, "db", "migrations.cr")).should contain("SACI_MIGRATIONS = [] of Saci::Record::Migration.class")
      File.exists?(File.join(dir, "spec", "spec_helper.cr")).should be_true
      helper = File.read(File.join(dir, "spec", "spec_helper.cr"))
      helper.should contain("APP_ENV")
      helper.index(%(ENV["APP_ENV"] = "test")).not_nil!.should be <
                                                               helper.index(%(require "../config/environments/*")).not_nil!
      helper.should contain("Saci.setup_spec_logging")
      helper.should contain("Migrator.migrate")
      File.read(File.join(dir, "spec", "spec_helper.cr")).should contain("src/channels/*")
      File.read(File.join(dir, "src", "cli_test_app.cr")).should contain("APP_ENV")
    end
  end

  it "refuses non-empty directories" do
    dir = File.join(SPEC_TMP, "saci-cli-nonempty-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "x.txt"), "x")
      expect_raises(Saci::CLI::Error) do
        Saci::CLI::New.create("whatever", dir: dir, skip_shards: true, skip_git: true)
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "saci generate" do
  it "generates the OTP table migration" do
    with_tmp_app(name: "cli_otp") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["otp"]).should eq(0)
        migrations = Dir.glob("db/migrate/*_create_saci_otp_codes.cr")
        migrations.size.should eq(1)
        migration = File.read(migrations.first)
        migration.should contain("class CreateSaciOtpCodes < Record::Migration")
        migration.should contain("OTP.create_table(self)")
        File.read("db/migrations.cr").should contain("CreateSaciOtpCodes")

        Saci::CLI::Destroy.run(["otp"]).should eq(0)
        Dir.glob("db/migrate/*_create_saci_otp_codes.cr").should be_empty
        File.read("db/migrations.cr").should_not contain("CreateSaciOtpCodes")
      end
    end
  end

  it "generates a model, migration and manifest entry" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string", "views:integer", "published:boolean"])
        model = File.read("src/models/post.cr")
        model.should contain("class Post < ApplicationRecord")
        model.should contain("column title : String")
        model.should contain("column views : Int64")
        model.should contain("column published : Bool")
        model.should contain("timestamps")

        migrations = Dir.glob("db/migrate/*_create_posts.cr")
        migrations.size.should eq(1)
        mig = File.read(migrations.first)
        mig.should contain("class CreatePosts < Record::Migration")
        mig.should contain("create_table :posts")
        mig.should contain("t.string :title")
        mig.should contain("t.timestamps")

        File.read("db/migrations.cr").should contain("CreatePosts")
      end
    end
  end

  it "generates a model spec alongside the model" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        spec = File.read("spec/models/post_spec.cr")
        spec.should contain("describe Post")
        spec.should contain("clean_database!")
      end
    end
  end

  it "generates uuid fields and uuid primary keys" do
    with_tmp_app(name: "cli_uuid") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Token", "id:uuid", "value:uuid", "label:string"])
        model = File.read("src/models/token.cr")
        model.should contain("column id : UUID, primary: true")
        model.should contain("column value : UUID")
        model.should contain("column label : String")
        model.should_not contain("column id : Int64")

        migrations = Dir.glob("db/migrate/*_create_tokens.cr")
        migrations.size.should eq(1)
        mig = File.read(migrations.first)
        mig.should contain("create_table :tokens, id: :uuid do |t|")
        mig.should contain("t.uuid :value")
        mig.should contain("t.string :label")
        mig.should_not contain("t.uuid :id")

        spec = File.read("spec/models/token_spec.cr")
        spec.should contain("id: UUID.random")
        spec.should contain("value: UUID.random")
      end
    end
  end

  it "supports uuid fields in models, migrations and scaffolds" do
    with_tmp_app(name: "cli_uuid") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "ApiKey", "token:uuid"])
        File.read("src/models/api_key.cr").should contain("column token : UUID")
        File.read(Dir.glob("db/migrate/*_create_api_keys.cr").first).should contain("t.uuid :token")
        File.read("spec/models/api_key_spec.cr").should contain("token: UUID.random")

        Saci::CLI::Generate.run(["migration", "AddTokenToApiKeys", "token:uuid"])
        File.read(Dir.glob("db/migrate/*_add_token_to_api_keys.cr").first)
          .should contain("add_column :api_keys, :token, :uuid")

        Saci::CLI::Generate.run(["scaffold", "Card", "token:uuid"])
        File.read("src/models/card.cr").should contain("column token : UUID")
        File.read("spec/models/card_spec.cr").should contain("token: UUID.random")

        Saci::CLI::Generate.run(["resource", "Widget", "token:uuid", "name:string"])
        File.read("src/controllers/widgets_controller.cr").should contain("Record.to_uuid(v)")
        File.read("spec/requests/widgets_controller_spec.cr").should contain("token: UUID.random")
      end
    end
  end

  it "reads UUID columns from an existing model for scaffold_controller and admin" do
    with_tmp_app(name: "cli_uuid_reuse") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Device", "token:uuid"])

        Saci::CLI::Generate.run(["scaffold_controller", "Device"])
        File.read("src/controllers/devices_controller.cr").should contain("Record.to_uuid(v)")
        File.read("src/views/devices/new.ecr").should contain(%(f.text_field("token")))
        File.read("spec/requests/devices_controller_spec.cr").should contain("token: UUID.random")

        Saci::CLI::Generate.run(["admin", "Device", "token:uuid"])
        File.read("src/controllers/admin/devices_controller.cr").should contain("Record.to_uuid(v)")
        File.read("src/views/admin/devices/edit.ecr").should contain(%(f.text_field("token")))
        File.read("spec/requests/admin/devices_controller_spec.cr").should contain("token: UUID.random")
      end
    end
  end

  it "generates a controller with actions" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["controller", "Posts", "index", "show"])
        src = File.read("src/controllers/posts_controller.cr")
        src.should contain("class PostsController < ApplicationController")
        src.should contain("def index")
        src.should contain("def show")

        req = File.read("spec/requests/posts_controller_spec.cr")
        req.should contain("TestSession.serve")
        req.should contain("r.get \"/posts\", PostsController, :index")
        req.should contain("r.get \"/posts/:id\", PostsController, :show")
        req.should contain("app.get(\"/posts\")")
        req.should contain("app.get(\"/posts/1\")")
      end
    end
  end

  it "generates request specs with real verbs (create->POST, update->PATCH, destroy->DELETE)" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["controller", "Posts", "index", "show", "create", "update", "destroy"])
        req = File.read("spec/requests/posts_controller_spec.cr")
        req.should contain("r.get \"/posts\", PostsController, :index")
        req.should contain("r.get \"/posts/:id\", PostsController, :show")
        req.should contain("r.post \"/posts\", PostsController, :create")
        req.should contain("r.patch \"/posts/:id\", PostsController, :update")
        req.should contain("r.delete \"/posts/:id\", PostsController, :destroy")
        req.should contain("app.get(\"/posts\")")
        req.should contain("app.get(\"/posts/1\")")
        req.should contain("app.post(\"/posts\")")
        req.should contain("app.patch(\"/posts/1\")")
        req.should contain("app.delete(\"/posts/1\")")
      end
    end
  end

  it "generates AddIndex migrations with add_index (not add_column)" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddIndexToFollows", "follower_id:integer", "--unique"])
        migrations = Dir.glob("db/migrate/*_add_index_to_follows.cr")
        migrations.size.should eq(1)
        mig = File.read(migrations.first)
        mig.should contain("add_index :follows, :follower_id, unique: true")
        mig.should_not contain("add_column")
        File.read("db/migrations.cr").should contain("AddIndexToFollows")
      end
    end
  end

  it "generates non-unique AddIndex migrations from the name pattern alone" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddIndexToFollows", "follower_id"])
        mig = File.read(Dir.glob("db/migrate/*_add_index_to_follows.cr").first)
        mig.should contain("add_index :follows, :follower_id")
        mig.should_not contain("unique: true")
        mig.should_not contain("add_column")
      end
    end
  end

  it "generates composite unique indexes" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddIndexToFollows", "follower_id:integer", "followed_id:integer", "--unique"])
        mig = File.read(Dir.glob("db/migrate/*_add_index_to_follows.cr").first)
        mig.should contain("add_index :follows, [:follower_id, :followed_id], unique: true")
      end
    end
  end

  it "emits add_index for --unique even with a generic AddXToY name" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddFollowedToFollows", "followed_id:integer", "--unique"])
        mig = File.read(Dir.glob("db/migrate/*_add_followed_to_follows.cr").first)
        mig.should contain("add_index :follows")
        mig.should_not contain("add_column")
      end
    end
  end

  it "parses db:migrate --all without running crystal" do
    parsed = Saci::CLI::Db.parse(["--all"])
    parsed[:all].should be_true
    parsed[:script_args].should eq(["--all"])

    parsed = Saci::CLI::Db.parse([] of String)
    parsed[:all].should be_false

    parsed = Saci::CLI::Db.parse(["2", "--all"])
    parsed[:all].should be_true
    parsed[:script_args].should contain("2")
    parsed[:script_args].should contain("--all")

    parsed = Saci::CLI::Db.parse(["--", "--link-flags=-Lx"])
    parsed[:crystal_flags].should eq(["--link-flags=-Lx"])
  end

  it "migrate runner template migrates all databases with --all" do
    runner = Saci::CLI::New.migrate_runner("blog")
    runner.should contain("--ignore")
    runner.should contain("Saci::Record.schema_check_ignore")
    runner.should contain("--all")
    runner.should contain("configuration_names")
    runner.should contain("Migrated")
  end

  it "clean_all! truncates every connected database" do
    primary_path = "#{SPEC_TMP}/saci_clean_all_primary_#{Random.rand(1_000_000)}.db"
    extra_path = "#{SPEC_TMP}/saci_clean_all_extra_#{Random.rand(1_000_000)}.db"
    begin
      Saci::Record.connect("sqlite3://#{primary_path}")
      # Reuse the conventional "analytics" name so later multidb specs
      # (which assert exact configuration_names) are not polluted.
      Saci::Record.establish_connection("analytics", "sqlite3://#{extra_path}")
      Saci::Record.database("primary").exec("CREATE TABLE \"things\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"name\" TEXT)")
      Saci::Record.database("analytics").exec("CREATE TABLE \"things\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"name\" TEXT)")
      Saci::Record.database("primary").exec("INSERT INTO \"things\" (\"name\") VALUES (?)", "a")
      Saci::Record.database("analytics").exec("INSERT INTO \"things\" (\"name\") VALUES (?)", "b")
      Saci::Record.clean_all!
      Saci::Record.database("primary").scalar("SELECT COUNT(*) FROM \"things\"").should eq(0)
      Saci::Record.database("analytics").scalar("SELECT COUNT(*) FROM \"things\"").should eq(0)
    ensure
      begin
        Saci::Record.database("primary").close
      rescue
      end
      begin
        Saci::Record.database("analytics").close
      rescue
      end
      File.delete(primary_path) if File.exists?(primary_path)
      File.delete(extra_path) if File.exists?(extra_path)
      File.delete("#{primary_path}-wal") if File.exists?("#{primary_path}-wal")
      File.delete("#{primary_path}-shm") if File.exists?("#{primary_path}-shm")
      File.delete("#{extra_path}-wal") if File.exists?("#{extra_path}-wal")
      File.delete("#{extra_path}-shm") if File.exists?("#{extra_path}-shm")
    end
  end

  it "picks postgres/mysql/sqlite drivers, requires and URLs (template-level)" do
    Saci::CLI::New.normalize_db("postgres").should eq("postgres")
    Saci::CLI::New.normalize_db("postgresql").should eq("postgres")
    Saci::CLI::New.normalize_db("mysql").should eq("mysql")
    Saci::CLI::New.normalize_db("sqlite").should eq("sqlite")
    expect_raises(Saci::CLI::Error) { Saci::CLI::New.normalize_db("oracle") }

    opts = Saci::CLI::New.parse_opts(["blog", "--db=postgres"])
    opts[:db].should eq("postgres")
    opts = Saci::CLI::New.parse_opts(["blog", "--db", "mysql"])
    opts[:db].should eq("mysql")
    opts = Saci::CLI::New.parse_opts(["blog"])
    opts[:db].should eq("sqlite")

    Saci::CLI::New.shard_yml("blog", "/tmp/saci", "postgres").should contain("will/crystal-pg")
    Saci::CLI::New.shard_yml("blog", "/tmp/saci", "mysql").should contain("crystal-mysql")
    Saci::CLI::New.shard_yml("blog", "/tmp/saci", "sqlite").should contain("# pg:")

    Saci::CLI::New.entrypoint("blog", "postgres").should contain("require \"pg\"")
    Saci::CLI::New.entrypoint("blog", "postgres").should contain("postgres://localhost/blog_")
    Saci::CLI::New.entrypoint("blog", "mysql").should contain("require \"mysql\"")
    Saci::CLI::New.entrypoint("blog", "mysql").should contain("mysql://root@localhost/blog_")
    Saci::CLI::New.entrypoint("blog", "sqlite").should contain("sqlite3://./db/blog_")
    Saci::CLI::New.entrypoint("blog", "sqlite").should_not contain("require \"pg\"")

    Saci::CLI::New.migrate_runner("blog", "postgres").should contain("require \"pg\"")
    Saci::CLI::New.migrate_runner("blog", "postgres").should contain("postgres://localhost/blog_")
    Saci::CLI::New.spec_helper("blog", "mysql").should contain("require \"mysql\"")
    Saci::CLI::New.spec_helper("blog", "mysql").should contain("mysql://root@localhost/blog_test")
  end

  it "creates apps with the picked database" do
    dir = File.join(SPEC_TMP, "saci-cli-db-pick-#{Random.rand(1_000_000)}")
    begin
      Saci::CLI::New.create("dbpickapp", dir: dir, skip_shards: true, skip_git: true, db: "postgres")
      File.read(File.join(dir, "shard.yml")).should contain("will/crystal-pg")
      File.read(File.join(dir, "src", "dbpickapp.cr")).should contain("require \"pg\"")
      File.read(File.join(dir, "db", "migrate.cr")).should contain("--all")
      File.read(File.join(dir, "spec", "spec_helper.cr")).should contain("postgres://localhost/dbpickapp_test")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "generates AddXToY migrations with columns" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        migrations = Dir.glob("db/migrate/*_add_bio_to_users.cr")
        migrations.size.should eq(1)
        File.read(migrations.first).should contain("add_column :users, :bio, :text")
        File.read("db/migrations.cr").should contain("AddBioToUsers")
      end
    end
  end

  it "fails fast on migration filename/class mismatches and duplicates" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        bad = Dir.glob("db/migrate/*_add_bio_to_users.cr").first
        File.write(bad, File.read(bad).sub("class AddBioToUsers", "class AddBiographyToUsers"))
        expect_raises(Saci::CLI::Error, /AddBiographyToUsers.*AddBioToUsers|AddBioToUsers.*AddBiographyToUsers/) do
          Saci::CLI::Generate.regenerate_manifest!
        end

        File.delete(bad)
        Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        # A second identical migration creates a second file with the same
        # class — regenerate (called at the end of `run`) must refuse.
        expect_raises(Saci::CLI::Error, /uplicate/) do
          Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        end
      end
    end
  end

  it "generates a channel with a spec" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["channel", "Chat"])
        src = File.read("src/channels/chat_channel.cr")
        src.should contain("class ChatChannel < ApplicationChannel")
        src.should contain("stream_from")
        req = File.read("spec/channels/chat_channel_spec.cr")
        req.should contain("TestClient")
        req.should contain("r.cable \"/cable\", ChatChannel")
      end
    end
  end

  it "generates jobs and mailers with specs" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["job", "Welcome"])
        File.read("src/jobs/welcome_job.cr").should contain("class WelcomeJob < ApplicationJob")
        File.read("spec/jobs/welcome_job_spec.cr").should contain("perform_later")

        Saci::CLI::Generate.run(["mailer", "User"])
        File.read("src/mailers/user_mailer.cr").should contain("class UserMailer < ApplicationMailer")
        File.read("spec/mailers/user_mailer_spec.cr").should contain("deliver_now")
      end
    end
  end

  it "generates a full scaffold stack" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["scaffold", "Post", "title:string"])
        File.read("src/models/post.cr").should contain("class Post < ApplicationRecord")
        controller = File.read("src/controllers/posts_controller.cr")
        controller.should contain("class PostsController < ApplicationController")
        controller.should contain("def index")
        controller.should contain("render_template :index")
        controller.should contain("def create")
        controller.should contain("def update")
        controller.should contain("def destroy")
        controller.should_not contain("PostsController#")
        %w[index show new edit].each do |view|
          File.exists?("src/views/posts/#{view}.ecr").should be_true
        end
        File.read("src/views/posts/new.ecr").should contain("form_with")
        Dir.glob("db/migrate/*_create_posts.cr").size.should eq(1)
        File.exists?("spec/models/post_spec.cr").should be_true
        req = File.read("spec/requests/posts_controller_spec.cr")
        req.should contain("scaffold requests")
        File.read("db/migrations.cr").should contain("CreatePosts")
        entry = File.read("src/cli_test_app.cr")
        entry.should contain(%(r.resources "posts", PostsController))
        entry.should_not contain("only: [:index, :show, :create, :update, :destroy]")
      end
    end
  end

  it "generates an admin scaffold with search, sort and pagination" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string", "published:boolean"])
        Saci::CLI::Generate.run(["admin", "Post", "title:string", "published:boolean"])
        src = File.read("src/controllers/admin/posts_controller.cr")
        src.should contain("module Admin")
        src.should contain("class PostsController < ::ApplicationController")
        src.should contain("before_action :require_admin")
        src.should contain("params[\"q\"]?")
        src.should contain("params[\"sort\"]?")
        src.should contain("Pagination.paginate(query, page: page, per_page: 25)")
        src.should_not contain("Saci::")
        src.should contain("params.int(\"page\", 1)")
        src.should contain("render_template(:\"admin/posts/edit\", status: 422)")
        src.should contain("redirect_to \"/admin/posts")
        src.should contain("private def require_admin")
        src.should contain("TODO")
        src.should contain("status: :forbidden")

        index = File.read("src/views/admin/posts/index.ecr")
        index.should contain("name=\"q\"")
        index.should contain("sort=")
        index.should contain("Pagination.paginate_nav(@page,")
        index.should contain("@page.records")
        index.should contain("@page.total_count")
        File.read("src/views/admin/posts/show.ecr").should contain("h(@record.title.to_s)")
        edit = File.read("src/views/admin/posts/edit.ecr")
        edit.should contain("form_with")
        edit.should contain("f.error_messages")

        req = File.read("spec/requests/admin/posts_controller_spec.cr")
        req.should contain("r.namespace(\"/admin\")")
        req.should contain("a.resources \"posts\", Admin::PostsController")
        req.should contain("app.get(\"/admin/posts")
        req.should contain("app.patch(\"/admin/posts/")
        req.should contain("app.delete(\"/admin/posts/")
        req.should contain("eq(403)")
        req.should contain("q=example")
        req.should contain("sort=")
      end
    end
  end

  it "overwrites admin files on rerun like the other generators" do
    with_tmp_app do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        Saci::CLI::Generate.run(["admin", "Post", "title:string"])
        File.write("src/controllers/admin/posts_controller.cr", "stale")
        Saci::CLI::Generate.run(["admin", "Post", "title:string", "--force"])
        File.read("src/controllers/admin/posts_controller.cr").should contain("module Admin")
      end
    end
  end

  it "rejects bad input outside an app" do
    dir = File.join(SPEC_TMP, "saci-cli-plain-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(dir)
      Dir.cd(dir) do
        expect_raises(Saci::CLI::Error) { Saci::CLI::Generate.run(["model", "Post"]) }
        expect_raises(Saci::CLI::Error) { Saci::CLI::Generate.run(["bogus", "X"]) }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "saci generate prefix handling" do
  it "drops Saci:: from generated code but keeps it in base classes" do
    with_tmp_app(name: "cli_prefix_app") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["job", "Welcome"])
        File.read("src/jobs/application_job.cr").should contain("abstract class ApplicationJob < Saci::Job::Base")
        File.read("spec/jobs/welcome_job_spec.cr").should contain("Job.with_adapter(:inline)")
        File.read("spec/jobs/welcome_job_spec.cr").should_not contain("Saci::")
      end
    end
  end

  it "keeps the prefix for apps whose installed Saci has no top-level include" do
    with_tmp_app(name: "cli_old_saci_app") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("lib/saci/src")
        File.write("lib/saci/src/saci.cr", "module Saci\nend\n")
        File.delete("src/jobs/application_job.cr")
        Saci::CLI::Generate.run(["job", "Welcome"])
        File.read("spec/jobs/welcome_job_spec.cr").should contain("Saci::Job.with_adapter(:inline)")
        File.read("src/jobs/welcome_job.cr").should contain("class WelcomeJob < ApplicationJob")
        File.read("src/jobs/application_job.cr").should contain("< Saci::Job::Base")
      end
    end
  end
end

describe "Saci::CLI dispatch" do
  it "generates secrets" do
    Saci::CLI::Secret.generate.size.should eq(128)
    Saci::CLI.run(["secret"]).should eq(0)
  end

  it "handles version and unknown commands" do
    Saci::CLI.run(["version"]).should eq(0)
    Saci::CLI.run(["help"]).should eq(0)
    Saci::CLI.run(["help", "generate"]).should eq(0)
    Saci::CLI.run(["help", "test"]).should eq(0)
    Saci::CLI.run(["nope"]).should eq(1)
  end

  it "parses serve options" do
    opts = Saci::CLI::Serve.parse([] of String)
    opts[:port].should eq("3000")
    opts[:mt].should be_false

    opts = Saci::CLI::Serve.parse(["--port", "4000", "--mt", "--workers=8", "--", "--link-flags=-Lx"])
    opts[:port].should eq("4000")
    opts[:mt].should be_true
    opts[:workers].should eq(8)
    opts[:crystal_extra].should eq(["--link-flags=-Lx"])

    opts = Saci::CLI::Serve.parse(["-w", "--watch-interval=0.2"])
    opts[:watch].should be_true
    opts[:interval].should be_close(0.2, 0.001)

    expect_raises(Saci::CLI::Error) { Saci::CLI::Serve.parse(["--bogus"]) }
  end

  it "binds every interface on a bare --host, like Vite" do
    Saci::CLI::Serve.parse(["--host"])[:host].should eq("0.0.0.0")
    opts = Saci::CLI::Serve.parse(["--host", "--port", "4000"])
    opts[:host].should eq("0.0.0.0")
    opts[:port].should eq("4000")
    Saci::CLI::Serve.parse(["--host", "-w"])[:watch].should be_true
    Saci::CLI::Serve.parse(["--host", "10.0.0.5"])[:host].should eq("10.0.0.5")
    Saci::CLI::Serve.parse(["--host=::"])[:host].should eq("::")
  end

  it "splits test args on --" do
    script, flags = Saci::CLI::Test.split_args(["spec/models", "--verbose", "--", "--link-flags=-Lx"])
    script.should eq(["spec/models", "--verbose"])
    flags.should eq(["--link-flags=-Lx"])
  end

  it "refuses to test outside an app" do
    dir = File.join(SPEC_TMP, "saci-cli-notapp-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(dir)
      Dir.cd(dir) do
        expect_raises(Saci::CLI::Error) { Saci::CLI::Test.run([] of String) }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "saci doctor CLI" do
  it "runs the rich report as text, JSON and help" do
    with_tmp_app(name: "clidoctor") do |dir|
      Dir.cd(dir) do
        io = IO::Memory.new
        err = IO::Memory.new
        Saci::CLI::Doctor.run(["--json"], io, err).should eq(0)
        parsed = JSON.parse(io.to_s)
        parsed["ok"].as_bool.should be_true
        parsed["env"].as_s.should eq("development")
        names = parsed["checks"].as_a.map { |check| check["name"].as_s }
        %w[SECRET_KEY_BASE database config/database.yml storage log tmp shard.yml shard.lock crystal linker].each do |name|
          names.should contain(name)
        end
        parsed["checks"].as_a.each do |check|
          check["label"].as_s.should be_a(String)
          check["detail"].as_s.should_not be_empty
        end

        text = IO::Memory.new
        Saci::CLI::Doctor.run([] of String, text, err).should eq(0)
        text.to_s.should contain("Saci doctor")
        text.to_s.should contain("crystal")
        text.to_s.should contain("linker")

        help = IO::Memory.new
        Saci::CLI::Doctor.run(["--help"], help, err).should eq(0)
        help.to_s.should contain("Usage: saci doctor [--strict] [--json]")
        Saci::CLI.help_text("doctor").should contain("--strict")
        Saci::CLI.help_text(nil).should contain("doctor")

        errors = IO::Memory.new
        Saci::CLI.run(["doctor", "--bogus"], errors).should eq(1)
        errors.to_s.should contain("Unknown option '--bogus'")
      end
    end
  end

  it "fails --strict on advisory warnings and reports missing feature requires" do
    with_tmp_app(name: "strictdoctor") do |dir|
      Dir.cd(dir) do
        # A fresh `saci new` app has no shard.lock (advisory warning), so
        # normal mode succeeds and --strict fails.
        Saci::CLI::Doctor.run([] of String, IO::Memory.new, IO::Memory.new).should eq(0)
        Saci::CLI::Doctor.run(["--strict"], IO::Memory.new, IO::Memory.new).should eq(1)

        File.write(File.join(dir, "src", "models", "media.cr"), <<-CR)
        class Media
          def self.kind
            Saci::Storage.valid_key?("k")
          end
        end
        CR
        io = IO::Memory.new
        Saci::CLI::Doctor.run(["--json"], io, IO::Memory.new).should eq(0)
        parsed = JSON.parse(io.to_s)
        warning = parsed["checks"].as_a.find { |check| check["name"].as_s == "feature storage" }.not_nil!
        warning["ok"].as_bool.should be_false
        warning["required"].as_bool.should be_false
        warning["label"].as_s.should eq("WARN")
        warning["detail"].as_s.should contain("src/models/media.cr:3")
        warning["detail"].as_s.should contain(%(require "saci/storage"))
        parsed["summary"]["warnings"].as_i.should be >= 1
      end
    end
  end
end

describe "saci new db/seed.cr" do
  it "scaffolds a conventional starter seed" do
    with_tmp_app do |dir|
      seed = File.read(File.join(dir, "db", "seed.cr"))
      seed.should contain("saci db:seed")
      seed.should contain("Post.create!")
    end
  end
end

class CliRoutesDumpController < Saci::Controller
  def show
    render text: "ok"
  end
end

describe "saci routes --boot" do
  it "lists routes drawn in loops from the router itself" do
    router = Saci::Router.new.draw do |r|
      ["/jogo-a", "/jogo-b"].each { |path| r.get path, CliRoutesDumpController, :show }
      r.post("/inline") { |_ctx, _params| nil }
      r.fallback CliRoutesDumpController, :show
    end
    rows = router.route_rows
    rows.should contain({"GET", "/jogo-a", "CliRoutesDumpController#show"})
    rows.should contain({"GET", "/jogo-b", "CliRoutesDumpController#show"})
    rows.should contain({"POST", "/inline", "(block)"})
    rows.last.should eq({"*", "*", "(fallback)"})
  end

  it "parses the table the booted app prints between markers" do
    text = String.build do |io|
      io << "boot noise\n" << Saci::Application::ROUTES_DUMP_BEGIN << "\n"
      io << "GET\t/jogo-a\tPlaygroundsController#soon\n"
      io << "WS\t/cable\t(socket)\n"
      io << Saci::Application::ROUTES_DUMP_END << "\n"
    end
    rows = Saci::CLI::Inspect::Routes.parse_dump(text).not_nil!
    rows.map { |r| "#{r.verb} #{r.path} #{r.target}" }.should eq(["GET /jogo-a PlaygroundsController#soon", "WS /cable (socket)"])
    Saci::CLI::Inspect::Routes.parse_dump("compile error").should be_nil
  end
end

describe "saci serve port check" do
  it "detects a port that is already taken" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    begin
      Saci::CLI::Serve.port_in_use?("127.0.0.1", port).should be_true
      Saci::CLI::Serve.free_port("127.0.0.1", port.to_s).should be > port
    ensure
      server.close
    end
    Saci::CLI::Serve.port_in_use?("127.0.0.1", port).should be_false
    Saci::CLI::Serve.free_port("127.0.0.1", port.to_s).should eq(port)
  end

  it "binds the app to the next port when the requested one is taken" do
    taken = TCPServer.new("127.0.0.1", 0)
    port = taken.local_address.port
    server = HTTP::Server.new { |ctx| ctx.response.print "ok" }
    begin
      Saci::Application.bind!(server, "127.0.0.1", port).should be > port
    ensure
      server.close
      taken.close
    end
  end
end

describe "saci routes" do
  it "falls back to the entrypoint when src/routes.cr is absent" do
    with_tmp_app(name: "cli_routes_app") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Inspect::Routes.locate!("cli_routes_app").should eq("src/cli_routes_app.cr")
        rows = Saci::CLI::Inspect::Routes.parse(File.read("src/cli_routes_app.cr"))
        rows.map { |r| "#{r.verb} #{r.path} #{r.target}" }.should contain("GET / HomeController#index")
        Saci::CLI::Inspect::Routes.run([] of String).should eq(0)
      end
    end
  end

  it "prefers src/routes.cr and expands resources, constraints, namespaces, redirects and blocks" do
    with_tmp_app(name: "cli_routes_src") do |dir|
      Dir.cd(dir) do
        File.write("src/routes.cr", <<-CRYSTAL)
          router = Saci::Router.new.draw do |r|
            r.root HomeController, :index
            r.get "/hello", HomeController, :index
            r.post "/users", UsersController, :create, constraints: {"id" => /\\d+/}
            r.get("/ping") { |ctx, params| ctx.response.print("pong") }
            r.redirect("/u/:username", to: "/~%{username}", status: 301)
            r.resources "posts", PostsController, only: [:index, :show]
            r.namespace("/api") do |api|
              api.get "/hello", HomeController, :index
            end
          end
          CRYSTAL
        Saci::CLI::Inspect::Routes.locate!("cli_routes_src").should eq("src/routes.cr")
        rows = Saci::CLI::Inspect::Routes.parse(File.read("src/routes.cr"))
        lines = rows.map { |r| "#{r.verb} #{r.path} #{r.target}" }
        lines.should contain("GET / HomeController#index")
        lines.should contain("GET /hello HomeController#index")
        lines.should contain("POST /users UsersController#create [constraints]")
        lines.should contain("GET /ping (block)")
        lines.should contain("GET /u/:username redirect -> /~%{username}")
        lines.should contain("GET /posts PostsController#index")
        lines.should contain("GET /posts/:id PostsController#show")
        lines.any? { |l| l.includes?("PostsController#create") }.should be_false
        lines.should contain("GET /api/hello HomeController#index")
        Saci::CLI.run(["routes"]).should eq(0)
        Saci::CLI.run(["help", "routes"]).should eq(0)
      end
    end
  end

  it "expands the route helper written by the resource generator" do
    with_tmp_app(name: "cli_routes_helper") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["resource", "Comment", "body:text"]).should eq(0)
        rows = Saci::CLI::Inspect::Routes.parse(File.read("src/cli_routes_helper.cr"))
        lines = rows.map { |r| "#{r.verb} #{r.path} #{r.target}" }
        lines.should contain("GET /comments CommentsController#index")
        lines.should contain("GET /comments/:id CommentsController#show")
        lines.any? { |l| l.includes?("CommentsController#new") }.should be_false
        lines.any? { |l| l.includes?("CommentsController#create") }.should be_true
      end
    end
  end

  it "errors clearly outside an app" do
    dir = File.join(SPEC_TMP, "saci-cli-noroutes-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "shard.yml"), "name: plainapp\n")
      Dir.cd(dir) do
        expect_raises(Saci::CLI::Error, /src\/routes\.cr/) { Saci::CLI::Inspect::Routes.run([] of String) }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "generated model requires" do
  it "loads ApplicationRecord before the models glob in every boot and runner file" do
    with_tmp_app(name: "cli_require_order") do |dir|
      Dir.cd(dir) do
        File.write("src/models/answer.cr", "class Answer < ApplicationRecord\nend\n")
        sources = {
          "src/cli_require_order.cr" => {File.read("src/cli_require_order.cr"), "./models"},
          "db/migrate.cr"            => {File.read("db/migrate.cr"), "../src/models"},
          "spec/spec_helper.cr"      => {File.read("spec/spec_helper.cr"), "../src/models"},
          "runner"                   => {Saci::CLI::Inspect::Runner.wrapper_source(code_body: "1"), "../src/models"},
          "task"                     => {Saci::CLI::TaskCommand.runner_source("x"), "../src/models"},
          "db runner"                => {Saci::CLI::Util.models_require("../src"), "../src/models"},
        }
        sources.each do |file, (src, models)|
          base = src.index(%(require "#{models}/application_record")) || fail "#{file} does not require application_record"
          glob = src.index(%(require "#{models}/**")) || fail "#{file} does not require the models glob"
          base.should be < glob
          src.should_not contain(%(require "#{models}/*"\n))
        end
      end
    end
  end
end

describe "saci runner" do
  it "builds wrappers with app context and verbatim code" do
    with_tmp_app(name: "cli_runner_src") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("src/services")
        File.write("src/services/greeter.cr", "module Greeter; end\n")
        Dir.mkdir_p("config/initializers")
        File.write("config/initializers/x.cr", "X = 1\n")
        src = Saci::CLI::Inspect::Runner.wrapper_source(code_body: "puts \"#{40 + 2} \#{x}\"")
        src.should contain("Saci::Record.connect")
        src.should contain("require \"../src/models/**\"")
        src.should contain("require \"../src/services/**\"")
        src.should contain("require \"../config/initializers/*\"")
        src.index("../src/services/**").not_nil!.should be < src.index("../src/models/**").not_nil!
        src.index("../src/models/application_record").not_nil!.should be < src.index("../src/models/**").not_nil!
        src.index("../src/controllers/application_controller").not_nil!.should be < src.index("../src/controllers/**").not_nil!
        src.should contain("puts \"#{40 + 2} \#{x}\"")
      end
    end
  end

  it "loads every directory under src/ by default, skipping the entry point" do
    with_tmp_app(name: "cli_load_paths") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("src/etl/sources")
        File.write("src/etl/sources/census.cr", "module Census; end\n")
        Dir.mkdir_p("src/services")
        File.write("src/services/greeter.cr", "module Greeter; end\n")
        Dir.mkdir_p("src/helpers")
        File.write("src/helpers/view_helpers.cr", "module ViewHelpers; end\n")
        Dir.mkdir_p("src/lib")
        File.write("src/lib/tool.cr", "module Tool; end\n")
        File.write("src/routes.cr", "module AppRoutes; end\n")
        paths = Saci::CLI::Util.load_paths
        paths.should contain("src/etl")
        paths.should contain("src/views")
        paths.should_not contain("src/cli_load_paths.cr")
        paths.should_not contain("src/routes.cr")
        paths.index("src/helpers").not_nil!.should be < paths.index("src/services").not_nil!
        paths.index("src/services").not_nil!.should be < paths.index("src/models").not_nil!
        paths.index("src/mailers").not_nil!.should be < paths.index("src/assets").not_nil!

        requires = Saci::CLI::Util.load_path_requires
        requires.should contain(%(require "../src/etl/**"\n))
        requires.should contain(%(require "../src/helpers/**"\n))
        requires.should contain(%(require "../src/lib/**"\n))
        requires.should_not contain("src/views")
        requires.should_not contain("src/assets")
        requires.should_not contain("cli_load_paths")
        base = requires.index("../src/models/application_record").not_nil!
        {"../src/helpers/**", "../src/lib/**"}.each do |path|
          requires.index(path).not_nil!.should be < base
        end
        requires.index("../src/etl/**").not_nil!.should be > base
        requires.index("../src/controllers/application_controller").not_nil!.should be < requires.index("../src/models/**").not_nil!

        File.write("db/seed.cr", "puts 1\n")
        {
          "runner"           => Saci::CLI::Inspect::Runner.wrapper_source(code_body: "1"),
          "task"             => Saci::CLI::TaskCommand.runner_source("x"),
          "db:seed:replant"  => Saci::CLI::Db.seed_replant_source("db/seed.cr", "sqlite"),
          "initializers run" => Saci::CLI::Info.initializers_run_source(["config/initializers/cors.cr"]),
        }.each do |label, source|
          fail "#{label} does not load the app's load paths" unless source.includes?(requires)
        end
      end
    end
  end

  it "reads load_paths from config/application.yml" do
    with_tmp_app(name: "cli_load_paths_cfg") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("src/etl")
        File.write("src/etl/run.cr", "module Run; end\n")
        Dir.mkdir_p("lib/geo")
        File.write("lib/geo/reader.cr", "module Reader; end\n")
        File.write("src/routes.cr", "module AppRoutes; end\n")
        File.write("config/application.yml", "load_paths:\n  - src/models\n  - src/etl/\n  - lib/geo/reader\n")
        Saci::CLI::Util.load_paths.should eq(["src/models", "src/etl", "lib/geo/reader.cr"])
        requires = Saci::CLI::Util.load_path_requires
        requires.should eq(%(require "../src/models/application_record"\nrequire "../src/models/**"\nrequire "../src/etl/**"\nrequire "../lib/geo/reader"\n))

        File.write("config/application.yml", "load_paths:\n  - src/**\n")
        paths = Saci::CLI::Util.load_paths
        paths.should contain("src/etl")
        paths.should contain("src/routes.cr")
        paths.should_not contain("src")
        paths.should_not contain("src/cli_load_paths_cfg.cr")

        File.write("config/application.yml", "load_paths:\n  - src/*\n")
        globbed = Saci::CLI::Util.load_paths
        globbed.should contain("src/models")
        globbed.should contain("src/routes.cr")
        globbed.should_not contain("src/cli_load_paths_cfg.cr")

        File.write("config/application.yml", "other: 1\n")
        Saci::CLI::Util.load_paths.should contain("src/etl")

        File.write("config/application.yml", "load_paths:\n  - src/missing\n")
        expect_raises(Saci::CLI::Error, /src\/missing/) { Saci::CLI::Util.load_paths }
        File.write("config/application.yml", "load_paths: src\n")
        expect_raises(Saci::CLI::Error, /must be a list/) { Saci::CLI::Util.load_paths }
        File.write("config/application.yml", "load_paths:\n  - /etc\n")
        expect_raises(Saci::CLI::Error, /relative/) { Saci::CLI::Util.load_paths }
      end
    end
  end

  it "relativizes require paths" do
    Saci::CLI::Inspect::Runner.relativize("/a/b/tmp", "/a/b/src/x.cr").should eq("../src/x.cr")
    Saci::CLI::Inspect::Runner.relativize("/a/tmp", "/x/y.cr").should eq("../../x/y.cr")
  end

  it "rejects bad input" do
    with_tmp_app(name: "cli_runner_bad") do |dir|
      Dir.cd(dir) do
        expect_raises(Saci::CLI::Error) { Saci::CLI::Inspect::Runner.run([] of String) }
        expect_raises(Saci::CLI::Error) { Saci::CLI::Inspect::Runner.run(["-e", "1", "x.cr"]) }
        expect_raises(Saci::CLI::Error) { Saci::CLI::Inspect::Runner.run_file("nope.cr") }
        expect_raises(Saci::CLI::Error) { Saci::CLI::Inspect::Runner.run(["--bogus"]) }
      end
    end
  end

  # The runner wrapper requires the framework via a file-relative path;
  # link_framework_lib! makes bare `db`/`sqlite3` requires resolve.
  it "executes -e code in app context (models loaded, DB connected)" do
    with_tmp_app(name: "cli_runner_eval") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.write("src/models/widget.cr", "class Widget < ApplicationRecord\n  def self.greet : String\n    \"widget-ok\"\n  end\nend\n")
        Dir.mkdir_p("src/etl/sources")
        File.write("src/etl/sources/census.cr", "module Etl::Census\n  def self.label : String\n    \"etl-ok\"\n  end\nend\n")
        code = "File.write(\"runner_marker.txt\", \"\#{Widget.greet}:\#{Etl::Census.label}:\#{Saci::Record.connection.scalar(\"SELECT 1\")}\")"
        Saci::CLI::Inspect::Runner.run_code(code).should eq(0)
        File.read("runner_marker.txt").should eq("widget-ok:etl-ok:1")
      end
    end
  end

  it "executes a file in app context" do
    with_tmp_app(name: "cli_runner_file") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.write("ops_script.cr", "File.write(\"file_marker.txt\", \"file-ok\")\n")
        Saci::CLI::Inspect::Runner.run_file("ops_script.cr").should eq(0)
        File.read("file_marker.txt").should eq("file-ok")
        Saci::CLI.run(["help", "runner"]).should eq(0)
      end
    end
  end
end

describe "saci db:seed" do
  it "prefers db/seed.cr over db/seeds.cr" do
    with_tmp_app(name: "cli_seed_order") do |dir|
      Dir.cd(dir) do
        File.write("db/seeds.cr", "puts 1\n")
        Saci::CLI::Inspect::Seed.resolve.should eq("db/seed.cr")
        File.delete("db/seed.cr")
        Saci::CLI::Inspect::Seed.resolve.should eq("db/seeds.cr")
        File.delete("db/seeds.cr")
        Saci::CLI::Inspect::Seed.resolve.should be_nil
      end
    end
  end

  it "prints the conventional template and exits 1 when no seed exists" do
    with_tmp_app(name: "cli_seed_missing") do |dir|
      Dir.cd(dir) do
        File.delete("db/seed.cr")
        Saci::CLI::Inspect::Seed.run([] of String).should eq(1)
        Saci::CLI.run(["help", "db:seed"]).should eq(0)
      end
    end
  end

  it "runs the seed file in app context" do
    with_tmp_app(name: "cli_seed_run") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.write("db/seed.cr", "File.write(\"seed_marker.txt\", \"seeded\")\n")
        Saci::CLI::Inspect::Seed.run([] of String).should eq(0)
        File.read("seed_marker.txt").should eq("seeded")
      end
    end
  end
end

describe "saci console" do
  it "quits the loop on exit without compiling" do
    Saci::CLI::Inspect::Console.run([] of String, IO::Memory.new("exit\n")).should eq(0)
    Saci::CLI::Inspect::Console.run([] of String, IO::Memory.new("  \nquit\n")).should eq(0)
    Saci::CLI.run(["help", "console"]).should eq(0)
  end

  it "runs -e code like runner" do
    with_tmp_app(name: "cli_console_eval") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        Saci::CLI::Inspect::Console.run(["-e", "File.write(\"console_marker.txt\", \"console-ok\")"]).should eq(0)
        File.read("console_marker.txt").should eq("console-ok")
      end
    end
  end

  it "supports -e/--env for the console environment" do
    output = IO::Memory.new
    Saci::CLI::Inspect::Console.run(["--env=test"], IO::Memory.new("exit\n"), output).should eq(0)
    output.to_s.should contain("APP_ENV=test")
    output.to_s.should contain("saci(test)> ")

    output = IO::Memory.new
    Saci::CLI::Inspect::Console.run(["-e", "test"], IO::Memory.new("exit\n"), output).should eq(0)
    output.to_s.should contain("APP_ENV=test")
  end

  it "detects complete expressions and multi-line blocks" do
    complete = Saci::CLI::Inspect::Console
    complete.complete?("puts 1").should be_true
    complete.complete?("def foo").should be_false
    complete.complete?("def foo\n  1\nend").should be_true
    complete.complete?("items.each do |item|\n  puts item\nend").should be_true
    complete.complete?("items.each do |item|\n  puts item").should be_false
    complete.complete?("if true\n  1\nend").should be_true
    complete.complete?("case x\nwhen 1\n  :a\nend").should be_true
    complete.complete?("begin\n  1\nrescue\n  2\nend").should be_true
    complete.complete?("class Post\nend").should be_true
    complete.complete?("x = {").should be_false
    complete.complete?("x = { a: 1 }").should be_true
    complete.complete?("x = foo(").should be_false
    complete.complete?("x = foo(\n  1\n)").should be_true
    complete.complete?("x = [1, 2").should be_false
    complete.complete?("x = [1, 2]").should be_true
    complete.complete?("puts \"def if do { (\"").should be_true
    complete.complete?("# def foo\nputs 1").should be_true
    complete.complete?("puts 1 if x").should be_true
  end

  it "parses meta commands and prompts" do
    console = Saci::CLI::Inspect::Console
    console.parse_meta(":sql on").should eq({"sql", ["on"]})
    console.parse_meta("  :models  ").should eq({"models", [] of String})
    console.parse_meta("puts 1").should be_nil
    console.prompt("development").should eq("saci(dev)> ")
    console.prompt("development", continuation: true).should eq("saci(dev)* ")
    console.prompt("production").should eq("saci(prod)> ")
    console.prompt("test").should eq("saci(test)> ")

    output = IO::Memory.new
    console.run(["--env=test"], IO::Memory.new("def foo\n"), output).should eq(0)
    output.to_s.should contain("saci(test)> ")
    output.to_s.should contain("saci(test)* ")
  end

  it "handles meta commands and persists history in tmp/.saci_console_history" do
    previous_sql = Saci.log_queries
    previous_env_flag = ENV["SACI_LOG_QUERIES"]?
    begin
      with_tmp_app(name: "cli_console_meta") do |dir|
        Dir.cd(dir) do
          Dir.mkdir_p("src/models")
          File.write("src/models/post.cr", "class Post < ApplicationRecord\n  table \"blog_posts\"\nend\n")
          File.write("src/models/user.cr", "class User < ApplicationRecord\nend\n")
          output = IO::Memory.new
          input = IO::Memory.new(":help\n:models\n:env\n:sql off\n:sql\n:clear\n:history\nexit\n")
          Saci::CLI::Inspect::Console.run(["--env=test"], input, output).should eq(0)
          text = output.to_s
          text.should contain(":models")
          text.should contain("Post")
          text.should contain("blog_posts")
          text.should contain("User")
          text.should contain("Environment: test")
          text.should contain("Database adapters:")
          text.should contain("SQL query logging: off")
          text.should contain("Console history:")
          text.should contain(":models")
          text.should contain("saci(test)> ")
          history = File.read("tmp/.saci_console_history")
          history.lines.map(&.chomp).should contain(":help")
          history.lines.map(&.chomp).should contain(":models")
          history.lines.map(&.chomp).should_not contain(":history")
          Saci.log_queries.should be_false
        end
      end
    ensure
      Saci.log_queries = previous_sql
      previous_env_flag ? (ENV["SACI_LOG_QUERIES"] = previous_env_flag) : ENV.delete("SACI_LOG_QUERIES")
    end
  end

  it "shows routes from a loaded router and caps history" do
    previous_router = Saci::Routes.current_router
    router = Saci::Router.new.draw do |r|
      r.get "/console-ping", CliRoutesDumpController, :show
    end
    begin
      Saci::Routes.current_router = router
      output = IO::Memory.new
      Saci::CLI::Inspect::Console.handle_meta(":routes", output)
      output.to_s.should contain("GET")
      output.to_s.should contain("/console-ping")
    ensure
      Saci::Routes.current_router = previous_router
    end

    dir = File.join(SPEC_TMP, "saci-console-history-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(dir)
      path = File.join(dir, "history")
      lines = (1..510).map { |i| "line #{i}" }
      Saci::CLI::Inspect::Console.save_history(path, lines)
      loaded = Saci::CLI::Inspect::Console.load_history(path)
      loaded.size.should eq(500)
      loaded.first.should eq("line 11")
      loaded.last.should eq("line 510")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "saci runner options" do
  it "parses --env, -e env shorthand, eval, stdin and script arguments" do
    runner = Saci::CLI::Inspect::Runner
    parsed = runner.parse(["--env=test", "-e", "puts 1"])
    parsed[:env].should eq("test")
    parsed[:code].should eq("puts 1")
    parsed[:file].should be_nil

    parsed = runner.parse(["-e", "test", "puts 1"])
    parsed[:env].should eq("test")
    parsed[:code].should eq("puts 1")

    parsed = runner.parse(["-e", "File.write(\"x\", \"y\")"])
    parsed[:env].should be_nil
    parsed[:code].should eq("File.write(\"x\", \"y\")")

    parsed = runner.parse(["--env=production", "puts ARGV", "--", "one", "two"])
    parsed[:env].should eq("production")
    parsed[:code].should eq("puts ARGV")
    parsed[:script_args].should eq(["one", "two"])
    parsed[:crystal_flags].should be_empty

    parsed = runner.parse(["-"])
    parsed[:stdin].should be_true

    parsed = runner.parse(["--env=test", "-", "a", "--", "--link-flags=-Lx", "--error-trace"])
    parsed[:stdin].should be_true
    parsed[:script_args].should eq(["a"])
    parsed[:crystal_flags].should eq(["--link-flags=-Lx", "--error-trace"])

    parsed = runner.parse(["script.cr", "a", "b", "--", "-Dfoo", "--release"])
    parsed[:file].should eq("script.cr")
    parsed[:script_args].should eq(["a", "b"])
    parsed[:crystal_flags].should eq(["-Dfoo", "--release"])
  end

  it "keeps rejecting ambiguous eval/file input and applies APP_ENV" do
    runner = Saci::CLI::Inspect::Runner
    expect_raises(Saci::CLI::Error) { runner.parse(["-e", "1", "x.cr"]) }
    expect_raises(Saci::CLI::Error) { runner.parse(["--bogus"]) }
    expect_raises(Saci::CLI::Error) { runner.parse(["--env"]) }

    previous = ENV["APP_ENV"]?
    begin
      seen = nil
      result = runner.with_env("test") do
        seen = ENV["APP_ENV"]?
        42
      end
      result.should eq(42)
      seen.should eq("test")
      if previous
        ENV["APP_ENV"]?.should eq(previous)
      else
        ENV["APP_ENV"]?.should be_nil
      end
    ensure
      previous ? (ENV["APP_ENV"] = previous) : ENV.delete("APP_ENV")
    end
  end

  it "runs stdin code with --env and script arguments in app context" do
    with_tmp_app(name: "cli_runner_stdin_env") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        code = "File.write(\"runner_env_marker.txt\", \"\#{ENV[\"APP_ENV\"]?}:\#{ARGV.join(\",\")}\")"
        Saci::CLI::Inspect::Runner.run(["--env=test", "-", "one", "--", "two"], IO::Memory.new(code)).should eq(0)
        File.read("runner_env_marker.txt").should eq("test:one,two")
      end
    end
  end
end

# Captures generator output via the injectable Generate.output/error IOs
# (no fd juggling — `STDOUT.dup` is a shallow copy and breaks the spec
# runner's stdout, so fds are left alone).
def capture_cli_output(& : ->) : Tuple(String, String)
  out_mem = IO::Memory.new
  err_mem = IO::Memory.new
  Saci::CLI::Generate.output = out_mem
  Saci::CLI::Generate.error = err_mem
  begin
    yield
  ensure
    Saci::CLI::Generate.reset_output!
  end
  {out_mem.to_s, err_mem.to_s}
end

# Prompts read `Generate.input`, which is STDIN outside specs. A prompt
# no spec expected must not block on the real STDIN (a socket or an open
# pipe under some runners never reaches EOF), so every example starts
# with empty input, where a prompt reads EOF and answers "no".
Spec.before_each { Saci::CLI::Generate.input = IO::Memory.new }

def with_generate_input(answer : String, & : ->) : Nil
  Saci::CLI::Generate.input = IO::Memory.new(answer)
  begin
    yield
  ensure
    Saci::CLI::Generate.input = IO::Memory.new
  end
end

describe "saci generate --pretend" do
  it "prints would-be writes with previews and changes nothing on disk" do
    with_tmp_app(name: "cli_pretend") do |dir|
      Dir.cd(dir) do
        manifest_before = File.read("db/migrations.cr")
        out, _ = capture_cli_output do
          Saci::CLI::Generate.run(["model", "Post", "title:string", "--pretend"]).should eq(0)
        end
        out.should contain("create src/models/post.cr")
        out.should contain("class Post < ApplicationRecord")
        out.should contain("create spec/models/post_spec.cr")
        out.should contain("create db/migrate/")
        out.should contain("skip db/migrations.cr (pretend: manifest rebuild skipped)")

        File.exists?("src/models/post.cr").should be_false
        File.exists?("spec/models/post_spec.cr").should be_false
        Dir.glob("db/migrate/*_create_posts.cr").should be_empty
        File.read("db/migrations.cr").should eq(manifest_before)
      end
    end
  end

  it "reports overwrite with a preview and identical for unchanged files" do
    with_tmp_app(name: "cli_pretend_conflict") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["controller", "Posts", "index"])
        before = File.read("src/controllers/posts_controller.cr")

        out, _ = capture_cli_output do
          Saci::CLI::Generate.run(["controller", "Posts", "index", "show", "--pretend"]).should eq(0)
        end
        out.should contain("overwrite src/controllers/posts_controller.cr")
        out.should contain("would replace")
        out.should contain("def show")
        File.read("src/controllers/posts_controller.cr").should eq(before)

        same_out, _ = capture_cli_output do
          Saci::CLI::Generate.run(["controller", "Posts", "index", "--pretend"]).should eq(0)
        end
        same_out.should contain("identical src/controllers/posts_controller.cr")
        same_out.should contain("identical spec/requests/posts_controller_spec.cr")
      end
    end
  end

  it "caps content previews at 40 lines" do
    with_tmp_app(name: "cli_pretend_cap") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        out, _ = capture_cli_output do
          Saci::CLI::Generate.run(["admin", "Post", "title:string", "--pretend"]).should eq(0)
        end
        out.should contain("more lines)")
        File.exists?("src/controllers/admin/posts_controller.cr").should be_false
        File.exists?("src/views/admin/posts/index.ecr").should be_false
      end
    end
  end
end

describe "saci generate conflicts" do
  it "answers y (overwrite) and n (skip) from piped stdin" do
    with_tmp_app(name: "cli_conflict_yn") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["job", "Welcome"])

        File.write("src/jobs/welcome_job.cr", "stale")
        with_generate_input("y\n") do
          Saci::CLI::Generate.run(["job", "Welcome"]).should eq(0)
        end
        File.read("src/jobs/welcome_job.cr").should contain("class WelcomeJob < ApplicationJob")

        File.write("src/jobs/welcome_job.cr", "stale")
        out, _ = capture_cli_output do
          with_generate_input("n\n") do
            Saci::CLI::Generate.run(["job", "Welcome"]).should eq(0)
          end
        end
        File.read("src/jobs/welcome_job.cr").should eq("stale")
        out.should contain("skip src/jobs/welcome_job.cr")
      end
    end
  end

  it "answers a (overwrite all remaining files)" do
    with_tmp_app(name: "cli_conflict_all") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        Saci::CLI::Generate.run(["admin", "Post", "title:string"])
        File.write("src/controllers/admin/posts_controller.cr", "stale1")
        File.write("src/views/admin/posts/index.ecr", "stale2")
        with_generate_input("a\n") do
          Saci::CLI::Generate.run(["admin", "Post", "title:string"]).should eq(0)
        end
        File.read("src/controllers/admin/posts_controller.cr").should contain("module Admin")
        File.read("src/views/admin/posts/index.ecr").should contain("(admin)")
      end
    end
  end

  it "answers q (abort the run)" do
    with_tmp_app(name: "cli_conflict_quit") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["job", "Welcome"])
        File.write("src/jobs/welcome_job.cr", "stale")
        with_generate_input("q\n") do
          expect_raises(Saci::CLI::Error, /borted/) do
            Saci::CLI::Generate.run(["job", "Welcome"])
          end
        end
        File.read("src/jobs/welcome_job.cr").should eq("stale")
      end
    end
  end

  it "skips identical files without prompting" do
    with_tmp_app(name: "cli_conflict_identical") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["mailer", "User"])
        out, _ = capture_cli_output do
          with_generate_input("") do
            Saci::CLI::Generate.run(["mailer", "User"]).should eq(0)
          end
        end
        out.should contain("identical src/mailers/user_mailer.cr")
        out.should contain("identical spec/mailers/user_mailer_spec.cr")
      end
    end
  end

  it "skips with a warning on non-TTY stdin instead of hanging" do
    with_tmp_app(name: "cli_conflict_nontty") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["channel", "Chat"])
        File.write("src/channels/chat_channel.cr", "stale")
        out, err = capture_cli_output do
          with_generate_input("") do
            Saci::CLI::Generate.run(["channel", "Chat"]).should eq(0)
          end
        end
        File.read("src/channels/chat_channel.cr").should eq("stale")
        out.should contain("skip src/channels/chat_channel.cr")
        err.should contain("warning")
      end
    end
  end

  it "--force overwrites without prompting, wherever the flag sits" do
    with_tmp_app(name: "cli_conflict_force") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["channel", "Chat"])
        File.write("src/channels/chat_channel.cr", "stale")
        out, _ = capture_cli_output do
          with_generate_input("") do
            Saci::CLI::Generate.run(["--force", "channel", "Chat"]).should eq(0)
          end
        end
        File.read("src/channels/chat_channel.cr").should contain("class ChatChannel")
        out.should contain("overwrite src/channels/chat_channel.cr")
      end
    end
  end
end

describe "saci new staging environment" do
  it "scaffolds config/environments/staging.cr" do
    with_tmp_app(name: "cli_staging_file") do |dir|
      staging = File.join(dir, "config", "environments", "staging.cr")
      File.exists?(staging).should be_true
      File.read(staging).should eq(Saci::CLI::New.env_staging)
    end
  end

  it "stages production-like values with staging-distinct logging" do
    staging = Saci::CLI::New.env_staging
    staging.should contain("Saci.env == \"staging\"")
    staging.should contain("Saci.log_level = :info")
    staging.should contain("Saci.log_requests = true")
    staging.should contain("Saci.force_ssl = true")
    staging.should contain("Saci.show_detailed_exceptions = false")
    staging.should contain("Saci::Session.encrypt = true")
    staging.should contain("Staging mirrors production")
    staging.should contain("Staging vs production")
  end

  it "uses the framework Saci.staging? and documents secret enforcement" do
    staging = Saci::CLI::New.env_staging
    staging.should_not contain("def self.staging?")
    staging.should_not contain("MissingSecretInProduction")
    staging.should contain("Saci.staging?")
    staging.should contain("Saci::Secrets.secret_key_base")
    staging.should contain("staging just like production")
    staging.should contain("SECRET_KEY_BASE")
  end

  it "requires environments via glob in entrypoint and spec_helper" do
    entry = Saci::CLI::New.entrypoint("blog")
    entry.should contain("require \"../config/environments/*\"")
    entry.should_not contain("environments/development\"")
    entry.should_not contain("environments/production\"")

    helper = Saci::CLI::New.spec_helper("blog")
    helper.should contain("require \"../config/environments/*\"")
  end

  it "boots APP_ENV=staging with staging config applied" do
    with_tmp_app(name: "cli_staging_boot") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        rel = Saci::CLI::Inspect::Runner.relativize(Dir.current, File.join(Saci::CLI::New::SACI_ROOT, "src", "saci"))
        File.write("staging_probe.cr", <<-CRYSTAL)
          require "#{rel}"
          require "./config/environments/staging"
          puts "log_level=\#{Saci.log_level}"
          puts "force_ssl=\#{Saci.force_ssl}"
          puts "detailed=\#{Saci.show_detailed_exceptions?}"
          puts "staging?=\#{Saci.staging?}"
          CRYSTAL
        stdout_io = IO::Memory.new
        status = Process.run("crystal", args: ["run", "staging_probe.cr"],
          output: stdout_io, error: IO::Memory.new, chdir: dir,
          env: {"APP_ENV" => "staging", "SECRET_KEY_BASE" => "0" * 64})
        status.success?.should be_true
        lines = stdout_io.to_s.lines.map(&.strip)
        lines.should contain("log_level=info")
        lines.should contain("force_ssl=true")
        lines.should contain("detailed=false")
        lines.should contain("staging?=true")
      end
    end
  end

  it "leaves Saci.staging? false outside staging" do
    with_tmp_app(name: "cli_staging_pred") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        rel = Saci::CLI::Inspect::Runner.relativize(Dir.current, File.join(Saci::CLI::New::SACI_ROOT, "src", "saci"))
        File.write("staging_pred_probe.cr", <<-CRYSTAL)
          require "#{rel}"
          require "./config/environments/staging"
          puts "staging?=\#{Saci.staging?}"
          puts "log_level=\#{Saci.log_level}"
          CRYSTAL
        stdout_io = IO::Memory.new
        status = Process.run("crystal", args: ["run", "staging_pred_probe.cr"],
          output: stdout_io, error: IO::Memory.new, chdir: dir,
          env: {"APP_ENV" => "development", "SECRET_KEY_BASE" => ""})
        status.success?.should be_true
        lines = stdout_io.to_s.lines.map(&.strip)
        lines.should contain("staging?=false")
        lines.should contain("log_level=info")
      end
    end
  end

  it "refuses APP_ENV=staging without any secret" do
    with_tmp_app(name: "cli_staging_secret") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.delete("config/credentials.yml.enc")
        File.delete("config/master.key")
        rel = Saci::CLI::Inspect::Runner.relativize(Dir.current, File.join(Saci::CLI::New::SACI_ROOT, "src", "saci"))
        File.write("staging_secret_probe.cr", <<-CRYSTAL)
          require "#{rel}"
          require "./config/environments/staging"
          Saci::Secrets.secret_key_base
          puts "booted (unexpected)"
          CRYSTAL
        err = IO::Memory.new
        status = Process.run("crystal", args: ["run", "staging_secret_probe.cr"],
          output: IO::Memory.new, error: err, chdir: dir,
          env: {"APP_ENV" => "staging", "SECRET_KEY_BASE" => ""})
        status.success?.should be_false
        err.to_s.should contain("Refusing to boot in staging")
      end
    end
  end
end

describe "per-database migrations" do
  it "writes --database migrations to db/<name>_migrate/ with their own manifest constant" do
    with_tmp_app(name: "cli_multidb_gen") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        Saci::CLI::Generate.run(["migration", "CreateEvents", "--database=analytics"])
        Saci::CLI::Generate.run(["model", "Metric", "name:string", "--database", "analytics"])
        Saci::CLI::Generate.database.should be_nil

        Dir.glob("db/migrate/*.cr").map { |f| File.basename(f) }.join(" ").should_not contain("create_events")
        Dir.glob("db/analytics_migrate/*_create_events.cr").size.should eq(1)
        Dir.glob("db/analytics_migrate/*_create_metrics.cr").size.should eq(1)
        Dir.glob("db/migrate/*_create_metrics.cr").should be_empty

        manifest = File.read("db/migrations.cr")
        manifest.should contain("require \"./migrate/")
        manifest.should match(/require "\.\/analytics_migrate\/\d+_create_events"/)
        manifest.should contain("SACI_MIGRATIONS           = [AddBioToUsers] of Saci::Record::Migration.class")
        manifest.should contain("SACI_ANALYTICS_MIGRATIONS = [CreateEvents, CreateMetrics] of Saci::Record::Migration.class")
        manifest.should contain("SACI_MIGRATION_SETS = {\"primary\" => SACI_MIGRATIONS, \"analytics\" => SACI_ANALYTICS_MIGRATIONS}")
        Process.run("crystal", ["tool", "format", "--check", "db"]).success?.should be_true

        # `--database=primary` is the default set.
        Saci::CLI::Generate.run(["migration", "AddAgeToUsers", "age:integer", "--database=primary"])
        Dir.glob("db/migrate/*_add_age_to_users.cr").size.should eq(1)

        expect_raises(Saci::CLI::Error, /Bad database name/) do
          Saci::CLI::Generate.run(["migration", "CreateThings", "--database=Bad-Name"])
        end
        expect_raises(Saci::CLI::Error, /needs a name/) do
          Saci::CLI::Generate.run(["migration", "CreateThings", "--database"])
        end
      end
    end
  end

  it "keeps single-database manifests backward compatible" do
    with_tmp_app(name: "cli_multidb_single") do |dir|
      Dir.cd(dir) do
        File.read("db/migrations.cr").should contain("SACI_MIGRATIONS = [] of Saci::Record::Migration.class")
        Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        manifest = File.read("db/migrations.cr")
        manifest.should contain("SACI_MIGRATIONS = [AddBioToUsers] of Saci::Record::Migration.class")
        manifest.should contain("SACI_MIGRATION_SETS = {\"primary\" => SACI_MIGRATIONS}")
        manifest.should_not contain("_migrate/")
      end
    end
  end

  it "rejects the same migration class in two databases and rebuilds after destroy" do
    with_tmp_app(name: "cli_multidb_dupe") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "CreateEvents"])
        expect_raises(Saci::CLI::Error, /uplicate.*CreateEvents/) do
          Saci::CLI::Generate.run(["migration", "CreateEvents", "--database=analytics"])
        end
        Dir.glob("db/migrate/*_create_events.cr").each { |f| File.delete(f) }
        Saci::CLI::Generate.regenerate_manifest!
        File.read("db/migrations.cr").should contain("SACI_ANALYTICS_MIGRATIONS = [CreateEvents]")

        Saci::CLI::Destroy.run(["migration", "CreateEvents"]).should eq(0)
        Dir.exists?("db/analytics_migrate").should be_true
        File.read("db/migrations.cr").should contain("SACI_ANALYTICS_MIGRATIONS = [] of Saci::Record::Migration.class")
      end
    end
  end

  it "parses db:migrate --database without running crystal" do
    Saci::CLI::Db.parse(["--database", "analytics"])[:script_args].should eq(["--database=analytics"])
    parsed = Saci::CLI::Db.parse(["2", "--database=analytics"])
    parsed[:all].should be_false
    parsed[:script_args].should eq(["2", "--database=analytics"])
    expect_raises(Saci::CLI::Error, /needs a name/) { Saci::CLI::Db.parse(["--database"]) }
    expect_raises(Saci::CLI::Error, /Bad database name/) { Saci::CLI::Db.parse(["--database=a-b"]) }
  end

  it "runs each database's own migrations from db/migrate.cr" do
    with_tmp_app(name: "cli_multidb_run") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.delete("config/database.yml") if File.exists?("config/database.yml")
        rel = Saci::CLI::Inspect::Runner.relativize(File.join(dir, "db"), File.join(Saci::CLI::New::SACI_ROOT, "src", "saci"))
        register = "Saci::Record.establish_connection(\"analytics\", \"sqlite3://./db/analytics.db\")"
        runner = File.read("db/migrate.cr").sub("require \"saci\"", "require \"#{rel}\"").lines.map do |line|
          line.starts_with?("# Saci::Record.establish_connection(\"analytics\"") ? register : line
        end.join("\n") + "\n"
        runner.should contain("Saci::Record.establish_connection(\"analytics\", \"sqlite3://./db/analytics.db\")\n")
        File.write("db/migrate.cr", runner)
        Saci::CLI::Generate.run(["migration", "CreatePosts"])
        Saci::CLI::Generate.run(["migration", "CreateEvents", "--database=analytics"])
        [{"CreatePosts", "posts"}, {"CreateEvents", "events"}].each do |(klass, table)|
          path = Dir.glob("db/migrate/*_create_posts.cr", "db/analytics_migrate/*_create_events.cr").find!(&.includes?(table))
          File.write(path, "class #{klass} < Saci::Record::Migration\n  def change\n    create_table :#{table} do |t|\n      t.string :name\n    end\n  end\nend\n")
        end

        env = {"DATABASE_URL" => "sqlite3://./db/primary.db", "APP_ENV" => "development"}
        migrate = ->(args : Array(String)) do
          buf = IO::Memory.new
          status = Saci::CLI::Compile.run_status("db/migrate.cr", args: args, env: env, output: buf)
          status.should_not be_nil
          status.not_nil!.success?.should be_true
          buf.to_s
        end
        tables = ->(file : String) do
          DB.open("sqlite3://./db/#{file}") do |db|
            db.query_all("SELECT name FROM sqlite_master WHERE type = 'table'", as: String)
          end
        end

        out = migrate.call(["up", "--all"])
        out.should contain("Migrated primary: [\"CreatePosts\"]")
        out.should contain("Migrated analytics: [\"CreateEvents\"]")
        tables.call("primary.db").should contain("posts")
        tables.call("primary.db").should_not contain("events")
        tables.call("analytics.db").should contain("events")
        tables.call("analytics.db").should_not contain("posts")

        migrate.call(["down", "--database=analytics"]).should contain("Rolled back analytics: [\"CreateEvents\"]")
        tables.call("analytics.db").should_not contain("events")
        tables.call("primary.db").should contain("posts")
        migrate.call(["up", "--database=analytics"]).should contain("Migrated analytics: [\"CreateEvents\"]")
        migrate.call(["up"]).should contain("Migrated primary: []")
      end
    end
  end

  it "dumps and loads one named database with db:schema --database=NAME" do
    with_tmp_app(name: "cli_multidb_schema") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        DB.open("sqlite3://./db/analytics.db") do |db|
          db.exec("CREATE TABLE events (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
          db.exec("CREATE TABLE schema_migrations (name TEXT PRIMARY KEY)")
        end
        DB.open("sqlite3://./db/primary.db") { |db| db.exec("CREATE TABLE posts (id INTEGER PRIMARY KEY)") }
        rel = Saci::CLI::Inspect::Runner.relativize(File.join(dir, "tmp"), File.join(Saci::CLI::New::SACI_ROOT, "src", "saci"))
        template = Saci::CLI::Schema.named_url_default("cli_multidb_schema", "analytics")
        template.should eq("sqlite3://./db/cli_multidb_schema_analytics_\#{env_name}.db")
        runner = Saci::CLI::Schema.dump_runner_source(template, "analytics").sub("require \"saci\"", "require \"#{rel}\"")
        Dir.mkdir_p("tmp")
        File.write("tmp/named_dump.cr", runner)
        env = {"DATABASE_URL" => "sqlite3://./db/primary.db", "DATABASE_URL_ANALYTICS" => "sqlite3://./db/analytics.db", "APP_ENV" => "development"}
        buf = IO::Memory.new
        status = Saci::CLI::Compile.run_status("tmp/named_dump.cr", env: env, output: buf)
        status.not_nil!.success?.should be_true
        buf.to_s.should contain("Wrote db/analytics_schema.cr (analytics)")
        File.exists?("db/schema.cr").should be_false
        dumped = File.read("db/analytics_schema.cr")
        dumped.should contain("\"events\"")
        dumped.should_not contain("\"posts\"")

        # Loading replays into the named database only (a fresh file here).
        rel_db = Saci::CLI::Inspect::Runner.relativize(File.join(dir, "db"), File.join(Saci::CLI::New::SACI_ROOT, "src", "saci"))
        File.write("db/analytics_schema.cr", dumped.sub("require \"saci\"", "require \"#{rel_db}\""))
        load_env = env.merge({"DATABASE_URL_ANALYTICS" => "sqlite3://./db/analytics_fresh.db"})
        status = Saci::CLI::Compile.run_status("db/analytics_schema.cr", env: load_env, output: IO::Memory.new)
        status.not_nil!.success?.should be_true
        DB.open("sqlite3://./db/analytics_fresh.db") do |db|
          db.query_all("SELECT name FROM sqlite_master WHERE type = 'table'", as: String).should contain("events")
        end
        DB.open("sqlite3://./db/primary.db") do |db|
          db.query_all("SELECT name FROM sqlite_master WHERE type = 'table'", as: String).should_not contain("events")
        end
      end
    end
  end
end
