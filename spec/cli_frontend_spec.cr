require "spec"
require "file_utils"
require "../src/saci/cli"
require "./support/spec_tmp"

# Runs the block with a temporary directory and a fake `npm` first in PATH
# (the caller writes the executable at the yielded path before using it).
private def with_fake_npm(& : String, String ->) : Nil
  root = File.join(SPEC_TMP, "cli-frontend-npm-#{Random.rand(1_000_000)}")
  bin = File.join(root, "bin")
  Dir.mkdir_p(bin)
  npm = File.join(bin, "npm")
  previous_path = ENV["PATH"]?
  ENV["PATH"] = "#{bin}:#{previous_path}"
  begin
    yield root, npm
  ensure
    if previous_path
      ENV["PATH"] = previous_path
    else
      ENV.delete("PATH")
    end
    FileUtils.rm_rf(root)
  end
end

describe Saci::CLI::Frontend do
  it "detects a frontend package and its scripts" do
    dir = File.join(SPEC_TMP, "cli-frontend")
    FileUtils.rm_rf(dir)
    Dir.mkdir_p(dir)
    Saci::CLI::Frontend.present?(dir).should be_false
    Saci::CLI::Frontend.script?("watch", dir).should be_false
    File.write(File.join(dir, "package.json"), %({"scripts": {"build": "vite build"}}))
    Saci::CLI::Frontend.present?(dir).should be_true
    Saci::CLI::Frontend.script?("build", dir).should be_true
    Saci::CLI::Frontend.script?("watch", dir).should be_false
    Saci::CLI::Frontend.spawn_watch(dir).should be_nil
    File.write(File.join(dir, "package.json"), "{not json")
    Saci::CLI::Frontend.script?("build", dir).should be_false
  ensure
    FileUtils.rm_rf(dir.not_nil!) if dir
  end
end

describe Saci::CLI::Serve do
  it "builds frontend/ when present before serving" do
    with_fake_npm do |root, npm|
      dir = File.join(root, "frontend")
      Dir.mkdir_p(File.join(dir, "node_modules"))
      File.write(File.join(dir, "package.json"), %({"scripts": {"build": "vite build"}}))
      log = File.join(root, "npm.log")
      File.write(npm, "#!/bin/sh\necho \"$@\" >> \"#{log}\"\nexit 0\n")
      File.chmod(npm, 0o755)

      Saci::CLI::Serve.build_frontend_if_present(dir).should be_true
      File.read(log).strip.should eq("run build")
    end
  end

  it "is a no-op when frontend/ is absent" do
    with_fake_npm do |root, npm|
      marker = File.join(root, "npm-called")
      File.write(npm, "#!/bin/sh\ntouch \"#{marker}\"\nexit 0\n")
      File.chmod(npm, 0o755)

      Saci::CLI::Serve.build_frontend_if_present(File.join(root, "frontend")).should be_true
      File.exists?(marker).should be_false
    end
  end

  it "aborts when the frontend build fails" do
    with_fake_npm do |root, npm|
      dir = File.join(root, "frontend")
      Dir.mkdir_p(File.join(dir, "node_modules"))
      File.write(File.join(dir, "package.json"), %({"scripts": {"build": "exit 1"}}))
      File.write(npm, "#!/bin/sh\necho \"boom\" >&2\nexit 1\n")
      File.chmod(npm, 0o755)
      error = IO::Memory.new

      Saci::CLI::Serve.build_frontend_if_present(dir, error).should be_false
      error.to_s.should contain("npm run build failed")
    end
  end
end
