require "spec"
require "file_utils"
require "../src/saci/cli"
require "./support/spec_tmp"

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
