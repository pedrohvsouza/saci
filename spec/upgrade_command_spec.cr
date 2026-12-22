require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/cli"
require "./support/spec_tmp"

private def copy_tree(src : String, dest : String) : Nil
  if File.directory?(src)
    Dir.mkdir_p(dest)
    Dir.each_child(src) do |child|
      copy_tree(File.join(src, child), File.join(dest, child))
    end
  else
    Dir.mkdir_p(File.dirname(dest))
    File.write(dest, File.read(src))
  end
end

private def with_upgrade_fixture(name : String, & : String ->) : Nil
  source = File.join(__DIR__, "fixtures", "upgrade", name)
  dir = File.join(SPEC_TMP, "upgrade-#{name}-#{Random.rand(1_000_000_000)}")
  copy_tree(source, dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def run_upgrade(args : Array(String) = [] of String, io : IO = IO::Memory.new) : {Int32, String}
  status = Saci::CLI::Upgrade.run(args, io)
  {status, io.to_s}
end

private def line_number(dir : String, path : String, needle : String) : Int32
  index = File.read(File.join(dir, path)).lines.index { |line| line.includes?(needle) }
  raise "line #{needle.inspect} not found in #{path}" unless index
  index + 1
end

private def require_lines(dir : String, path : String) : Array(String)
  File.read(File.join(dir, path)).lines.map(&.strip).select(&.starts_with?(%(require "saci)))
end

private def link_compile_libs(dir : String) : Nil
  root = File.expand_path("..", __DIR__)
  Dir.mkdir_p(File.join(dir, "lib"))
  saci = File.join(dir, "lib", "saci")
  File.symlink(root, saci) unless File.exists?(saci) || File.symlink?(saci)
  %w(db sqlite3).each do |dep|
    target = File.join(dir, "lib", dep)
    File.symlink(File.join(root, "lib", dep), target) unless File.exists?(target) || File.symlink?(target)
  end
end

private def compile_app!(dir : String, entry : String) : Nil
  link_compile_libs(dir)
  output = IO::Memory.new
  status = Process.run("crystal", ["build", "--no-codegen", entry], chdir: dir, output: output, error: output)
  status.success?.should be_true
end

private def expect_upgrade_issue(text : String, dir : String, path : String, needle : String, anchor : String) : Nil
  line = line_number(dir, path, needle)
  matching = text.lines.select(&.starts_with?("#{path}:#{line}:"))
  matching.should_not be_empty
  matching.first.should contain("docs/upgrading.md##{anchor}")
end

private def strip_feature_requires!(dir : String) : Nil
  %w(src spec db).each do |root|
    Dir.glob(File.join(dir, root, "**", "*.cr")).each do |path|
      lines = File.read(path).lines.reject { |line| line.strip.starts_with?(%(require "saci/)) }
      File.write(path, lines.join("\n") + "\n")
    end
  end
end

describe "saci upgrade" do
  it "is wired into the CLI dispatch and help" do
    Saci::CLI.help_text("upgrade").should contain("Usage: saci upgrade")
    Saci::CLI::Upgrade.help.should contain("--dry-run")
  end

  it "adds missing feature requires after require saci and compiles the app" do
    with_upgrade_fixture("jobs_storage_app") do |dir|
      Dir.cd(dir) do
        status, text = run_upgrade
        status.should eq(0)
        text.should contain(%(update src/upgrade_blog.cr))
        text.should contain(%(require "saci/job"))
        text.should contain(%(require "saci/storage"))

        entry = require_lines(dir, "src/upgrade_blog.cr")
        entry.should eq([
          %(require "saci"),
          %(require "saci/job"),
          %(require "saci/storage"),
        ])
        File.read(File.join(dir, "src", "upgrade_blog.cr")).should contain(%(require "./models/**"))

        helper = File.read(File.join(dir, "spec", "spec_helper.cr"))
        helper.should contain(%(require "saci"\nrequire "saci/job"\nrequire "saci/storage"\n))

        migrate = require_lines(dir, "db/migrate.cr")
        migrate.first(3).should eq([%(require "saci"), %(require "saci/job"), %(require "saci/storage")])

        doctor = require_lines(dir, "script/doctor.cr")
        doctor.should eq([%(require "saci"), %(require "saci/job"), %(require "saci/storage")])

        compile_app!(dir, "src/upgrade_blog.cr")
      end
    end
  end

  it "is idempotent: a second run changes nothing and exits 0" do
    with_upgrade_fixture("jobs_storage_app") do |dir|
      Dir.cd(dir) do
        status, _ = run_upgrade
        status.should eq(0)
        snapshots = {
          "src/upgrade_blog.cr" => File.read("src/upgrade_blog.cr"),
          "spec/spec_helper.cr" => File.read("spec/spec_helper.cr"),
          "db/migrate.cr"       => File.read("db/migrate.cr"),
          "script/doctor.cr"    => File.read("script/doctor.cr"),
        }

        status, text = run_upgrade
        status.should eq(0)
        text.should contain("no changes needed")
        snapshots.each do |path, content|
          File.read(path).should eq(content)
        end
        File.read("src/upgrade_blog.cr").scan(/require "saci\/job"/).size.should eq(1)
        File.read("src/upgrade_blog.cr").scan(/require "saci\/storage"/).size.should eq(1)
      end
    end
  end

  it "--dry-run prints a unified diff and writes nothing" do
    with_upgrade_fixture("jobs_storage_app") do |dir|
      Dir.cd(dir) do
        before = {
          "src/upgrade_blog.cr" => File.read("src/upgrade_blog.cr"),
          "spec/spec_helper.cr" => File.read("spec/spec_helper.cr"),
          "db/migrate.cr"       => File.read("db/migrate.cr"),
          "script/doctor.cr"    => File.read("script/doctor.cr"),
        }

        status, text = run_upgrade(["--dry-run"])
        status.should eq(0)
        text.should contain("--- a/src/upgrade_blog.cr")
        text.should contain("+++ b/src/upgrade_blog.cr")
        text.should contain("@@")
        text.should contain(%(+require "saci/job"))
        text.should contain(%(+require "saci/storage"))

        before.each do |path, content|
          File.read(path).should eq(content)
        end
      end
    end
  end

  it "skips direct requires and requires already covered by saci/all" do
    with_upgrade_fixture("alternate_entry_app") do |dir|
      Dir.cd(dir) do
        status, _ = run_upgrade
        status.should eq(0)

        app = require_lines(dir, "src/app.cr")
        app.count(%(require "saci/job")).should eq(1)
        app.count(%(require "saci/storage")).should eq(1)
        app[0, 3].should eq([%(require "saci"), %(require "saci/storage"), %(require "saci/job")])

        helper = require_lines(dir, "spec/spec_helper.cr")
        helper.count(%(require "saci/job")).should eq(1)
        helper.count(%(require "saci/storage")).should eq(1)
        helper[0, 3].should eq([%(require "saci"), %(require "saci/job"), %(require "saci/storage")])
      end
    end

    with_upgrade_fixture("manual_app") do |dir|
      Dir.cd(dir) do
        original = File.read("src/manual_app.cr")
        status, text = run_upgrade(["--dry-run"])
        status.should eq(1)
        text.should_not contain("+++ b/src/manual_app.cr")
        File.read("src/manual_app.cr").should eq(original)
        require_lines(dir, "src/manual_app.cr").should eq([%(require "saci/all")])
      end
    end
  end

  it "reports manual items with file:line, hints, guide links and exit 1" do
    with_upgrade_fixture("manual_app") do |dir|
      Dir.cd(dir) do
        status, text = run_upgrade
        status.should eq(1)

        expect_upgrade_issue(text, dir, "src/models/money.cr", "def read_value", "custom-column-types")
        expect_upgrade_issue(text, dir, "src/models/money.cr", "def cast_value", "custom-column-types")
        expect_upgrade_issue(text, dir, "src/models/money.cr", "Saci::Record.wrap_custom", "custom-column-types")
        expect_upgrade_issue(text, dir, "src/models/money.cr", "class LegacyValue < Saci::Record::CustomValue", "custom-column-types")

        expect_upgrade_issue(text, dir, "src/controllers/products_controller.cr", %(read_attribute("price")), "custom-column-types")
        expect_upgrade_issue(text, dir, "src/controllers/products_controller.cr", "pluck(:price)", "custom-column-types")
        expect_upgrade_issue(text, dir, "src/controllers/products_controller.cr", %(changes["price"]), "custom-column-types")
        expect_upgrade_issue(text, dir, "src/controllers/products_controller.cr", %(attribute_was("price")), "custom-column-types")
        expect_upgrade_issue(text, dir, "src/controllers/products_controller.cr", "price_change", "custom-column-types")

        builtin_read = line_number(dir, "src/controllers/products_controller.cr", %(read_attribute("title")))
        text.should_not contain("src/controllers/products_controller.cr:#{builtin_read}:")
        builtin_pluck = line_number(dir, "src/controllers/products_controller.cr", "pluck(:title)")
        text.should_not contain("src/controllers/products_controller.cr:#{builtin_pluck}:")
        typed_was = line_number(dir, "src/controllers/products_controller.cr", "price_was")
        text.should_not contain("src/controllers/products_controller.cr:#{typed_was}:")

        expect_upgrade_issue(text, dir, "src/services/report.cr", "total.as(String)", "raw-sql-numeric-values")
        expect_upgrade_issue(text, dir, "src/services/report.cr", "products\").as(String)", "raw-sql-numeric-values")
        expect_upgrade_issue(text, dir, "src/services/report.cr", "value.is_a?(String)", "raw-sql-numeric-values")
        float_line = line_number(dir, "src/services/report.cr", "as: Float64")
        text.should_not contain("src/services/report.cr:#{float_line}:")

        expect_upgrade_issue(text, dir, "src/services/current_legacy.cr", "register_capture", "currentattributes-registration")
        expect_upgrade_issue(text, dir, "src/services/current_legacy.cr", %(register("Current")), "currentattributes-registration")
        expect_upgrade_issue(text, dir, "src/services/current_legacy.cr", "reset_for", "currentattributes-registration")
        expect_upgrade_issue(text, dir, "src/services/current_legacy.cr", "reset_everything!", "currentattributes-registration")

        expect_upgrade_issue(text, dir, "src/services/other_legacy.cr", "class CustomPin < Saci::Importmap::Pin", "value-object-structs")
        expect_upgrade_issue(text, dir, "src/services/other_legacy.cr", %([1]["extra"] = "1"), "routerfind-shared-empty-hash")
        expect_upgrade_issue(text, dir, "src/services/other_legacy.cr", "serializer = :hybrid", "hybrid-cookie-serializer")

        text.should contain("manual item")
      end
    end
  end

  it "--dry-run reports manual items without writing and exits 1" do
    with_upgrade_fixture("manual_app") do |dir|
      Dir.cd(dir) do
        before = Dir.glob("**/*.cr").to_h { |path| {path, File.read(path)} }
        status, text = run_upgrade(["--dry-run"])
        status.should eq(1)
        text.should contain("src/controllers/products_controller.cr:")
        text.should contain("docs/upgrading.md#custom-column-types")
        before.each do |path, content|
          File.read(path).should eq(content)
        end
      end
    end
  end

  it "upgrades a freshly generated 0.13-style app so it compiles against master" do
    root = File.expand_path("..", __DIR__)
    dir = File.join(SPEC_TMP, "upgrade-generated-#{Random.rand(1_000_000_000)}")
    begin
      Saci::CLI::New.create("upgradegen", dir: dir, saci_path: root, skip_shards: true, skip_git: true)
      strip_feature_requires!(dir)
      File.write(File.join(dir, "src", "models", "article.cr"), <<-CRYSTAL)
        class Article < ApplicationRecord
          column id : Int64, primary: true
          column title : String

          has_one_attached :cover

          def self.enqueue(id : Int64) : Nil
            ArticleJob.perform_later({id: id})
          end
        end
        CRYSTAL
      File.write(File.join(dir, "src", "jobs", "article_job.cr"), <<-CRYSTAL)
        class ArticleJob < ApplicationJob
          def perform(payload : JSON::Any) : Nil
          end
        end
        CRYSTAL

      Dir.cd(dir) do
        status, text = run_upgrade
        status.should eq(0)
        text.should contain(%(require "saci/job"))
        text.should contain(%(require "saci/storage"))

        %w(src/upgradegen.cr spec/spec_helper.cr db/migrate.cr).each do |path|
          requires = require_lines(dir, path)
          requires.should contain(%(require "saci"))
          requires.should contain(%(require "saci/job"))
          requires.should contain(%(require "saci/storage"))
          saci_index = requires.index(%(require "saci")).not_nil!
          requires[saci_index + 1].should eq(%(require "saci/job"))
          requires[saci_index + 2].should eq(%(require "saci/storage"))
        end

        compile_app!(dir, "src/upgradegen.cr")
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
