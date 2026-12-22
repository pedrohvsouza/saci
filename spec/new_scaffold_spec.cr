require "spec"
require "file_utils"
require "socket"
require "yaml"
require "../src/saci"
require "../src/saci/cli/util"
require "../src/saci/cli/generate_command"
require "../src/saci/cli/new_command"
require "./support/spec_tmp"

private def with_new_app(name : String, db : String = "sqlite", frontend : String? = nil, geo : Bool = false, & : String ->) : Nil
  dir = File.join(SPEC_TMP, "saci-new-#{name}-#{Random.rand(1_000_000)}")
  begin
    Saci::CLI::New.create(name, dir: dir, skip_shards: true, skip_git: true, db: db, frontend: frontend, geo: geo)
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def read_file(dir : String, *parts : String) : String
  File.read(File.join(dir, *parts))
end

# Makes `require "saci"` and the bare driver requires resolve for the
# compile check, without a `shards install` (the generated app's shard.yml
# points at the framework checkout via SACI_ROOT).
private def link_dependencies!(dir : String) : Nil
  lib_dir = File.join(dir, "lib")
  Dir.mkdir_p(lib_dir)
  File.symlink(Saci::CLI::New::SACI_ROOT, File.join(lib_dir, "saci")) unless File.exists?(File.join(lib_dir, "saci"))
  {"db", "sqlite3"}.each do |dep|
    target = File.join(Saci::CLI::New::SACI_ROOT, "lib", dep)
    link = File.join(lib_dir, dep)
    File.symlink(target, link) unless File.exists?(link)
  end
end

describe "saci new scaffold" do
  # Appendix D1: `pg:`/`mysql:` used to be emitted *under* `saci.path`,
  # which made every Postgres/MySQL app fail its first `shards install`.
  describe "shard.yml dependencies (D1)" do
    it "nests saci and pg as sibling dependencies and parses as YAML" do
      with_new_app("newpgapp", db: "postgres") do |dir|
        yaml = YAML.parse(read_file(dir, "shard.yml"))
        deps = yaml["dependencies"].as_h

        yaml["crystal"].as_s.should eq(">= 1.22.0")
        deps["saci"]["github"].as_s.should eq("pedrohvsouza/saci")
        deps["saci"]["version"].as_s.should eq("~> #{Saci::VERSION}")
        deps["saci"]["path"]?.should be_nil
        deps["pg"]["github"].as_s.should eq("will/crystal-pg")
        deps["pg"]["version"].as_s.should eq("~> 0.30.0")
        deps.has_key?(YAML::Any.new("mysql")).should be_false
      end
    end

    it "nests saci and mysql as sibling dependencies and parses as YAML" do
      with_new_app("newmysqlapp", db: "mysql") do |dir|
        deps = YAML.parse(read_file(dir, "shard.yml"))["dependencies"].as_h

        deps["saci"]["github"].as_s.should eq("pedrohvsouza/saci")
        deps["mysql"]["github"].as_s.should eq("crystal-lang/crystal-mysql")
        deps["mysql"]["version"].as_s.should eq("~> 0.17.0")
        deps.has_key?(YAML::Any.new("pg")).should be_false
      end
    end

    it "keeps sqlite dependency-free (drivers documented as comments)" do
      with_new_app("newsqliteapp", db: "sqlite") do |dir|
        raw = read_file(dir, "shard.yml")
        deps = YAML.parse(raw)["dependencies"].as_h

        deps.keys.map(&.as_s).should eq(["saci"])
        raw.should contain("# pg:")
        raw.should contain("# mysql:")
      end
    end

    it "writes a local path dependency only with --saci-path" do
      deps = YAML.parse(Saci::CLI::New.shard_yml("blog", "/src/saci"))["dependencies"]
      deps["saci"]["path"].as_s.should eq("/src/saci")
      deps["saci"]["github"]?.should be_nil
      Saci::CLI::New.parse_opts(["blog", "--saci-path", "/src/saci"])[:saci_path].should eq("/src/saci")
      Saci::CLI::New.dockerfile("blog", local_saci: true).should contain("--saci-path")
      Saci::CLI::New.dockerfile("blog").should_not contain("--saci-path")
    end

    it "requires saci/geo and enables PostGIS with --geo" do
      Saci::CLI::New.parse_opts(["blog", "--db=postgres", "--geo"])[:geo].should be_true
      Saci::CLI::New.parse_opts(["blog"])[:geo].should be_false
      expect_raises(Saci::CLI::Error, /--geo needs --db=postgres/) do
        Saci::CLI::New.create("nogeo", dir: File.join(SPEC_TMP, "saci-new-nogeo-#{Random.rand(1_000_000)}"), skip_shards: true, skip_git: true, geo: true)
      end
      dir = File.join(SPEC_TMP, "saci-new-geoapp-#{Random.rand(1_000_000)}")
      begin
        Saci::CLI::New.create("geoapp", dir: dir, skip_shards: true, skip_git: true, db: "postgres", geo: true)
        {"src/geoapp.cr", "db/migrate.cr", "spec/spec_helper.cr"}.each do |file|
          read_file(dir, file).should contain(%(require "saci"\nrequire "saci/geo"\n))
        end
        migration = Dir.glob(File.join(dir, "db", "migrate", "*_enable_postgis.cr")).first
        File.read(migration).should contain("enable_extension :postgis")
        manifest = read_file(dir, "db", "migrations.cr")
        manifest.should contain(%(require "./migrate/#{File.basename(migration, ".cr")}"))
        manifest.should contain("SACI_MIGRATIONS = [EnablePostgis] of Saci::Record::Migration.class")
        read_file(dir, "README.md").should contain("## Maps and PostGIS")
        read_file(dir, "config", "deploy.yml").should contain("image: postgis/postgis:16-3.4")
        read_file(dir, "docker-compose.yml").should contain("image: postgis/postgis:16-3.4")
        if ENV["SACI_SCAFFOLD_COMPILE"]? == "1"
          link_dependencies!(dir)
          File.symlink(File.join(Saci::CLI::New::SACI_ROOT, "lib", "pg"), File.join(dir, "lib", "pg"))
          output = IO::Memory.new
          status = Process.run("crystal", args: ["build", "--no-codegen", "db/migrate.cr"], chdir: dir, output: output, error: output)
          raise "generated geo app failed to compile:\n#{output}" unless status.success?
        end
      ensure
        FileUtils.rm_rf(dir)
      end
      plain = Saci::CLI::New.entrypoint("blog", "postgres")
      plain.should_not contain("saci/geo")
      Saci::CLI::New.deploy_yml("blog", "postgres").should contain("image: postgres:16")
    end

    it "accepts the postgresql alias for --db" do
      Saci::CLI::New.parse_opts(["blog", "--db=postgresql"])[:db].should eq("postgres")
      Saci::CLI::New.shard_yml("blog", "/tmp/saci", "postgresql").should contain("will/crystal-pg")
    end

    it "defaults to sqlite and parses --skip-shards/--skip-git" do
      opts = Saci::CLI::New.parse_opts(["blog", "--skip-shards", "--skip-git"])
      opts[:db].should eq("sqlite")
      opts[:skip_shards].should be_true
      opts[:skip_git].should be_true
    end
  end

  it "generates a local PostgreSQL compose service and matching database defaults" do
    with_new_app("newpg", db: "postgres") do |dir|
      compose = YAML.parse(read_file(dir, "docker-compose.yml"))
      service = compose["services"]["db"]
      service["image"].as_s.should eq("postgres:16")
      ports = service["ports"].as_a.map(&.as_s)
      ports.size.should eq(1)
      match = ports.first.match(/\A127\.0\.0\.1:(\d+):5432\z/).not_nil!
      port = match[1].to_i
      port.should_not eq(5432)
      server = TCPServer.new("127.0.0.1", port)
      server.close

      env = service["environment"]
      env["POSTGRES_USER"].as_s.should eq("newpg")
      env["POSTGRES_PASSWORD"].as_s.should eq("newpg_password")
      env["POSTGRES_DB"].as_s.should eq("newpg_development")

      database = read_file(dir, "config", "database.yml")
      database.should contain(%(host: <%= ENV.fetch("DB_HOST", "127.0.0.1") %>))
      database.should contain(%(port: <%= ENV.fetch("DB_PORT", "#{port}") %>))
      database.should contain(%(username: <%= ENV.fetch("DB_USERNAME", "newpg") %>))
      database.should contain(%(password: <%= ENV.fetch("DB_PASSWORD", "newpg_password") %>))
      url = Saci::ConfigFile.database_url("development", path: File.join(dir, "config", "database.yml"))
      url.should eq("postgres://newpg:newpg_password@127.0.0.1:#{port}/newpg_development")

      setup = read_file(dir, "bin", "setup")
      setup.should contain("command -v docker")
      setup.should contain("docker compose up -d --wait db\n")
      setup.index!("command -v docker").should be < setup.index!("shards install")
      read_file(dir, "README.md").should contain("## Local database")
      read_file(dir, "README.md").should contain("127.0.0.1:#{port}")
    end
  end

  it "uses the PostGIS image in compose with --geo" do
    with_new_app("newpggeo", db: "postgres", geo: true) do |dir|
      compose = YAML.parse(read_file(dir, "docker-compose.yml"))
      compose["services"]["db"]["image"].as_s.should eq("postgis/postgis:16-3.4")
    end
  end

  it "leaves compose out of SQLite and MySQL apps" do
    {"sqlite" => "newsqlitecompose", "mysql" => "newmysqlcompose"}.each do |db, name|
      with_new_app(name, db: db) do |dir|
        File.exists?(File.join(dir, "docker-compose.yml")).should be_false
        read_file(dir, "bin", "setup").should_not contain("docker compose")
      end
    end
  end

  it "parses --frontend and rejects unknown frameworks" do
    Saci::CLI::New.parse_opts(["blog", "--frontend=solid"])[:frontend].should eq("solid")
    Saci::CLI::New.parse_opts(["blog", "--frontend", "SolidJS"])[:frontend].should eq("solid")
    Saci::CLI::New.parse_opts(["blog"])[:frontend].should be_nil
    expect_raises(Saci::CLI::Error) { Saci::CLI::New.parse_opts(["blog", "--frontend=react"]) }
  end

  it "generates a Vite + Solid islands frontend with --frontend=solid" do
    with_new_app("islandsapp", frontend: "solid") do |dir|
      package = JSON.parse(read_file(dir, "frontend", "package.json"))
      package["scripts"]["build"].as_s.should eq("vite build")
      package["scripts"]["watch"].as_s.should eq("vite build --watch")
      package["dependencies"]["solid-js"]?.should_not be_nil
      vite = read_file(dir, "frontend", "vite.config.ts")
      vite.should contain(%(outDir: "../public/islands"))
      vite.should contain("manifest: true")
      read_file(dir, "frontend", "src", "islands.ts").should contain("window.SaciIslands.register(islands)")
      read_file(dir, "frontend", "src", "islands.ts").should contain(%("!./islands/*.test.tsx"))
      read_file(dir, "frontend", "src", "islands", "counter.tsx").should contain("export const mount")
      File.exists?(File.join(dir, "frontend", "src", "islands", "counter.test.tsx")).should be_true
      layout = read_file(dir, "src", "views", "layouts", "application.ecr")
      layout.index!("stimulus_tags").should be < layout.index!("vite_tags")
      read_file(dir, "src", "views", "home", "index.ecr").should contain("island_tag(\"counter\", {start: 0}, fallback:")
      read_file(dir, ".gitignore").should contain("/public/islands/")
      dockerfile = read_file(dir, "Dockerfile")
      dockerfile.should contain("AS frontend")
      dockerfile.should contain("COPY --from=frontend /app/public/islands public/islands")
    end
  end

  it "leaves the frontend out by default" do
    with_new_app("plainapp") do |dir|
      Dir.exists?(File.join(dir, "frontend")).should be_false
      read_file(dir, "src", "views", "layouts", "application.ecr").should_not contain("vite_tags")
      read_file(dir, "Dockerfile").should_not contain("AS frontend")
    end
  end

  it "enables CSRF protection in ApplicationController and disables it in test" do
    Saci::CLI::New.application_controller.should contain("protect_from_forgery")
    Saci::CLI::New.env_test.should contain("Saci::CSRF.allow_forgery_protection = false")
    with_new_app("newcsrf") do |dir|
      read_file(dir, "src", "controllers", "application_controller.cr").should contain("protect_from_forgery")
      read_file(dir, "config", "environments", "test.cr").should contain("Saci::CSRF.allow_forgery_protection = false")
    end
  end

  it "generates the Rails-like operating surface" do
    with_new_app("newsurface") do |dir|
      %w[
        bin/saci bin/setup bin/dev bin/ci bin/docker-entrypoint bin/thrust
        Dockerfile .dockerignore .github/workflows/ci.yml .tool-versions
        public/400.html public/404.html public/422.html public/500.html public/robots.txt
        src/controllers/health_controller.cr
        config/initializers/filter_parameter_logging.cr
        config/initializers/cors.cr
        config/initializers/assets.cr
      ].each do |relative|
        File.exists?(File.join(dir, relative)).should be_true
      end

      %w[
        spec/controllers/.gitkeep spec/models/.gitkeep spec/mailers/.gitkeep
        spec/integration/.gitkeep spec/system/.gitkeep spec/fixtures/.gitkeep
        storage/.gitkeep log/.gitkeep tmp/pids/.gitkeep vendor/.gitkeep script/.gitkeep
      ].each do |relative|
        File.exists?(File.join(dir, relative)).should be_true
      end

      Dir.glob(File.join(dir, "public", ".gitkeep")).should be_empty

      File.exists?(File.join(dir, "config.ru")).should be_false
      File.exists?(File.join(dir, "Rakefile")).should be_false

      read_file(dir, "spec", "app_spec.cr").should contain("HealthController")
      read_file(dir, "spec", "app_spec.cr").should contain("/up")
    end
  end

  it "generates executable binstubs with the expected commands" do
    with_new_app("newbins") do |dir|
      scripts = %w[saci setup dev ci docker-entrypoint thrust]
      scripts.each do |script|
        path = File.join(dir, "bin", script)
        (File.info(path).permissions.value & 0o111).should_not eq(0)
      end

      read_file(dir, "bin", "saci").should contain("exec \"${SACI_BIN:-saci}\" \"$@\"")
      read_file(dir, "bin", "setup").should contain("shards install")
      read_file(dir, "bin", "setup").should contain("db:migrate")
      read_file(dir, "bin", "setup").should contain("db:seed")
      read_file(dir, "bin", "dev").should contain("serve --watch")
      read_file(dir, "bin", "ci").should contain("exec \"$CRYSTAL\" spec")
      read_file(dir, "bin", "ci").should contain("-Dexecution_context")
      read_file(dir, "bin", "docker-entrypoint").should contain("db:migrate")
      read_file(dir, "bin", "docker-entrypoint").should contain("exec \"$@\"")
      read_file(dir, "bin", "thrust").should contain("not a proxy")
      read_file(dir, "bin", "thrust").should contain("reverse proxy")
    end
  end

  it "generates a multi-stage, non-root Dockerfile and CI workflow" do
    with_new_app("newdocker") do |dir|
      dockerfile = read_file(dir, "Dockerfile")
      dockerfile.should contain("FROM crystallang/crystal:1.22.0 AS build")
      # Same distro as the build image, or the binaries miss its glibc.
      dockerfile.should contain("FROM ubuntu:26.04 AS runtime")
      dockerfile.should contain("libssl3t64")
      dockerfile.should contain("libgmp10")
      dockerfile.should contain("userdel --remove ubuntu")
      # SQLite (the default) links against libsqlite3; --production needs the lock.
      dockerfile.should contain("install -y --no-install-recommends libsqlite3-dev")
      dockerfile.should contain("COPY shard.yml shard.lock ./")
      dockerfile.should contain("shards install --production")
      # Credentials (secret_key_base) ship encrypted; RAILS_MASTER_KEY opens them.
      dockerfile.should contain("/app/config/credentials.yml.enc /app/config/credentials.yml.enc")
      dockerfile.should contain("Saci::Assets.precompile")
      dockerfile.should contain("USER saci")
      dockerfile.should contain("EXPOSE 3000")
      dockerfile.should contain("ENTRYPOINT [\"/app/bin/docker-entrypoint\"]")
      dockerfile.should contain("saci-migrate")
      dockerfile.should contain("HEALTHCHECK")

      read_file(dir, ".dockerignore").should contain("config/master.key")
      read_file(dir, ".dockerignore").should contain("public/assets")
      ci = read_file(dir, ".github", "workflows", "ci.yml")
      ci.should contain("crystal tool format --check")
      ci.should contain("crystal spec")
      read_file(dir, ".tool-versions").should match(/^crystal \d+\.\d+\.\d+/)
    end
  end

  it "ignores only build output in bin/ so new binstubs stay tracked" do
    with_new_app("newignore") do |dir|
      ignore = read_file(dir, ".gitignore")
      ignore.should contain("/bin/newignore")
      ignore.should_not contain("/bin/*")
      ignore.lines.map(&.strip).should_not contain("!/bin/setup")
      ignore.lines.map(&.strip).should_not contain("!/bin/saci")
    end
  end

  it "generates a /up health route with no framework dependency beyond render" do
    with_new_app("newhealth") do |dir|
      entry = read_file(dir, "src", "newhealth.cr")
      entry.should contain(%(r.get "/up", HealthController, :show))
      entry.should contain("require \"../config/initializers/*\"")

      health = read_file(dir, "src", "controllers", "health_controller.cr")
      health.should contain("class HealthController < ApplicationController")
      health.should contain(%(render plain: "OK", status: 200))
    end
  end

  it "keeps optional initializers comment-only so fresh apps always compile" do
    with_new_app("newinit") do |dir|
      active = ["content_security_policy.cr", "trusted_proxies.cr"]
      Dir.glob(File.join(dir, "config", "initializers", "*.cr")).each do |file|
        next if active.includes?(File.basename(file))
        File.read(file).each_line do |line|
          stripped = line.strip
          next if stripped.empty?
          stripped.starts_with?("#").should be_true
        end
      end
      read_file(dir, "src", "newinit.cr").should contain("require \"../config/initializers/*\"")
      read_file(dir, "spec", "spec_helper.cr").should contain("require \"../config/initializers/*\"")
    end
  end

  it "writes current CORS examples, docs paths and no internal references" do
    with_new_app("newtext") do |dir|
      cors = read_file(dir, "config", "initializers", "cors.cr")
      cors.should contain("config.cors do |cors|")
      cors.should contain("cors.allowed_origins")
      cors.should_not contain("does not ship a CORS middleware")

      readme = read_file(dir, "README.md")
      readme.should_not contain("docs/geo.md")
      readme.should_not contain("--rm -p 3000:3000")
      readme.should contain("docker run -p 3000:3000 --restart unless-stopped")
      Saci::CLI::New.readme("blog", geo: true).should contain("docs/guides/geo.md")

      staging = read_file(dir, "config", "environments", "staging.cr")
      staging.should_not contain("def self.staging?")
      staging.should_not contain("only enforces this for production")

      checked = %w[
        config/database.yml config/cache.yml config/queue.yml config/cable.yml
        config/recurring.yml config/storage.yml config/server.yml config/server.cr
        config/ci.cr config/deploy.yml README.md script/doctor.cr
        config/environments/staging.cr config/initializers/cors.cr
      ]
      checked.each do |relative|
        File.read(File.join(dir, relative)).should_not match(/\bG\d{2,3}\b/), relative
      end
    end
  end

  it "spells out the CSP and the trusted proxies in active initializers" do
    with_new_app("newcsp") do |dir|
      csp = read_file(dir, "config", "initializers", "content_security_policy.cr")
      csp.should contain("Saci::SecureHeaders.configure")
      csp.should contain(%("default-src 'self'"))
      csp.should contain(%("script-src 'self' 'nonce'"))
      csp.should contain("https://fonts.googleapis.com")
      csp.should contain("csp_nonce")
      csp.should contain("turbo_drive_tags")
      csp.should contain("importmap_tags")
      csp.should contain("MapLibre")
      csp.should contain(%(img-src 'self' data:))
      csp.should contain(%(worker-src 'self'))
      proxies = read_file(dir, "config", "initializers", "trusted_proxies.cr")
      proxies.should contain("config.trusted_proxies = Saci::Middleware::RemoteIp::PRIVATE_NETWORKS.dup")
      proxies.should contain("forward_headers: true")
    end
  end

  it "starts the :db job worker from the boot file" do
    with_new_app("newworker") do |dir|
      boot = read_file(dir, "src", "newworker.cr")
      boot.should contain("if Saci::Job.queue_adapter == :db")
      boot.should contain("Saci::Job::Db.start_worker(poll_interval: 1.second)")
      boot.index!("start_worker").should be < boot.index!("listen_gracefully")
      read_file(dir, "config", "queue.yml").should contain("Saci::Job::Db.start_worker")
    end
  end

  it "sets up src/assets with a stylesheet the layout links" do
    with_new_app("newassets") do |dir|
      css = read_file(dir, "src", "assets", "application.css")
      css.should contain("body")
      css.should contain(".saci-inline-form{display:inline}")
      layout = read_file(dir, "src", "views", "layouts", "application.ecr")
      layout.should contain(%(<%= stylesheet_link_tag("application.css") %>))
      layout.should contain("<%= content_for(:head) %>")
      read_file(dir, ".gitignore").should contain("/public/assets/")
      read_file(dir, "config", "initializers", "assets.cr").should contain("saci assets:precompile")
    end
  end

  it "documents bin/*, Docker, /up and config dirs in the README" do
    with_new_app("newreadme") do |dir|
      readme = read_file(dir, "README.md")
      %w[bin/setup bin/dev bin/ci bin/docker-entrypoint].each do |cmd|
        readme.should contain(cmd)
      end
      readme.should contain("/up")
      readme.should contain("docker build")
      readme.should contain("config/initializers")
      readme.should contain("no `config.ru`")
      readme.should contain("no `Rakefile`")
    end
  end

  it "honours --skip-shards/--skip-git (no install, no git repo)" do
    with_new_app("newskip") do |dir|
      File.exists?(File.join(dir, "shard.lock")).should be_false
      Dir.exists?(File.join(dir, "lib")).should be_false
      Dir.exists?(File.join(dir, ".git")).should be_false
    end
  end

  # The strongest assertion: the generated app typechecks against the
  # framework. It is opt-in (SACI_SCAFFOLD_COMPILE=1) because spawning a
  # nested Crystal compiler from inside `crystal spec` is flaky in some
  # environments (compiler temp-cache races) even though it takes ~10s when
  # warm. Run it explicitly in CI/release checks:
  #
  #   SACI_SCAFFOLD_COMPILE=1 crystal spec spec/new_scaffold_spec.cr
  it "generates an app that compiles (crystal build --no-codegen)" do
    with_new_app("newcompile", db: "sqlite") do |dir|
      read_file(dir, "src", "newcompile.cr").should contain("require \"saci\"")
      read_file(dir, "src", "newcompile.cr").should contain("HealthController")
      next unless ENV["SACI_SCAFFOLD_COMPILE"]? == "1"

      link_dependencies!(dir)
      output = IO::Memory.new
      status = Process.run(
        "crystal",
        args: ["build", "--no-codegen", "src/newcompile.cr"],
        chdir: dir,
        output: output,
        error: output
      )
      unless status.success?
        raise "generated app failed to compile:\n#{output}"
      end
      status.success?.should be_true
    end
  end
end
