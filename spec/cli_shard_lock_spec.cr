require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/cli/util"
require "../src/saci/cli"
require "./support/spec_tmp"

private def shard_lock_yaml(saci_version : String?) : String
  String.build do |io|
    io << "version: 2.0\nshards:\n"
    io << "  db:\n    git: https://github.com/crystal-lang/crystal-db.git\n    version: 0.14.0\n\n"
    if version = saci_version
      io << "  saci:\n    github: pedrohvsouza/saci\n    version: #{version}\n"
    end
  end
end

private def with_version_app(lock : String?, shard_yml : Bool = true, & : String ->)
  dir = File.join(SPEC_TMP, "saci-version-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    File.write(File.join(dir, "shard.yml"), "name: version_app\nversion: 0.1.0\n") if shard_yml
    File.write(File.join(dir, "shard.lock"), lock) if lock
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe "CLI shard.lock version check" do
  it "prints one warning line when the locked saci version differs" do
    with_version_app(shard_lock_yaml("0.11.1")) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.locked_saci_version.should eq("0.11.1")
        warning = Saci::CLI::Util.version_warning
        warning.should_not be_nil
        warning = warning.not_nil!
        warning.should contain("warning:")
        warning.should contain(Saci::VERSION)
        warning.should contain("0.11.1")
        warning.should contain("shard.lock")
        warning.should contain("lib/saci")

        error = IO::Memory.new
        Saci::CLI.run(["version"], error).should eq(0)
        error.to_s.lines.size.should eq(1)
        error.to_s.should contain("0.11.1")
      end
    end
  end

  it "ignores the git build suffix in the locked version" do
    with_version_app(shard_lock_yaml("#{Saci::VERSION}+git.commit.0123abcd")) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.locked_saci_version.should eq(Saci::VERSION)
        Saci::CLI::Util.version_warning.should be_nil
      end
    end
  end

  it "stays quiet when the versions match" do
    with_version_app(shard_lock_yaml(Saci::VERSION)) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.version_warning.should be_nil
        error = IO::Memory.new
        Saci::CLI.run(["version"], error).should eq(0)
        error.to_s.should eq("")
      end
    end
  end

  it "stays quiet without a lock, without an app, or without a saci entry" do
    with_version_app(nil) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.version_warning.should be_nil
      end
    end
    with_version_app(shard_lock_yaml("0.11.1"), shard_yml: false) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.version_warning.should be_nil
      end
    end
    with_version_app(shard_lock_yaml(nil)) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.version_warning.should be_nil
      end
    end
  end

  it "ignores an unreadable lock and accepts a v-prefixed version" do
    with_version_app("not: [valid") do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.version_warning.should be_nil
      end
    end
    with_version_app(shard_lock_yaml("v#{Saci::VERSION}")) do |dir|
      Dir.cd(dir) do
        Saci::CLI::Util.version_warning.should be_nil
      end
    end
  end
end
