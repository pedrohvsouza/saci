require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/cli"
require "./support/spec_tmp"

private def with_dotenv_env(keys : Array(String), values : Hash(String, String) = {} of String => String, &)
  previous = keys.to_h { |key| {key, ENV[key]?} }
  keys.each { |key| ENV.delete(key) }
  values.each { |key, value| ENV[key] = value }
  begin
    yield
  ensure
    previous.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def with_dotenv_dir(& : String ->)
  dir = File.join(SPEC_TMP, "saci-dotenv-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Saci::Dotenv do
  it "parses keys, export, quotes, comments and blank lines" do
    source = [
      "# comment",
      "",
      "KEY=value",
      "export EXPORTED=yes",
      "SPACED = hello world",
      "SINGLE='hello # world'",
      %(DOUBLE="line\\nnext\\t\\"quoted\\" \\\\ slash"),
      "EMPTY=",
      "HASH=value#not-comment",
      "INLINE=value # comment",
      %(DOUBLE_HASH="a # b"),
      %(SPACES="  padded  "),
      %(EXPORT_SPACE=export not-a-prefix),
    ].join("\n")

    parsed = Saci::Dotenv.parse(source)
    parsed["KEY"].should eq("value")
    parsed["EXPORTED"].should eq("yes")
    parsed["SPACED"].should eq("hello world")
    parsed["SINGLE"].should eq("hello # world")
    parsed["DOUBLE"].should eq("line\nnext\t\"quoted\" \\ slash")
    parsed["EMPTY"].should eq("")
    parsed["HASH"].should eq("value#not-comment")
    parsed["INLINE"].should eq("value")
    parsed["DOUBLE_HASH"].should eq("a # b")
    parsed["SPACES"].should eq("  padded  ")
    parsed["EXPORT_SPACE"].should eq("export not-a-prefix")
  end

  it "handles CRLF, quoted multiline values and values containing =" do
    parsed = Saci::Dotenv.parse("A=one=two\r\nB=\"first\nsecond\"\r\nC='x' # tail\r\n")
    parsed["A"].should eq("one=two")
    parsed["B"].should eq("first\nsecond")
    parsed["C"].should eq("x")
  end

  it "rejects malformed lines with the line number" do
    ex = expect_raises(Saci::Dotenv::ParseError) { Saci::Dotenv.parse("GOOD=1\nNOT VALID\n") }
    ex.message.not_nil!.should contain("line 2")
  end

  it "loads .env then .env.<APP_ENV>, with real ENV winning" do
    keys = ["SACI_DOTENV_SPEC_BASE", "SACI_DOTENV_SPEC_ENV", "SACI_DOTENV_SPEC_DEV",
            "SACI_DOTENV_SPEC_OVERRIDE", "SACI_DOTENV_SPEC_REAL"]
    with_dotenv_dir do |dir|
      File.write(File.join(dir, ".env"), <<-ENV)
      SACI_DOTENV_SPEC_BASE=base
      SACI_DOTENV_SPEC_OVERRIDE=base-value
      SACI_DOTENV_SPEC_REAL=from-file
      ENV
      File.write(File.join(dir, ".env.test"), <<-ENV)
      SACI_DOTENV_SPEC_ENV=env-value
      SACI_DOTENV_SPEC_OVERRIDE=env-value
      SACI_DOTENV_SPEC_REAL=from-test-file
      ENV
      File.write(File.join(dir, ".env.development"), "SACI_DOTENV_SPEC_DEV=dev-value\n")

      with_dotenv_env(keys, {"SACI_DOTENV_SPEC_REAL" => "real-value"}) do
        loaded = Saci::Dotenv.load!(root: dir, env: "test")
        ENV["SACI_DOTENV_SPEC_BASE"].should eq("base")
        ENV["SACI_DOTENV_SPEC_ENV"].should eq("env-value")
        ENV["SACI_DOTENV_SPEC_OVERRIDE"].should eq("env-value")
        ENV["SACI_DOTENV_SPEC_REAL"].should eq("real-value")
        ENV["SACI_DOTENV_SPEC_DEV"]?.should be_nil
        loaded["SACI_DOTENV_SPEC_BASE"].should eq("base")
        loaded["SACI_DOTENV_SPEC_ENV"].should eq("env-value")
        loaded["SACI_DOTENV_SPEC_REAL"]?.should be_nil

        loaded = Saci::Dotenv.load!(root: dir, env: "development")
        ENV["SACI_DOTENV_SPEC_DEV"].should eq("dev-value")
        ENV["SACI_DOTENV_SPEC_ENV"]?.should be_nil
        loaded["SACI_DOTENV_SPEC_DEV"].should eq("dev-value")
      end
    end
  end

  it "ignores .env files in production and staging" do
    keys = ["SACI_DOTENV_SPEC_PROD", "SACI_DOTENV_SPEC_STAGING"]
    with_dotenv_dir do |dir|
      File.write(File.join(dir, ".env"), "SACI_DOTENV_SPEC_PROD=loaded\nSACI_DOTENV_SPEC_STAGING=loaded\n")
      File.write(File.join(dir, ".env.production"), "SACI_DOTENV_SPEC_PROD=prod\n")
      with_dotenv_env(keys) do
        Saci::Dotenv.load!(root: dir, env: "production").should be_empty
        ENV["SACI_DOTENV_SPEC_PROD"]?.should be_nil
        Saci::Dotenv.load!(root: dir, env: "staging").should be_empty
        ENV["SACI_DOTENV_SPEC_STAGING"]?.should be_nil
      end
    end
  end

  it "does nothing when the files are missing or loads a single file" do
    keys = ["SACI_DOTENV_SPEC_ONE"]
    with_dotenv_dir do |dir|
      with_dotenv_env(keys) do
        Saci::Dotenv.load!(root: dir, env: "development").should be_empty
        File.write(File.join(dir, "custom.env"), "SACI_DOTENV_SPEC_ONE=custom\n")
        values = Saci::Dotenv.load_file(File.join(dir, "custom.env"))
        values["SACI_DOTENV_SPEC_ONE"].should eq("custom")
        ENV["SACI_DOTENV_SPEC_ONE"].should eq("custom")
        ENV["SACI_DOTENV_SPEC_ONE"] = "real"
        Saci::Dotenv.load_file(File.join(dir, "custom.env"))
        ENV["SACI_DOTENV_SPEC_ONE"].should eq("real")
        Saci::Dotenv.load_file(File.join(dir, "custom.env"), overwrite: true)
        ENV["SACI_DOTENV_SPEC_ONE"].should eq("custom")
      end
    end
  end

  it "makes .env values available to CLI config and db tasks" do
    keys = ["SACI_DOTENV_CLI_DB", "SACI_DOTENV_CLI_REAL"]
    with_dotenv_dir do |dir|
      Dir.mkdir_p(File.join(dir, "db"))
      Dir.mkdir_p(File.join(dir, "config"))
      File.write(File.join(dir, "shard.yml"), "name: dotenv_cli_app\nversion: 0.1.0\n")
      File.write(File.join(dir, "db", "migrate.cr"), "# runner placeholder\n")
      File.write(File.join(dir, "config", "database.yml"), <<-YAML)
      development:
        adapter: sqlite3
        database: <%= ENV.fetch("SACI_DOTENV_CLI_DB", "./db/default.db") %>
      YAML
      File.write(File.join(dir, ".env"), "SACI_DOTENV_CLI_DB=./db/from_dotenv.db\nSACI_DOTENV_CLI_REAL=file\n")
      File.write(File.join(dir, ".env.development"), "SACI_DOTENV_CLI_REAL=development\n")

      Dir.cd(dir) do
        with_dotenv_env(keys) do
          Saci::CLI.run(["db:create"], IO::Memory.new).should eq(0)
          File.exists?(File.join(dir, "db", "from_dotenv.db")).should be_true

          File.delete(File.join(dir, "db", "from_dotenv.db"))
          ENV["SACI_DOTENV_CLI_DB"] = "./db/from_real_env.db"
          Saci::CLI.run(["db:create"], IO::Memory.new).should eq(0)
          File.exists?(File.join(dir, "db", "from_real_env.db")).should be_true
        end
      end
    end
  end
end
