require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/tasks"
require "../src/saci/ci"
require "../src/saci/db_tasks"
require "../src/saci/cli"
require "./support/framework_lib"
require "./support/spec_tmp"

def with_extras_app(name : String = "cli_extras_app", & : String ->) : Nil
  dir = File.join(SPEC_TMP, "saci-cli-extras-#{name}-#{Random.rand(1_000_000)}")
  begin
    Saci::CLI::New.create(name, dir: dir, skip_shards: true, skip_git: true)
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

def capture_extras_output(& : ->) : Tuple(String, String)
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

def with_extras_input(answer : String, & : ->) : Nil
  Saci::CLI::Generate.input = IO::Memory.new(answer)
  begin
    yield
  ensure
    Saci::CLI::Generate.input = IO::Memory.new
  end
end

def without_database_env(& : ->) : Nil
  previous_url = ENV["DATABASE_URL"]?
  previous_env = ENV["APP_ENV"]?
  ENV.delete("DATABASE_URL")
  ENV.delete("APP_ENV")
  begin
    yield
  ensure
    if previous_url
      ENV["DATABASE_URL"] = previous_url
    else
      ENV.delete("DATABASE_URL")
    end
    if previous_env
      ENV["APP_ENV"] = previous_env
    else
      ENV.delete("APP_ENV")
    end
  end
end

def sqlite_scalar(dir : String, app : String, env : String, sql : String)
  path = File.join(dir, "db", "#{app}_#{env}.db")
  return nil unless File.exists?(path)
  DB.open("sqlite3://#{path}") do |db|
    db.scalar(sql)
  end
end

describe "saci destroy" do
  it "removes model/controller output but keeps unrelated files and shared dirs" do
    with_extras_app(name: "destroy_model") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        File.write("src/models/keep_me.cr", "class KeepMe < ApplicationRecord\nend\n")
        File.write("spec/models/other_spec.cr", "require \"../spec_helper\"\n")

        capture_extras_output do
          Saci::CLI::Destroy.run(["model", "Post"]).should eq(0)
        end

        File.exists?("src/models/post.cr").should be_false
        File.exists?("spec/models/post_spec.cr").should be_false
        Dir.glob("db/migrate/*_create_posts.cr").should be_empty
        File.exists?("src/models/keep_me.cr").should be_true
        File.exists?("spec/models/other_spec.cr").should be_true
        Dir.exists?("src/models").should be_true
        Dir.exists?("spec/models").should be_true
        File.read("db/migrations.cr").should_not contain("CreatePosts")
      end
    end
  end

  it "prompts on modified files, skips on n, and removes with --force" do
    with_extras_app(name: "destroy_prompt") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["job", "Welcome"])
        File.write("src/jobs/welcome_job.cr", "stale")

        out, err = capture_extras_output do
          with_extras_input("n\n") do
            Saci::CLI::Destroy.run(["job", "Welcome"]).should eq(0)
          end
        end
        File.read("src/jobs/welcome_job.cr").should eq("stale")
        out.should contain("skip src/jobs/welcome_job.cr")
        err.should contain("warning")

        capture_extras_output do
          with_extras_input("") do
            Saci::CLI::Destroy.run(["job", "Welcome", "--force"]).should eq(0)
          end
        end
        File.exists?("src/jobs/welcome_job.cr").should be_false
      end
    end
  end

  it "--pretend prints the plan and changes nothing" do
    with_extras_app(name: "destroy_pretend") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        out, _ = capture_extras_output do
          Saci::CLI::Destroy.run(["model", "Post", "--pretend"]).should eq(0)
        end
        out.should contain("remove src/models/post.cr")
        out.should contain("pretend: manifest rebuild skipped")
        File.exists?("src/models/post.cr").should be_true
        Dir.glob("db/migrate/*_create_posts.cr").size.should eq(1)
      end
    end
  end

  it "removes scaffold_controller views and prunes the now-empty view dir" do
    with_extras_app(name: "destroy_scaffold_controller") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        Saci::CLI::Generate.run(["scaffold_controller", "Posts", "title:string"])
        File.exists?("src/views/posts/index.ecr").should be_true

        capture_extras_output do
          Saci::CLI::Destroy.run(["scaffold_controller", "Posts"]).should eq(0)
        end
        File.exists?("src/controllers/posts_controller.cr").should be_false
        File.exists?("src/views/posts/index.ecr").should be_false
        Dir.exists?("src/views/posts").should be_false
        Dir.exists?("src/views").should be_true
        File.read("src/destroy_scaffold_controller.cr").should_not contain(%(resources "posts", PostsController))
      end
    end
  end

  it "removes a scaffold stack" do
    with_extras_app(name: "destroy_scaffold") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["scaffold", "Post", "title:string"])
        File.write("src/models/other.cr", "class Other < ApplicationRecord\nend\n")

        capture_extras_output do
          Saci::CLI::Destroy.run(["scaffold", "Post"]).should eq(0)
        end
        File.exists?("src/models/post.cr").should be_false
        File.exists?("src/controllers/posts_controller.cr").should be_false
        File.exists?("spec/models/post_spec.cr").should be_false
        File.exists?("spec/requests/posts_controller_spec.cr").should be_false
        %w[index show new edit].each do |view|
          File.exists?("src/views/posts/#{view}.ecr").should be_false
        end
        Dir.exists?("src/views/posts").should be_false
        Dir.glob("db/migrate/*_create_posts.cr").should be_empty
        File.exists?("src/models/other.cr").should be_true
        File.read("src/destroy_scaffold.cr").should_not contain(%(resources "posts", PostsController))
      end
    end
  end

  it "keeps resource routes single when generators rerun" do
    with_extras_app(name: "scaffold_routes_once") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["scaffold", "Post", "title:string"]).should eq(0)
        Saci::CLI::Generate.run(["scaffold_controller", "Post"]).should eq(0)
        Saci::CLI::Generate.run(["scaffold_controller", "Post"]).should eq(0)
        entry = File.read("src/scaffold_routes_once.cr")
        entry.scan(/resources "posts"/).size.should eq(1)
        entry.should contain(%(r.resources "posts", PostsController))
        File.read("src/controllers/posts_controller.cr").should contain("def create")
        File.exists?("src/views/posts/edit.ecr").should be_true
      end
    end
  end

  it "removes a resource stack including the route helper" do
    with_extras_app(name: "destroy_resource") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["resource", "Post", "title:string"])
        File.exists?("src/routes/posts_routes.cr").should be_true

        capture_extras_output do
          Saci::CLI::Destroy.run(["resource", "Post"]).should eq(0)
        end
        File.exists?("src/routes/posts_routes.cr").should be_false
        File.exists?("src/controllers/posts_controller.cr").should be_false
        File.exists?("src/models/post.cr").should be_false
        Dir.exists?("src/routes").should be_false
        entry = File.read("src/destroy_resource.cr")
        entry.should_not contain("posts_routes")
        entry.should_not contain("Routes.draw_posts")
      end
    end
  end

  it "removes migrations and rebuilds db/migrations.cr" do
    with_extras_app(name: "destroy_migration") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "AddBioToUsers", "bio:text"])
        Dir.glob("db/migrate/*_add_bio_to_users.cr").size.should eq(1)

        capture_extras_output do
          Saci::CLI::Destroy.run(["migration", "AddBioToUsers"]).should eq(0)
        end
        Dir.glob("db/migrate/*_add_bio_to_users.cr").should be_empty
        File.read("db/migrations.cr").should_not contain("AddBioToUsers")
      end
    end
  end

  it "removes authentication output and restores the stock ApplicationController" do
    with_extras_app(name: "destroy_auth") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["authentication"])
        File.read("src/controllers/application_controller.cr").should contain("include Authentication")

        capture_extras_output do
          Saci::CLI::Destroy.run(["authentication"]).should eq(0)
        end
        File.exists?("src/models/user.cr").should be_false
        File.exists?("src/controllers/sessions_controller.cr").should be_false
        File.exists?("src/controllers/authentication.cr").should be_false
        File.exists?("spec/support/authentication_helper.cr").should be_false
        File.read("spec/spec_helper.cr").should_not contain("authentication_helper")
        File.read("src/controllers/application_controller.cr").should eq(Saci::CLI::New.application_controller + "\n")
        entry = File.read("src/destroy_auth.cr")
        entry.should_not contain(%(get "/login"))
        entry.should_not contain(%(patch "/passwords/:token"))
      end
    end
  end
end

describe "saci generate extras" do
  it "generates tasks under lib/tasks with namespaced subdirectories" do
    with_extras_app(name: "gen_task") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["task", "reports:daily"])
        path = "lib/tasks/reports/daily.cr"
        File.exists?(path).should be_true
        File.read(path).should contain(%(task "reports:daily"))
        File.read(path).should contain("saci task reports:daily")
      end
    end
  end

  it "generates helpers, tests, integration tests and benchmarks" do
    with_extras_app(name: "gen_misc") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["helper", "Posts"])
        File.read("src/helpers/posts_helper.cr").should contain("module PostsHelper")
        File.exists?("spec/helpers/posts_helper_spec.cr").should be_true

        Saci::CLI::Generate.run(["test", "Post"])
        File.read("spec/models/post_test.cr").should contain(%(describe "Post model"))

        Saci::CLI::Generate.run(["integration_test", "Posts"])
        File.read("spec/integration/posts_test.cr").should contain("pending")

        Saci::CLI::Generate.run(["system_test", "Checkout"])
        system_test = File.read("spec/system/checkout_test.cr")
        system_test.should contain("SystemTest.available?")
        system_test.should contain("pending!")
        capture_extras_output do
          Saci::CLI::Destroy.run(["system_test", "Checkout"]).should eq(0)
        end
        File.exists?("spec/system/checkout_test.cr").should be_false

        Saci::CLI::Generate.run(["benchmark", "Post#import"])
        File.read("benchmarks/post_import_benchmark.cr").should contain("Benchmark.ips")

        Saci::CLI::Generate.run(["application_record"]).should eq(0)
        File.read("src/models/application_record.cr").should contain("ApplicationRecord < Saci::Record::Base")
      end
    end
  end

  it "generates a resource stack with a route helper" do
    with_extras_app(name: "gen_resource") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["resource", "Post", "title:string"])
        File.read("src/models/post.cr").should contain("class Post < ApplicationRecord")
        File.read("src/controllers/posts_controller.cr").should contain("class PostsController")
        File.read("src/controllers/posts_controller.cr").should contain("render json:")
        File.read("src/routes/posts_routes.cr").should contain("def self.draw_posts(r : Router)")
        File.read("src/routes/posts_routes.cr").should contain(%(r.resources "posts", PostsController, only: [:index, :show, :create, :update, :destroy]))
        Dir.glob("db/migrate/*_create_posts.cr").size.should eq(1)
      end
    end
  end

  it "generates scaffold_controller views for an existing model" do
    with_extras_app(name: "gen_scaffold_controller") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string", "published:boolean"])
        Saci::CLI::Generate.run(["scaffold_controller", "Posts"])

        controller = File.read("src/controllers/posts_controller.cr")
        controller.should contain("class PostsController")
        controller.should contain("render_template :index")
        controller.should contain("render_template :new, status: 422")
        File.read("src/views/posts/index.ecr").should contain("@posts.each")
        File.read("src/views/posts/show.ecr").should contain("h(@post.title.to_s)")
        File.read("src/views/posts/new.ecr").should contain("form_with")
        File.read("src/views/posts/edit.ecr").should contain("method: \"patch\"")
      end
    end
  end

  it "requires the model to exist for admin and scaffold_controller" do
    with_extras_app(name: "gen_missing_model") do |dir|
      Dir.cd(dir) do
        expect_raises(Saci::CLI::Error, /Model Post not found/) do
          Saci::CLI::Generate.run(["admin", "Post", "title:string"])
        end
        expect_raises(Saci::CLI::Error, /Model Post not found/) do
          Saci::CLI::Generate.run(["scaffold_controller", "Post"])
        end
        File.exists?("src/controllers/admin/posts_controller.cr").should be_false
        File.exists?("src/controllers/posts_controller.cr").should be_false

        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        Saci::CLI::Generate.run(["admin", "Posts", "title:string"]).should eq(0)
        File.exists?("src/controllers/admin/posts_controller.cr").should be_true
      end
    end
  end

  it "honors --no-spec / --no-migration / --no-views flags" do
    with_extras_app(name: "gen_flags") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["channel", "Chat", "--no-spec"])
        File.exists?("src/channels/chat_channel.cr").should be_true
        File.exists?("spec/channels/chat_channel_spec.cr").should be_false

        Saci::CLI::Generate.run(["model", "Draft", "title:string", "--no-spec", "--no-migration"])
        File.exists?("src/models/draft.cr").should be_true
        File.exists?("spec/models/draft_spec.cr").should be_false
        Dir.glob("db/migrate/*_create_drafts.cr").should be_empty

        Saci::CLI::Generate.run(["model", "Note", "title:string"])
        Saci::CLI::Generate.run(["scaffold_controller", "Notes", "title:string", "--no-views"])
        File.exists?("src/controllers/notes_controller.cr").should be_true
        Dir.exists?("src/views/notes").should be_false
      end
    end
  end

  it "generates a self-contained authentication stack" do
    with_extras_app(name: "gen_auth") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["authentication"])
        File.read("src/models/user.cr").should contain("has_secure_password")
        File.read("src/controllers/authentication.cr").should contain("memoize_current_user User")
        File.read("src/controllers/sessions_controller.cr").should contain("allow_unauthenticated_access")
        File.read("src/controllers/sessions_controller.cr").should contain("authenticate_by")
        File.read("src/controllers/passwords_controller.cr").should contain("signed_id(purpose: \"password_reset\"")
        File.read("src/mailers/password_mailer.cr").should contain("class PasswordMailer")
        File.exists?("src/views/sessions/new.ecr").should be_true
        File.exists?("src/views/passwords/edit.ecr").should be_true
        File.read("src/controllers/application_controller.cr").should contain("include Authentication")
        File.read("src/controllers/application_controller.cr").should contain("require \"./authentication\"")
        Dir.glob("db/migrate/*_create_users.cr").size.should eq(1)
        migration = File.read(Dir.glob("db/migrate/*_create_users.cr").first)
        migration.should contain("t.string :password_digest, null: false")
        migration.should contain("add_index :users, :email, unique: true")

        File.read("spec/support/authentication_helper.cr").should contain("def sign_in(app : TestSession, user : User = create_spec_user)")
        helper = File.read("spec/spec_helper.cr")
        helper.should contain(%(require "../db/migrations"\nrequire "./support/authentication_helper"\n))
        Saci::CLI::Generate.require_auth_helper!
        File.read("spec/spec_helper.cr").scan("authentication_helper").size.should eq(1)
      end
    end
  end

  it "generates and destroys a named authentication scope next to the default one" do
    with_extras_app(name: "gen_auth_scope") do |dir|
      Dir.cd(dir) do
        capture_extras_output do
          Saci::CLI::Generate.run(["authentication"]).should eq(0)
          Saci::CLI::Generate.run(["authentication", "--scope=staff"]).should eq(0)
        end
        File.read("src/models/staff.cr").should contain("class Staff < ApplicationRecord")
        Dir.glob("db/migrate/*_create_staffs.cr").size.should eq(1)
        auth = File.read("src/controllers/staff_authentication.cr")
        auth.should contain("module StaffAuthentication")
        auth.should contain("require_login :staff")
        auth.should contain("memoize_current_user Staff, scope: :staff")
        auth.should contain("private def find_current_staff(id : Int64) : Staff?")
        sessions = File.read("src/controllers/staff_sessions_controller.cr")
        sessions.should contain(%(require "./staff_authentication"))
        sessions.should contain("class StaffSessionsController < ApplicationController")
        sessions.should contain("include StaffAuthentication")
        sessions.should contain("require_no_login :staff, only: [:new]")
        sessions.should contain("login(user, :staff)")
        sessions.should contain("redirect_to after_authentication_url(:staff)")
        sessions.should contain("logout(:staff)")
        File.read("src/controllers/sessions_controller.cr").should contain("redirect_to after_authentication_url\n")
        File.read("src/controllers/staff_passwords_controller.cr").should contain(%("/staff/passwords/\#{token}/edit"))
        File.read("src/mailers/staff_password_mailer.cr").should contain("class StaffPasswordMailer")
        File.read("src/views/staff_sessions/new.ecr").should contain(%(form_with("/staff/login")))
        File.read("src/views/staff_passwords/edit.ecr").should contain("form_with(\"/staff/passwords/")
        File.read("spec/support/staff_authentication_helper.cr").should contain("app.sign_in_as(record, scope: :staff)")
        File.read("spec/spec_helper.cr").should contain(%(require "./support/staff_authentication_helper"))
        File.read("src/controllers/application_controller.cr").should_not contain("StaffAuthentication")
        entry = File.read("src/gen_auth_scope.cr")
        entry.should contain(%(r.get "/staff/login", StaffSessionsController, :new))
        entry.should contain(%(r.patch "/staff/passwords/:token", StaffPasswordsController, :update))
        entry.should contain(%(r.get "/login", SessionsController, :new))

        capture_extras_output do
          Saci::CLI::Destroy.run(["authentication", "--scope=staff"]).should eq(0)
        end
        File.exists?("src/controllers/staff_authentication.cr").should be_false
        File.exists?("src/controllers/staff_sessions_controller.cr").should be_false
        File.exists?("src/models/staff.cr").should be_false
        File.exists?("spec/support/staff_authentication_helper.cr").should be_false
        File.read("spec/spec_helper.cr").should_not contain("staff_authentication_helper")
        File.read("spec/spec_helper.cr").should contain(%(require "./support/authentication_helper"))
        File.read("src/gen_auth_scope.cr").should_not contain("/staff/login")
        File.exists?("src/controllers/sessions_controller.cr").should be_true
        File.read("src/controllers/application_controller.cr").should contain("include Authentication")

        expect_raises(Saci::CLI::Error, /--scope/) do
          Saci::CLI::Generate.run(["authentication", "--scope=Bad-Name"])
        end
      end
    end
  end

  it "signs the spec user in from request specs generated after authentication" do
    with_extras_app(name: "gen_auth_specs") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["authentication"])
        Saci::CLI::Generate.run(["controller", "Pages", "index", "about"])
        spec = File.read("spec/requests/pages_controller_spec.cr")
        spec.scan(/^ +TestSession\.serve\(router\) do \|app\|\n +sign_in\(app\)\n/m).size.should eq(2)
        File.read("spec/requests/sessions_controller_spec.cr").should_not contain("sign_in(app)")

        capture_extras_output do
          Saci::CLI::Destroy.run(["controller", "Pages", "index", "about"]).should eq(0)
        end
        File.exists?("spec/requests/pages_controller_spec.cr").should be_false
        File.read("src/gen_auth_specs.cr").should_not contain("PagesController")
      end
    end
  end

  it "inserts controller routes and keeps reruns idempotent" do
    with_extras_app(name: "gen_routes_controller") do |dir|
      Dir.cd(dir) do
        capture_extras_output do
          Saci::CLI::Generate.run(["controller", "Pages", "index", "about"]).should eq(0)
        end
        entry = File.read("src/gen_routes_controller.cr")
        entry.should contain(%(  r.get "/pages", PagesController, :index))
        entry.should contain(%(  r.get "/pages/about", PagesController, :about))

        capture_extras_output do
          Saci::CLI::Generate.run(["controller", "Pages", "index", "about"]).should eq(0)
        end
        File.read("src/gen_routes_controller.cr").scan(%(r.get "/pages", PagesController, :index)).size.should eq(1)
      end
    end
  end

  it "inserts scaffold, scaffold_controller, admin, resource and authentication routes" do
    with_extras_app(name: "gen_routes_many") do |dir|
      Dir.cd(dir) do
        capture_extras_output do
          Saci::CLI::Generate.run(["scaffold", "Post", "title:string"]).should eq(0)
          Saci::CLI::Generate.run(["model", "Invoice", "number:string"]).should eq(0)
          Saci::CLI::Generate.run(["scaffold_controller", "Invoices"]).should eq(0)
          Saci::CLI::Generate.run(["model", "Order", "total:integer"]).should eq(0)
          Saci::CLI::Generate.run(["admin", "Order", "total:integer"]).should eq(0)
          Saci::CLI::Generate.run(["resource", "Comment", "body:text"]).should eq(0)
          Saci::CLI::Generate.run(["authentication"]).should eq(0)
        end
        entry = File.read("src/gen_routes_many.cr")
        entry.scan(%(r.resources "posts", PostsController)).size.should eq(1)
        entry.should contain(%(r.resources "posts", PostsController))
        entry.should_not contain(%(only: [:index, :show, :create, :update, :destroy]))
        entry.should_not contain(%(r.get "/posts", PostsController))
        entry.should contain(%(r.resources "invoices", InvoicesController))
        entry.should contain(%(r.namespace("/admin") do |a|))
        entry.should contain(%(a.resources "orders", Admin::OrdersController, only: [:index, :show, :edit, :update, :destroy]))
        entry.should contain(%(require "./routes/comments_routes"))
        entry.should contain("Routes.draw_comments(r)")
        entry.should contain(%(r.get "/login", SessionsController, :new))
        entry.should contain(%(r.patch "/passwords/:token", PasswordsController, :update))
      end
    end
  end

  it "honors --no-route and --pretend" do
    with_extras_app(name: "gen_routes_flags") do |dir|
      Dir.cd(dir) do
        capture_extras_output do
          Saci::CLI::Generate.run(["controller", "Drafts", "index", "--no-route"]).should eq(0)
        end
        entry = File.read("src/gen_routes_flags.cr")
        entry.should_not contain("DraftsController")

        before = File.read("src/gen_routes_flags.cr")
        out, _ = capture_extras_output do
          Saci::CLI::Generate.run(["controller", "Reports", "index", "--pretend"]).should eq(0)
        end
        out.should contain("would update")
        File.read("src/gen_routes_flags.cr").should eq(before)
      end
    end
  end

  it "falls back to the hint when the app has no draw block" do
    with_extras_app(name: "gen_routes_fallback") do |dir|
      Dir.cd(dir) do
        entry_path = "src/gen_routes_fallback.cr"
        File.write(entry_path, %(require "saci"\n\nputs "no router"\n))
        out, _ = capture_extras_output do
          Saci::CLI::Generate.run(["controller", "Pages", "index"]).should eq(0)
        end
        out.should contain("Add routes to your router")
        File.read(entry_path).should_not contain("PagesController")
      end
    end
  end

  it "prefers src/routes.cr for route insertion" do
    with_extras_app(name: "gen_routes_file") do |dir|
      Dir.cd(dir) do
        File.write("src/routes.cr", <<-CRYSTAL)
        Saci::Routes.define AppRoutes do |r|
          r.get "/up", HealthController, :show
        end
        CRYSTAL
        capture_extras_output do
          Saci::CLI::Generate.run(["controller", "Pages", "index"]).should eq(0)
        end
        File.read("src/routes.cr").should contain(%(r.get "/pages", PagesController, :index))
        File.read("src/gen_routes_file.cr").should_not contain("PagesController")
      end
    end
  end
end

describe "saci task" do
  it "registers and runs tasks through the DSL" do
    Saci::Task.reset!
    marker = File.join(SPEC_TMP, "saci-task-dsl-#{Random.rand(1_000_000)}.txt")
    begin
      Saci::Task.define("spec:demo") { File.write(marker, "ran") }
      Saci::Task.names.should contain("spec:demo")
      Saci::Task.run("spec:demo")
      File.read(marker).should eq("ran")

      expect_raises(Saci::Task::NotFound, /nope/) { Saci::Task.run("nope") }
    ensure
      Saci::Task.reset!
      File.delete(marker) if File.exists?(marker)
    end
  end

  it "lists task files statically and runs one end-to-end in app context" do
    with_extras_app(name: "task_run") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        Dir.mkdir_p("lib/tasks")
        File.write("lib/tasks/marker.cr", <<-CRYSTAL)
          task "spec:marker", "Write a marker" do
            File.write("task_marker.txt", "ran")
          end
          CRYSTAL

        entries = Saci::CLI::TaskCommand.scan
        entries.map(&.name).should contain("spec:marker")
        entries.first.description.should eq("Write a marker")

        Saci::CLI.run(["task:list"]).should eq(0)
        Saci::CLI.run(["task", "spec:marker"]).should eq(0)
        File.read("task_marker.txt").should eq("ran")

        Saci::CLI::Inspect::Runner.wrapper_source(code_body: "1").should contain("../lib/tasks/**")
      end
    end
  end

  it "lists and runs tasks in subdirectories of lib/tasks" do
    with_extras_app(name: "task_nested") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        Dir.mkdir_p("lib/tasks/reports")
        File.write("lib/tasks/reports/daily.cr", <<-CRYSTAL)
          task "reports:daily", "Daily report" do
            File.write("nested_task.txt", "ran")
          end
          CRYSTAL

        entries = Saci::CLI::TaskCommand.scan
        entry = entries.find { |e| e.name == "reports:daily" }
        entry.should_not be_nil
        entry.not_nil!.description.should eq("Daily report")
        entry.not_nil!.path.should eq("lib/tasks/reports/daily.cr")
        Saci::CLI::TaskCommand.runner_source("reports:daily").should contain(%(require "../lib/tasks/**"\n))
        Saci::CLI::Inspect::Runner.wrapper_source(code_body: "1").should contain(%(require "../lib/tasks/**"\n))
        Saci::CLI.run(["task", "reports:daily"]).should eq(0)
        File.read("nested_task.txt").should eq("ran")
      end
    end
  end

  it "errors clearly when no task files exist" do
    with_extras_app(name: "task_missing") do |dir|
      Dir.cd(dir) do
        expect_raises(Saci::CLI::Error, /No task files/) do
          Saci::CLI::TaskCommand.run(["nope"])
        end
        Saci::CLI::TaskCommand.run(["list"]).should eq(0)
      end
    end
  end
end

describe "saci db:* surface" do
  it "prepares, reports status/version, loads fixtures, dumps the schema cache and resets" do
    with_extras_app(name: "db_surface") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        File.write("db/seed.cr", <<-CRYSTAL)
          File.open("seed_runs.txt", "a") { |f| f.puts "seed" }
          CRYSTAL

        without_database_env do
          Saci::CLI.run(["db:prepare"]).should eq(0)
          File.exists?("db/db_surface_development.db").should be_true
          sqlite_scalar(dir, "db_surface", "development", "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'posts'").should eq(1)
          File.exists?("seed_runs.txt").should be_true
          File.read("seed_runs.txt").lines.size.should eq(1)

          Saci::CLI.run(["db:version"]).should eq(0)
          Saci::CLI.run(["db:migrate:status"]).should eq(0)
          Saci::CLI.run(["db:schema:cache:dump"]).should eq(0)
          File.read("db/schema_cache.yml").should contain("posts")
          File.read("db/schema_cache.yml").should contain("title")

          Dir.mkdir_p("spec/fixtures")
          File.write("spec/fixtures/posts.yml", <<-YAML)
            one:
              title: Hello
            YAML
          Saci::CLI.run(["db:fixtures:load"]).should eq(0)
          sqlite_scalar(dir, "db_surface", "development", "SELECT COUNT(*) FROM posts").should eq(1)

          Saci::CLI.run(["db:drop", "--pretend"]).should eq(0)
          File.exists?("db/db_surface_development.db").should be_true

          Saci::CLI.run(["db:reset"]).should eq(0)
          File.exists?("db/db_surface_development.db").should be_true
          sqlite_scalar(dir, "db_surface", "development", "SELECT COUNT(*) FROM posts").should eq(0)
          File.read("seed_runs.txt").lines.size.should eq(2)

          Saci::CLI.run(["db:drop"]).should eq(0)
          File.exists?("db/db_surface_development.db").should be_false
        end
      end
    end
  end

  it "reports version/status without creating a missing database" do
    with_extras_app(name: "db_missing") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["model", "Post", "title:string"])
        without_database_env do
          File.exists?("db/db_missing_development.db").should be_false
          Saci::CLI.run(["db:version"]).should eq(0)
          Saci::CLI.run(["db:migrate:status"]).should eq(0)
          File.exists?("db/db_missing_development.db").should be_false
        end
      end
    end
  end

  it "reads each database's own migrations in db:version / db:migrate:status (--database=NAME)" do
    with_extras_app(name: "db_perdb_status") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Generate.run(["migration", "CreatePosts"])
        Saci::CLI::Generate.run(["migration", "CreateEvents", "--database=analytics"])
        Saci::CLI::Generate.run(["migration", "CreateMetrics", "--database=analytics"])
        posts_version = File.basename(Dir.glob("db/migrate/*_create_posts.cr").first).split("_").first
        events_version = File.basename(Dir.glob("db/analytics_migrate/*_create_events.cr").first).split("_").first
        mark_applied = ->(path : String, names : Array(String)) do
          DB.open("sqlite3://#{path}") do |db|
            db.exec("CREATE TABLE schema_migrations (name TEXT PRIMARY KEY)")
            names.each { |n| db.exec("INSERT INTO schema_migrations (name) VALUES (?)", n) }
          end
        end
        mark_applied.call("./db/db_perdb_status_development.db", ["CreatePosts"])
        mark_applied.call("./db/analytics.db", ["CreateEvents"])
        run = ->(action : String, args : Array(String)) do
          io = IO::Memory.new
          code = action == "version" ? Saci::CLI::Db.version(args, io) : Saci::CLI::Db.migrate_status(args, io)
          code.should eq(0)
          io.to_s
        end

        without_database_env do
          begin
            ENV["DATABASE_URL_ANALYTICS"] = "sqlite3://./db/analytics.db"

            # Without flags: primary only, read against db/migrate/ (like db:migrate).
            report = run.call("status", [] of String)
            report.should match(/up\s+#{posts_version}\s+CreatePosts/)
            report.should_not contain("CreateEvents")
            report.should_not contain("database:")
            run.call("version", [] of String).should eq("Current version: #{posts_version}\n")

            # --database=NAME: that database alone, against db/analytics_migrate/.
            report = run.call("status", ["--database=analytics"])
            report.should contain("database: analytics")
            report.should match(/up\s+#{events_version}\s+CreateEvents/)
            report.should match(/down\s+\d+\s+CreateMetrics/)
            report.should_not contain("CreatePosts")
            run.call("status", ["--database", "analytics"]).should eq(report)
            run.call("version", ["--database=analytics"]).should eq("[analytics] Current version: #{events_version}\n")
            run.call("version", ["--database=primary"]).should eq("Current version: #{posts_version}\n")

            # --all: every database, each with its own list.
            report = run.call("status", ["--all"])
            primary_part, analytics_part = report.split("database: analytics")
            primary_part.should contain("database: primary")
            primary_part.should contain("CreatePosts")
            primary_part.should_not contain("CreateEvents")
            analytics_part.should contain("CreateEvents")
            analytics_part.should_not contain("CreatePosts")
            version_all = run.call("version", ["--all"])
            version_all.should contain("[primary] Current version: #{posts_version}")
            version_all.should contain("[analytics] Current version: #{events_version}")
          ensure
            ENV.delete("DATABASE_URL_ANALYTICS")
          end

          # Without DATABASE_URL_<NAME>: the db/<app>_<name>_<env>.db
          # convention, reported missing without being created.
          report = run.call("status", ["--database=reports"])
          report.should contain("No migrations found in db/reports_migrate/.")
          report.should contain("(database does not exist)")
          File.exists?("db/db_perdb_status_reports_development.db").should be_false
        end

        expect_raises(Saci::CLI::Error, /either --all or --database/) do
          Saci::CLI::Db.parse_action_args(["--all", "--database=analytics"])
        end
        expect_raises(Saci::CLI::Error, /Bad database name/) do
          Saci::CLI::Db.parse_action_args(["--database=Bad-Name"])
        end
        expect_raises(Saci::CLI::Error, /needs a name/) do
          Saci::CLI::Db.parse_action_args(["--database"])
        end
        expect_raises(Saci::CLI::Error, /not supported by db:prepare/) do
          Saci::CLI::Db.run_action("prepare", ["--database=analytics"])
        end
      end
    end
  end

  it "passes --database to the PostgreSQL/MySQL status/version runner" do
    opts = Saci::CLI::Db.parse_action_args(["--database=analytics"])
    opts[:database].should eq("analytics")
    src = Saci::CLI::Db.external_source("status", "app", "postgres", opts)
    src.should contain("ARGV.find(&.starts_with?(\"--database=\"))")
    src.should contain("Saci::DBTasks.target_names(all, database)")
    src.should contain("Saci::DBTasks.migration_entries_for(db_name)")
    src.should contain("postgres://localhost/app_\#{database}_\#{env_name}")
    Saci::CLI::Db.external_source("version", "app", "postgres", opts).should contain("print_version")
  end

  it "maps databases to their migration directories and targets" do
    Saci::DBTasks.migrations_dir("primary").should eq("db/migrate")
    Saci::DBTasks.migrations_dir(nil).should eq("db/migrate")
    Saci::DBTasks.migrations_dir("analytics").should eq("db/analytics_migrate")
    Saci::CLI::Generate.migrations_dir("analytics").should eq("db/analytics_migrate")
    Saci::DBTasks.target_names(false, "analytics").should eq(["analytics"])
    Saci::DBTasks.target_names(false).should_not contain("analytics")
  end

  it "resolves test database URLs and refuses production drops" do
    with_extras_app(name: "db_urls") do |dir|
      Dir.cd(dir) do
        without_database_env do
          test_url = Saci::CLI::Db.url_for("db_urls", "sqlite", "test", test: true)
          test_url.should contain("db_urls_test.db")
          targets = Saci::CLI::Db.targets(true, "db_urls", "sqlite", "development")
          targets.map(&.name).should eq(["primary"])

          begin
            ENV["APP_ENV"] = "production"
            Saci::CLI.run(["db:drop"]).should eq(1)
            File.exists?("db/db_urls_production.db").should be_false
          ensure
            ENV.delete("APP_ENV")
          end
        end
      end
    end
  end

  it "resolves URLs from config/database.yml in-process and in generated runners" do
    with_extras_app(name: "db_yml") do |dir|
      Dir.cd(dir) do
        File.write("config/database.yml", "development:\n  adapter: sqlite3\n  database: ./db/other.db\n")
        without_database_env do
          Saci::CLI::Db.url_for("db_yml", "sqlite", "development").should eq("sqlite3://./db/other.db")
        end
        line = "db_url = Saci::ConfigFile.database_url(env_name) || ENV.fetch(\"DATABASE_URL\""
        Saci::CLI::Inspect::Runner.wrapper_source(code_body: "1").should contain("Saci::Record.connect_app(env_name, ")
        Saci::CLI::TaskCommand.runner_source("x").should contain("Saci::Record.connect_app(env_name, ")
        opts = Saci::CLI::Db.parse_action_args([] of String)
        Saci::CLI::Db.external_source("version", "db_yml", "sqlite", opts).should contain(line)
        Saci::CLI::Db.create_drop_source("create", "postgres", "db_yml").should contain("Saci::ConfigFile.database_url(env_name) || ENV.fetch(\"DATABASE_URL\"")
        Saci::CLI::Schema.dump_runner_source("sqlite3://./db/x.db").should contain(line)
      end
    end
  end

  it "runs tasks against the config/database.yml database" do
    with_extras_app(name: "db_yml_task") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.write("config/database.yml", "development:\n  adapter: sqlite3\n  database: ./db/other.db\n")
        DB.open("sqlite3://./db/other.db") { |db| db.exec("CREATE TABLE markers (id INTEGER PRIMARY KEY)") }
        Dir.mkdir_p("lib/tasks")
        File.write("lib/tasks/count.cr", <<-CRYSTAL)
          task "spec:count", "Count markers" do
            count = Saci::Record.database("primary").scalar("SELECT COUNT(*) FROM markers")
            File.write("task_marker.txt", count.to_s)
          end
          CRYSTAL
        without_database_env do
          Saci::CLI.run(["task", "spec:count"]).should eq(0)
        end
        File.read("task_marker.txt").should eq("0")
        File.exists?("db/db_yml_task_development.db").should be_false
      end
    end
  end

  it "runs db:seed without opening the default database when the seed connects itself" do
    with_extras_app(name: "seed_own_db") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.write("db/seed.cr", <<-CRYSTAL)
          Saci::Record.connect("sqlite3://./db/app_development.sqlite3")
          Saci::Record.connection.exec("CREATE TABLE seeded (id INTEGER)")
          CRYSTAL
        without_database_env do
          Saci::CLI.run(["db:seed"]).should eq(0)
        end
        File.exists?("db/app_development.sqlite3").should be_true
        File.exists?("db/seed_own_db_development.db").should be_false
      end
    end
  end

  it "runs runner code against the databases of a connect_with initializer" do
    with_extras_app(name: "runner_connector") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        Dir.mkdir_p("config/initializers")
        File.write("config/initializers/databases.cr", <<-CRYSTAL)
          Saci::Record.connect_with do |env|
            Saci::Record.connect("sqlite3://./db/app_\#{env}.sqlite3")
            Saci::Record.establish_connection("jobs", "sqlite3://./db/jobs_\#{env}.sqlite3")
          end
          CRYSTAL
        code = "File.write(\"runner_marker.txt\", Saci::Record.configuration_names.sort.join(\",\"))"
        without_database_env do
          Saci::CLI::Inspect::Runner.run_code(code).should eq(0)
        end
        File.read("runner_marker.txt").should eq("jobs,primary")
        File.exists?("db/app_development.sqlite3").should be_true
        File.exists?("db/runner_connector_development.db").should be_false
      end
    end
  end

  it "connects every app-context runner through Saci::Record.connect_app" do
    with_extras_app(name: "connect_app_sources") do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("config/initializers")
        File.write("config/initializers/databases.cr", "X = 1\n")
        line = "Saci::Record.connect_app(env_name, \"sqlite3://./db/connect_app_sources_\#{env_name}.db\")"
        sources = {
          "runner"           => Saci::CLI::Inspect::Runner.wrapper_source(code_body: "1"),
          "task"             => Saci::CLI::TaskCommand.runner_source("x"),
          "db:seed:replant"  => Saci::CLI::Db.seed_replant_source("db/seed.cr", "sqlite"),
          "initializers run" => Saci::CLI::Info.initializers_run_source(["config/initializers/databases.cr"]),
        }
        sources.each do |label, src|
          fail "#{label} does not connect through connect_app" unless src.includes?(line)
          src.should_not contain("Saci::Record.connect(db_url)")
          src.should_not contain("FileUtils.mkdir_p(\"db\")")
        end
        sources["task"].should contain("require \"../config/initializers/*\"")
        replant = sources["db:seed:replant"]
        replant.index("../config/initializers/*").not_nil!.should be < replant.index("clean_databases!").not_nil!
      end
    end
  end
end

describe "saci credentials:fetch" do
  it "prints, writes and fails on missing keys" do
    with_extras_app(name: "credentials_fetch") do |dir|
      Dir.cd(dir) do
        secret = Saci::Credentials.dig("secret_key_base")
        secret.should_not be_nil

        Saci::CLI.run(["credentials:fetch", "secret_key_base"]).should eq(0)
        Saci::CLI.run(["credentials:fetch", "missing_key"]).should eq(1)

        data = YAML.parse("aws:\n  key: AKIAEXAMPLE\n").as_h.transform_keys(&.to_s)
        Saci::Credentials.write(data)
        Saci::CLI.run(["credentials:fetch", "aws.key", "--to", "tmp_token.txt"]).should eq(0)
        File.read("tmp_token.txt").should eq("AKIAEXAMPLE")
        Saci::CLI.run(["credentials:fetch", "aws.missing"]).should eq(1)
      end
    end
  end
end

describe "saci routes --expanded/--grep" do
  it "filters rows case-insensitively and rejects bad patterns" do
    with_extras_app(name: "routes_grep") do |dir|
      Dir.cd(dir) do
        File.write("src/routes.cr", <<-CRYSTAL)
          router = Saci::Router.new.draw do |r|
            r.resources "posts", PostsController
            r.get "/about", HomeController, :index
          end
          CRYSTAL
        rows = Saci::CLI::Inspect::Routes.parse(File.read("src/routes.cr"))
        Saci::CLI::Inspect::Routes.filter(rows, "POSTS").size.should eq(8)
        Saci::CLI::Inspect::Routes.filter(rows, "about").size.should eq(1)

        Saci::CLI.run(["routes", "--grep", "about"]).should eq(0)
        Saci::CLI.run(["routes", "--expanded"]).should eq(0)
        expect_raises(Saci::CLI::Error, /Invalid --grep/) do
          Saci::CLI::Inspect::Routes.filter(rows, "[")
        end
      end
    end
  end
end

describe "saci ci" do
  it "runs steps with timing, fails loudly and reports a summary" do
    Saci::CI.reset!
    marker = File.join(SPEC_TMP, "saci-ci-dsl-#{Random.rand(1_000_000)}.txt")
    begin
      Saci::CI.step("write") { File.write(marker, "ok") }
      Saci::CI.run("true-command", "true")
      output = IO::Memory.new
      Saci::CI.run_all(output).should eq(0)
      File.read(marker).should eq("ok")
      output.to_s.should contain("== write ==")
      output.to_s.should contain("PASS")
      output.to_s.should contain("2 steps, 0 failures")

      Saci::CI.reset!
      Saci::CI.step("boom") { Saci::CI.fail!("nope") }
      output = IO::Memory.new
      Saci::CI.run_all(output).should eq(1)
      output.to_s.should contain("FAIL")
      output.to_s.should contain("1 step, 1 failure")
      output.to_s.should contain("failed: boom")
    ensure
      Saci::CI.reset!
      File.delete(marker) if File.exists?(marker)
    end
  end

  it "executes config/ci.cr end-to-end" do
    with_extras_app(name: "ci_run") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        File.write("config/ci.cr", <<-CRYSTAL)
          Saci::CI.step "Marker" do
            File.write("ci_marker.txt", "ok")
          end

          Saci::CI.run "Shell", "true"
          CRYSTAL
        Saci::CLI::CICommand.locate.should eq("config/ci.cr")
        Saci::CLI.run(["ci"]).should eq(0)
        File.read("ci_marker.txt").should eq("ok")
      end
    end
  end

  it "prints a template and exits 1 without config/ci.cr" do
    with_extras_app(name: "ci_missing") do |dir|
      Dir.cd(dir) do
        # `saci new` now generates config/ci.cr; this example covers the
        # missing-file path.
        File.delete("config/ci.cr") if File.exists?("config/ci.cr")
        Saci::CLI::CICommand.locate.should be_nil
        Saci::CLI.run(["ci"]).should eq(1)
        Saci::CLI::CICommand.template.should contain("Saci::CI.step")
      end
    end
  end
end

describe "saci app:update" do
  it "creates missing files and keeps customized ones unless --force" do
    with_extras_app(name: "app_update") do |dir|
      Dir.cd(dir) do
        File.delete("src/views/home/index.ecr")
        File.write("src/controllers/home_controller.cr", "# custom\n")

        capture_extras_output do
          with_extras_input("n\n") do
            Saci::CLI.run(["app:update"]).should eq(0)
          end
        end
        File.exists?("src/views/home/index.ecr").should be_true
        File.read("src/controllers/home_controller.cr").should eq("# custom\n")

        capture_extras_output do
          Saci::CLI.run(["app:update", "--force"]).should eq(0)
        end
        File.read("src/controllers/home_controller.cr").should contain("class HomeController")
      end
    end
  end

  it "--pretend writes nothing" do
    with_extras_app(name: "app_update_pretend") do |dir|
      Dir.cd(dir) do
        File.delete("db/seed.cr")
        out, _ = capture_extras_output do
          Saci::CLI.run(["app:update", "--pretend"]).should eq(0)
        end
        out.should contain("create db/seed.cr")
        File.exists?("db/seed.cr").should be_false
      end
    end
  end
end

describe "saci info commands" do
  it "answers about/stats/notes/middleware/dbconsole and the cache/tmp helpers" do
    with_extras_app(name: "info_cmds") do |dir|
      Dir.cd(dir) do
        Saci::CLI.run(["about"]).should eq(0)
        Saci::CLI.run(["stats"]).should eq(0)
        Saci::CLI.run(["notes"]).should eq(0)
        Saci::CLI.run(["middleware"]).should eq(0)
        Saci::CLI.run(["dbconsole"]).should eq(0)
        Saci::CLI.run(["dev:cache", "--on"]).should eq(0)
        File.exists?("tmp/caching-dev.txt").should be_true
        Saci::CLI.run(["dev:cache", "--off"]).should eq(0)
        File.exists?("tmp/caching-dev.txt").should be_false
        Saci::CLI.run(["log:clear"]).should eq(0)
        Saci::CLI.run(["tmp:clear"]).should eq(0)
        Saci::CLI.run(["restart"]).should eq(0)
        File.exists?("tmp/restart.txt").should be_true
        Saci::CLI::Info.discover_time_zones.size.should be > 0
        Saci::CLI.run(["initializers"]).should eq(0)
      end
    end
  end

  it "lists and runs initializers in app context" do
    with_extras_app(name: "info_initializers") do |dir|
      Dir.cd(dir) do
        link_framework_lib!
        Dir.mkdir_p("config/initializers")
        File.write("config/initializers/marker.cr", "File.write(\"init_marker.txt\", \"ran\")\n")
        Saci::CLI::Info.initializer_files.should contain("config/initializers/marker.cr")
        Saci::CLI::Info.initializer_files.size.should be >= 1
        Saci::CLI.run(["initializers:run", "marker"]).should eq(0)
        File.read("init_marker.txt").should eq("ran")
      end
    end
  end
end

describe "saci CLI help surface" do
  it "keeps --help working for every new command" do
    [
      "destroy", "task", "task:list", "ci", "app:update", "db", "db:prepare",
      "db:version", "db:migrate:status", "db:fixtures:load", "db:test:prepare",
      "credentials:fetch", "about", "stats", "notes", "middleware",
      "initializers", "dbconsole", "dev:cache", "log:clear", "tmp:clear",
      "time:zones", "restart", "routes", "views:check", "generate",
    ].each do |topic|
      Saci::CLI.run(["help", topic]).should eq(0)
    end
    Saci::CLI.run(["db"]).should eq(0)
  end
end

describe "saci runners in a --geo app" do
  it "load saci/geo next to the driver" do
    dir = File.join(SPEC_TMP, "saci-cli-geo-#{Random.rand(1_000_000)}")
    begin
      Saci::CLI::New.create("geoapp", dir: dir, skip_shards: true, skip_git: true, db: "postgres", geo: true)
      Dir.cd(dir) do
        line = Saci::CLI::Inspect::Runner.driver_require_line("geoapp")
        line.should start_with(%(require "pg"\n))
        line.should match(/require "[^"]*saci\/geo"\n\z/)
      end
    ensure
      FileUtils.rm_rf(dir)
    end
    with_extras_app("nogeo") do |app_dir|
      Dir.cd(app_dir) do
        line = Saci::CLI::Inspect::Runner.driver_require_line("nogeo")
        line.should contain("saci/job")
        line.should_not contain("saci/geo")
      end
    end
  end
end
