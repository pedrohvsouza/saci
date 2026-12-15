require "spec"
require "file_utils"
require "../src/saci/cli/util"
require "../src/saci/cli/test_command"

private def in_tmp_app(&) : Nil
  dir = File.join(Dir.tempdir, "saci-compile-source-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    Dir.cd(dir) { yield }
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Saci::CLI::Compile do
  it "keeps one source path per key so the compiler cache carries over" do
    Saci::CLI::Compile.source_path("runner").should eq(File.join("tmp", ".saci-runner.cr"))
    Saci::CLI::Compile.source_path("db-db:seed:replant").should eq(File.join("tmp", ".saci-db-db-seed-replant.cr"))
    Saci::CLI::Compile.source_path("runner").should eq(Saci::CLI::Compile.source_path("runner"))
  end

  it "writes the source for the block and removes it afterwards" do
    in_tmp_app do
      seen = nil
      ok = Saci::CLI::Compile.with_source("runner", "puts 1\n") do |path|
        seen = File.read(path)
        path.should eq(File.join("tmp", ".saci-runner.cr"))
        true
      end
      ok.should be_true
      seen.should eq("puts 1\n")
      File.exists?(File.join("tmp", ".saci-runner.cr")).should be_false
    end
  end

  it "removes the source when the block raises" do
    in_tmp_app do
      expect_raises(Exception, "boom") do
        Saci::CLI::Compile.with_source("task", "x") { raise "boom" }
      end
      File.exists?(File.join("tmp", ".saci-task.cr")).should be_false
    end
  end

  it "serializes concurrent users of the same key" do
    in_tmp_app do
      inside = 0
      max_inside = 0
      done = Channel(Nil).new
      2.times do |i|
        spawn do
          # Each fiber takes the lock from its own file descriptor, as two
          # `saci` processes would.
          Saci::CLI::Compile.with_source("runner", "puts #{i}\n") do |path|
            inside += 1
            max_inside = {max_inside, inside}.max
            File.read(path).should eq("puts #{i}\n")
            sleep 20.milliseconds
            inside -= 1
            true
          end
          done.send(nil)
        end
      end
      2.times { done.receive }
      max_inside.should eq(1)
    end
  end
end

describe "Saci::CLI::Compile build cache" do
  it "keeps the fingerprint while the inputs are unchanged" do
    in_tmp_app do
      Dir.mkdir_p("src")
      File.write("src/app.cr", "puts 1\n")
      a = Saci::CLI::Compile.fingerprint("src/app.cr", ["--release"])
      Saci::CLI::Compile.fingerprint("src/app.cr", ["--release"]).should eq(a)
      Saci::CLI::Compile.fingerprint("src/app.cr", [] of String).should_not eq(a)
      Saci::CLI::Compile.fingerprint("src/app.cr", ["--release"], "puts 2\n").should_not eq(a)
    end
  end

  it "changes the fingerprint when an input file changes" do
    in_tmp_app do
      Dir.mkdir_p("src/views")
      File.write("src/app.cr", "puts 1\n")
      File.write("src/views/index.ecr", "hi")
      a = Saci::CLI::Compile.fingerprint("src/app.cr", [] of String)
      File.write("src/views/index.ecr", "hello")
      Saci::CLI::Compile.fingerprint("src/app.cr", [] of String).should_not eq(a)
    end
  end

  it "ignores database files and tmp but watches db sources" do
    in_tmp_app do
      Dir.mkdir_p("db/migrations")
      Dir.mkdir_p("tmp")
      File.write("db/development.sqlite3", "x")
      File.write("db/migrations/1_create.cr", "x")
      File.write("tmp/scratch.cr", "x")
      files = Saci::CLI::Compile.input_files
      files.should contain(File.join("db", "migrations", "1_create.cr"))
      files.should_not contain(File.join("db", "development.sqlite3"))
      files.any?(&.starts_with?("tmp")).should be_false
    end
  end

  it "follows symlinked shards without looping" do
    in_tmp_app do
      Dir.mkdir_p("vendor/dep/src")
      File.write("vendor/dep/src/dep.cr", "x")
      Dir.mkdir_p("lib")
      File.symlink(File.expand_path("vendor/dep"), "lib/dep")
      File.symlink(File.expand_path("vendor/dep"), "vendor/dep/src/loop")
      Saci::CLI::Compile.input_files.should contain(File.join("lib", "dep", "src", "dep.cr"))
    end
  end

  it "prunes older builds of the same key only" do
    in_tmp_app do
      keep = Saci::CLI::Compile.cached_binary_path("db/migrate.cr", "a" * 16)
      old = Saci::CLI::Compile.cached_binary_path("db/migrate.cr", "b" * 16)
      other = Saci::CLI::Compile.cached_binary_path("db/migrate-x.cr", "c" * 16)
      [keep, old, "#{old}.dwarf", other].each { |path| File.write(path, "") }
      Saci::CLI::Compile.prune("db/migrate.cr", keep: keep)
      File.exists?(keep).should be_true
      File.exists?(old).should be_false
      File.exists?("#{old}.dwarf").should be_false
      File.exists?(other).should be_true
    end
  end
end
