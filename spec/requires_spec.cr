require "spec"
require "file_utils"
require "./spec_helper"
require "../src/saci/cli/util"
require "../src/saci/cli/progress"
require "../src/saci/cli/new_command"
require "../src/saci/cli/generate_command"
require "../src/saci/cli/inspect_command"

private def requires_compile_program!(name : String, source : String, run : Bool = false) : String
  root = File.expand_path("..", __DIR__)
  dir = File.join(SPEC_TMP, "requires-#{name}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(File.join(dir, "lib"))
  File.symlink(root, File.join(dir, "lib", "saci"))
  %w(db sqlite3).each do |dep|
    File.symlink(File.join(root, "lib", dep), File.join(dir, "lib", dep))
  end
  source_path = File.join(dir, "#{name}.cr")
  File.write(source_path, source)
  output = IO::Memory.new
  build_args = if run
                 ["build"] + Saci::CLI::Compile.default_link_flags + [source_path, "-o", File.join(dir, name)]
               else
                 ["build", "--no-codegen", source_path]
               end
  status = Process.run("crystal", build_args, chdir: dir, output: output, error: output)
  raise "crystal #{build_args.join(" ")} failed:\n#{output}" unless status.success?
  if run
    run_output = IO::Memory.new
    run_status = Process.run(File.join(dir, name), chdir: dir, output: run_output, error: run_output)
    raise "compiled program failed (#{run_status.exit_code}):\n#{run_output}" unless run_status.success?
    run_output.to_s
  else
    ""
  end
ensure
  FileUtils.rm_rf(dir) if dir
end

private def requires_compile_error(name : String, source : String) : String
  root = File.expand_path("..", __DIR__)
  dir = File.join(SPEC_TMP, "requires-error-#{name}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(File.join(dir, "lib"))
  File.symlink(root, File.join(dir, "lib", "saci"))
  %w(db sqlite3).each do |dep|
    File.symlink(File.join(root, "lib", dep), File.join(dir, "lib", dep))
  end
  source_path = File.join(dir, "#{name}.cr")
  File.write(source_path, source)
  output = IO::Memory.new
  status = Process.run("crystal", ["build", "--no-codegen", source_path], chdir: dir, output: output, error: output)
  status.success?.should be_false
  output.to_s
ensure
  FileUtils.rm_rf(dir) if dir
end

private def requires_capture_generate(& : ->) : String
  out_mem = IO::Memory.new
  Saci::CLI::Generate.output = out_mem
  begin
    yield
  ensure
    Saci::CLI::Generate.reset_output!
  end
  out_mem.to_s
end

describe "opt-in feature requires" do
  it "compiles and serves a controller route with only require saci" do
    source = <<-CR
      require "saci"

      class RequiresHomeController < Saci::Controller
        def index
          render text: "core-ok"
        end
      end

      router = Saci::Router.new.draw do |r|
        r.get "/", RequiresHomeController, :index
      end

      Saci::TestSession.serve(router) do |app|
        response = app.get("/")
        raise "status \#{response.status_code}" unless response.status_code == 200
        raise "body \#{response.body}" unless response.body == "core-ok"
      end
      puts "core-route-ok"
      CR
    output = requires_compile_program!("core_only", source, run: true)
    output.should contain("core-route-ok")
  end

  it "compiles each opt-in feature alone on top of core" do
    cases = {
      "job" => <<-CR,
        require "saci"
        require "saci/job"
        class RequiresJob < Saci::Job::Base
          def perform(payload : JSON::Any) : Nil
          end
        end
        RequiresJob.queue_name
        Saci::Job::Db.pending_count
        Saci::Job::Redis::DEFAULT_PREFIX
        Saci::Job::Dashboard.enabled
        Saci::Mailer::DeliveryJob.queue_name
        Saci::Metrics.db_info
        CR
      "storage" => <<-CR,
        require "saci"
        require "saci/storage"
        class RequiresStoragePost < Saci::Record::Base
          column id : Int64, primary: true
          has_one_attached :avatar
          has_many_attached :documents
        end
        Saci::Storage.valid_key?("x")
        Saci::Storage::Blob
        Saci::RichText.attachment_tag(RequiresStoragePost.new)
        CR
      "mailbox" => <<-CR,
        require "saci"
        require "saci/mailbox"
        class RequiresMailbox < Saci::Mailbox::Base
          def process : Nil
          end
        end
        Saci::Mailbox::InboundEmail
        Saci::Mailbox::Message.parse("From: a@b.c\\r\\n\\r\\nhi")
        CR
      "recurring" => <<-CR,
        require "saci"
        require "saci/recurring"
        Saci::Recurring.every(1.hour, "requires-check") { }
        Saci::Recurring.runs
        Saci::Job::Dashboard.recurring_section
        CR
      "otp" => <<-CR,
        require "saci"
        require "saci/otp"
        Saci::OTP.code_length
        Saci::TOTP.random_secret(16)
        class RequiresOtpUser < Saci::Record::Base
          column id : Int64, primary: true
          column otp_secret : String
          column two_factor_enabled : Bool, default: false
          has_two_factor
        end
        Saci::OTP::TestHelpers
        CR
      "otp_providers" => <<-CR,
        require "saci"
        require "saci/otp/providers"
        Saci::OTP::WebhookDelivery
        Saci::OTP::TwilioDelivery
        CR
      "mailer_providers" => <<-CR,
        require "saci"
        require "saci/mailer/providers"
        Saci::Mailer::SendgridDelivery
        CR
      "optional_subsystems" => <<-CR,
        require "saci"
        require "saci/graphql"
        require "saci/office"
        require "saci/fetch"
        require "saci/openapi"
        require "saci/rich_text"
        require "saci/audit"
        require "saci/search"
        require "saci/sitemap"
        require "saci/seo"
        require "saci/system_test"
        require "saci/ci"
        Saci::GraphQL::Schema.new
        Saci::Office::XLSX
        Saci::Fetch
        Saci::OpenAPI
        Saci::RichText
        Saci::Audit
        Saci::Sitemap
        Saci::SEO
        Saci::SystemTest.available?
        Saci::CI
        CR
      "all" => <<-CR,
        require "saci/all"
        Saci::Geo::Point.new(1.0, 2.0)
        Saci::Cache::DbStore
        Saci::Cache::RedisStore
        Saci::Throttle::DbStore
        Saci::Throttle::RedisStore
        Saci::NPlusOne
        CR
    }
    cases.each do |name, source|
      requires_compile_program!("feature_#{name}", source)
    end
  end

  it "compiles core, job, and otp cleanly under minimal-footprint flags" do
    root = File.expand_path("..", __DIR__)
    dir = File.join(SPEC_TMP, "requires-no-openssl-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(File.join(dir, "lib"))
      File.symlink(root, File.join(dir, "lib", "saci"))
      %w(db sqlite3).each do |dep|
        File.symlink(File.join(root, "lib", dep), File.join(dir, "lib", dep))
      end
      source_path = File.join(dir, "no_openssl.cr")
      File.write(source_path, <<-CR)
        require "saci"
        require "saci/job"
        require "saci/otp"

        Saci::Secrets.sign("ok")
        Saci::TOTP.random_secret(16)
        Saci::OTP.code_length
        CR
      output = IO::Memory.new
      status = Process.run("crystal", [
        "build", "--no-codegen",
        "-Dwithout_openssl", "-Dwithout_zlib", "-Dsaci_without_bigdecimal", "-Dsaci_no_dev_page",
        source_path,
      ], chdir: dir, output: output, error: output)
      raise "crystal build minimal flags failed:\n#{output}" unless status.success?
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "authenticates to PostgreSQL without OpenSSL or SQLite linked" do
    root = File.expand_path("..", __DIR__)
    dir = File.join(SPEC_TMP, "requires-compat-openssl-#{Random.rand(1_000_000)}")
    begin
      Dir.mkdir_p(File.join(dir, "lib"))
      File.symlink(root, File.join(dir, "lib", "saci"))
      File.symlink(File.join(root, "lib", "db"), File.join(dir, "lib", "db"))
      File.write(File.join(dir, "compat.cr"), <<-CR)
        require "saci"
        require "saci/record"
        require "openssl"
        require "openssl/hmac"

        key = OpenSSL::PKCS5.pbkdf2_hmac("passwordPASSWORDpassword", "saltSALTsaltSALTsaltSALTsaltSALTsalt", 4096, algorithm: OpenSSL::Algorithm::SHA256, key_size: 40)
        puts key.hexstring
        puts OpenSSL::HMAC.digest(:sha256, "key", "The quick brown fox jumps over the lazy dog").hexstring
        puts OpenSSL::Digest.new("SHA256").update("abc".to_slice).final.hexstring
        begin
          OpenSSL::SSL::Context::Client.new
        rescue ex : OpenSSL::Error
          puts ex.message.to_s.includes?("sslmode=disable")
        end
        CR
      output = IO::Memory.new
      path = "lib/saci/compat/without_openssl:lib:" + `crystal env CRYSTAL_PATH`.strip.split(':').reject("lib").join(':')
      status = Process.run("crystal", [
        "run", "-Dwithout_openssl", "-Dsaci_without_sqlite", "compat.cr",
      ], chdir: dir, env: {"CRYSTAL_PATH" => path}, output: output, error: output)
      raise "crystal run failed:\n#{output}" unless status.success?
      output.to_s.lines.last(4).should eq([
        "348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1c635518c7dac47e9",
        "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8",
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "true",
      ])
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "names the feature require when a feature is used without it" do
    cases = {
      "job" => {
        %(require "saci"\nclass MissingJob < Saci::Job::Base\nend\n),
        %(require "saci/job"),
      },
      "storage" => {
        %(require "saci"\nclass MissingPost < Saci::Record::Base\n  column id : Int64, primary: true\n  has_one_attached :avatar\nend\n),
        %(require "saci/storage"),
      },
      "mailbox" => {
        %(require "saci"\nclass MissingMailbox < Saci::Mailbox::Base\n  def process : Nil\n  end\nend\n),
        %(require "saci/mailbox"),
      },
      "recurring" => {
        %(require "saci"\nSaci::Recurring.every(1.hour, "missing") { }\n),
        %(require "saci/recurring"),
      },
      "otp" => {
        %(require "saci"\nclass MissingTwoFactor < Saci::Record::Base\n  column id : Int64, primary: true\n  column otp_secret : String\n  column two_factor_enabled : Bool, default: false\n  has_two_factor\nend\n),
        %(require "saci/otp"),
      },
      "deliver_later" => {
        %(require "saci"\nmail = Saci::Mailer::Mail.new([] of String, "a@b.c", "s")\nmail.deliver_later\n),
        %(require "saci/job"),
      },
    }
    cases.each do |name, (source, expected)|
      requires_compile_error("missing_#{name}", source).should contain(expected)
    end
  end
end

describe "generated app feature requires" do
  it "new apps require only the job feature used by the template" do
    dir = File.join(SPEC_TMP, "requires-new-#{Random.rand(1_000_000)}")
    begin
      Saci::CLI::New.create("reqapp", dir: dir, skip_shards: true, skip_git: true)
      main = File.read(File.join(dir, "src", "reqapp.cr"))
      main.should contain(%(require "saci"\n))
      main.should contain(%(require "saci/job"\n))
      %w(storage mailbox recurring otp all).each do |feature|
        main.should_not contain(%(require "saci/#{feature}"))
      end
      helper = File.read(File.join(dir, "spec", "spec_helper.cr"))
      helper.should contain(%(require "saci/job"\n))
      helper.should_not contain(%(require "saci/storage"))
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "job generator adds require saci/job idempotently and reports it" do
    dir = File.join(SPEC_TMP, "requires-jobgen-#{Random.rand(1_000_000)}")
    begin
      Saci::CLI::New.create("jobgenapp", dir: dir, skip_shards: true, skip_git: true)
      main_path = File.join(dir, "src", "jobgenapp.cr")
      helper_path = File.join(dir, "spec", "spec_helper.cr")
      File.write(main_path, File.read(main_path).sub(%(require "saci/job"\n), ""))
      File.write(helper_path, File.read(helper_path).sub(%(require "saci/job"\n), ""))

      Dir.cd(dir) do
        out = requires_capture_generate do
          Saci::CLI::Generate.run(["job", "Archive"]).should eq(0)
        end
        out.should contain(%(require "saci/job"))
        File.read(main_path).should contain(%(require "saci/job"\n))
        File.read(helper_path).should contain(%(require "saci/job"\n))

        again = requires_capture_generate do
          Saci::CLI::Generate.run(["job", "Archive", "--force"]).should eq(0)
        end
        again.should contain(%(require "saci/job"))
        File.read(main_path).scan(/require "saci\/job"/).size.should eq(1)
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "otp generator adds require saci/otp to the entrypoint and runners idempotently" do
    dir = File.join(SPEC_TMP, "requires-otpgen-#{Random.rand(1_000_000)}")
    begin
      Saci::CLI::New.create("otpgenapp", dir: dir, skip_shards: true, skip_git: true)
      paths = {
        File.join(dir, "src", "otpgenapp.cr"),
        File.join(dir, "db", "migrate.cr"),
        File.join(dir, "spec", "spec_helper.cr"),
      }
      Dir.cd(dir) do
        out = requires_capture_generate do
          Saci::CLI::Generate.run(["otp"]).should eq(0)
        end
        out.should contain(%(require "saci/otp"))
        paths.each do |path|
          File.read(path).should contain(%(require "saci/otp"\n))
        end
        requires_capture_generate do
          Saci::CLI::Generate.run(["otp", "--pretend"]).should eq(0)
        end
        paths.each do |path|
          File.read(path).scan(/require "saci\/otp"/).size.should eq(1)
        end
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "CLI runners load optional feature requires from the app entrypoint" do
    dir = File.join(SPEC_TMP, "requires-runner-#{Random.rand(1_000_000)}")
    begin
      Saci::CLI::New.create("runnerapp", dir: dir, skip_shards: true, skip_git: true)
      entry = File.join(dir, "src", "runnerapp.cr")
      text = File.read(entry).sub(%(require "saci/job"\n), %(require "saci/job"\nrequire "saci/storage"\nrequire "saci/recurring"\nrequire "saci/geo"\n))
      File.write(entry, text)
      Dir.cd(dir) do
        line = Saci::CLI::Inspect::Runner.driver_require_line("runnerapp")
        %w(job storage recurring geo).each do |feature|
          line.should contain("saci/#{feature}")
        end
        line.lines.last.should contain("saci/geo")
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
