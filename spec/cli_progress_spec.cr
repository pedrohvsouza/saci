require "spec"
require "file_utils"
require "../src/saci/cli/util"
require "../src/saci/cli/test_command"

private def with_env(values : Hash(String, String?), &) : Nil
  previous = values.keys.to_h { |key| {key, ENV[key]?} }
  values.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
  begin
    yield
  ensure
    previous.each { |key, value| value ? (ENV[key] = value) : ENV.delete(key) }
  end
end

describe Saci::CLI::Spinner do
  it "prints two plain lines when not animating" do
    io = IO::Memory.new
    ok = Saci::CLI::Spinner.run("Compiling app", "Compiled app", io) { true }
    ok.should be_true
    lines = io.to_s.lines
    lines[0].should eq("Compiling app...")
    lines[1].should match(/\A✓ Compiled app in \d+\.\ds\z/)
  end

  it "reports failure, including when the block raises" do
    io = IO::Memory.new
    Saci::CLI::Spinner.run("Compiling app", "Compiled app", io) { false }.should be_false
    io.to_s.lines.last.should match(/\A✗ Compiling app failed after \d+\.\ds\z/)

    io = IO::Memory.new
    expect_raises(Exception, "boom") do
      Saci::CLI::Spinner.run("Compiling app", "Compiled app", io) { raise "boom" }
    end
    io.to_s.lines.last.should start_with("✗ Compiling app failed")
  end

  it "redraws one line while the block runs, then replaces it with the result" do
    io = IO::Memory.new
    spinner = Saci::CLI::Spinner.new("Compiling app", "Compiled app", io, animate: true, color: false)
    spinner.start
    sleep 200.milliseconds
    spinner.stop(true)
    output = io.to_s
    output.should contain("\r\e[2K⠋ Compiling app… ")
    output.scan("\r\e[2K").size.should be >= 3
    output.should_not contain("Compiling app...")
    output.split("\r\e[2K").last.should match(/\A✓ Compiled app in \d+\.\ds\n\z/)
  end

  it "only animates on a terminal, honoring SACI_SPINNER, CI and TERM=dumb" do
    memory = IO::Memory.new
    with_env({"SACI_SPINNER" => nil, "CI" => nil}) { Saci::CLI::Spinner.animate?(memory).should be_false }
    with_env({"SACI_SPINNER" => "1", "CI" => "true"}) { Saci::CLI::Spinner.animate?(memory).should be_true }
    with_env({"SACI_SPINNER" => "0", "CI" => nil}) { Saci::CLI::Spinner.animate?(STDERR).should be_false }
    with_env({"SACI_SPINNER" => nil, "CI" => "true"}) { Saci::CLI::Spinner.animate?(STDERR).should be_false }
    with_env({"SACI_SPINNER" => nil, "CI" => nil, "TERM" => "dumb"}) { Saci::CLI::Spinner.animate?(STDERR).should be_false }
    with_env({"NO_COLOR" => "1"}) { Saci::CLI::Spinner.color?(STDERR).should be_false }
  end

  it "formats elapsed time" do
    Saci::CLI::Spinner.format_elapsed(4.24.seconds).should eq("4.2s")
    Saci::CLI::Spinner.format_elapsed(67.seconds).should eq("1m 07s")
  end
end

describe "Saci::CLI::Compile linker detection" do
  it "prefers mold over lld on Linux unless opted out or flags already set" do
    with_env({"SACI_LINKER" => nil, "SACI_NO_LLD" => nil}) do
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: true, lld: true).should eq(["--link-flags=-fuse-ld=mold"])
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: true, lld: false).should eq(["--link-flags=-fuse-ld=mold"])
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: false, lld: true).should eq(["--link-flags=-fuse-ld=lld"])
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", lld: true).should eq(["--link-flags=-fuse-ld=lld"])
      Saci::CLI::Compile.default_link_flags(["--release"], platform: "linux", lld: true).should eq(["--link-flags=-fuse-ld=lld"])
      Saci::CLI::Compile.default_link_flags([] of String, platform: "macos", mold: true, lld: true).should be_empty
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: false, lld: false).should be_empty
      Saci::CLI::Compile.default_link_flags(["--link-flags=-Lx"], platform: "linux", mold: true, lld: true).should be_empty
      Saci::CLI::Compile.default_link_flags(["--link-flags", "-Lx"], platform: "linux", mold: true, lld: true).should be_empty
      Saci::CLI::Compile.default_link_flags(["--link-flags=-fuse-ld=gold"], platform: "linux", mold: true, lld: true).should be_empty
    end
    with_env({"SACI_LINKER" => "lld", "SACI_NO_LLD" => nil}) do
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: true, lld: true).should eq(["--link-flags=-fuse-ld=lld"])
    end
    with_env({"SACI_LINKER" => "mold", "SACI_NO_LLD" => nil}) do
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: true, lld: true).should eq(["--link-flags=-fuse-ld=mold"])
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: false, lld: true).should be_empty
    end
    with_env({"SACI_LINKER" => "default", "SACI_NO_LLD" => nil}) do
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: true, lld: true).should be_empty
    end
    with_env({"SACI_LINKER" => nil, "SACI_NO_LLD" => "1"}) do
      Saci::CLI::Compile.default_link_flags([] of String, platform: "linux", mold: true, lld: true).should be_empty
    end
  end

  it "detects mold and ld.lld from PATH" do
    dir = File.join(Dir.tempdir, "saci-linker-#{Process.pid}-#{Random.rand(1_000_000)}")
    Dir.mkdir_p(dir)
    begin
      lld = File.join(dir, "ld.lld")
      File.write(lld, "#!/bin/sh\n")
      File.chmod(lld, 0o755)
      with_env({"PATH" => dir, "SACI_LINKER" => nil, "SACI_NO_LLD" => nil}) do
        Saci::CLI::Compile.mold_available?.should be_false
        Saci::CLI::Compile.lld_available?.should be_true
        Saci::CLI::Compile.default_link_flags.should eq(["--link-flags=-fuse-ld=lld"])
      end

      mold = File.join(dir, "mold")
      File.write(mold, "#!/bin/sh\n")
      File.chmod(mold, 0o755)
      with_env({"PATH" => dir, "SACI_LINKER" => nil, "SACI_NO_LLD" => nil}) do
        Saci::CLI::Compile.mold_available?.should be_true
        Saci::CLI::Compile.default_link_flags.should eq(["--link-flags=-fuse-ld=mold"])
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "passes the detected linker flag to crystal build when available" do
    dir = File.join(Dir.tempdir, "saci-fake-crystal-#{Process.pid}-#{Random.rand(1_000_000)}")
    Dir.mkdir_p(dir)
    args_file = File.join(dir, "args.txt")
    crystal = File.join(dir, "crystal")
    File.write(crystal, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"#{args_file}\"\n")
    File.chmod(crystal, 0o755)
    lld = File.join(dir, "ld.lld")
    File.write(lld, "#!/bin/sh\n")
    File.chmod(lld, 0o755)
    mold = File.join(dir, "mold")
    File.write(mold, "#!/bin/sh\n")
    File.chmod(mold, 0o755)
    begin
      with_env({"PATH" => "#{dir}:#{ENV["PATH"]?}", "SACI_LINKER" => nil, "SACI_NO_LLD" => nil}) do
        Saci::CLI::Compile.build(["-o", File.join(dir, "out"), "src/app.cr"], "app").should be_true
        File.read_lines(args_file).should contain("--link-flags=-fuse-ld=mold")
      end
      with_env({"PATH" => "#{dir}:#{ENV["PATH"]?}", "SACI_LINKER" => "lld", "SACI_NO_LLD" => nil}) do
        Saci::CLI::Compile.build(["-o", File.join(dir, "out"), "src/app.cr"], "app").should be_true
        File.read_lines(args_file).should contain("--link-flags=-fuse-ld=lld")
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "saci test spec selection" do
  it "reads files, directories and file:line like crystal spec" do
    root = File.join(Dir.tempdir, "saci-spec-select-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(File.join(root, "spec", "models"))
    File.write(File.join(root, "spec", "a_spec.cr"), "")
    File.write(File.join(root, "spec", "models", "b_spec.cr"), "require \"../spec_helper\"\n\ndescribe B do\n  it \"x\" { }\nend\n\nSpec.describe C do\nend\n")
    File.write(File.join(root, "spec", "models", "helper.cr"), "")
    begin
      Dir.cd(root) do
        files, locations, options = Saci::CLI::Test.select_specs([] of String)
        files.should eq(["spec/a_spec.cr", "spec/models/b_spec.cr"])
        locations.should be_empty
        options.should be_empty

        files, locations, options = Saci::CLI::Test.select_specs(["spec/models", "spec/a_spec.cr:12", "--error-trace"])
        files.should eq(["spec/models/b_spec.cr", "spec/a_spec.cr"])
        locations.should eq([{"spec/a_spec.cr", "12"}])
        options.should eq(["--error-trace"])

        Saci::CLI::Test.filter_options(["spec/a_spec.cr"], [{"spec/a_spec.cr", "12"}]).should eq(["--location", "spec/a_spec.cr:12"])

        expect_raises(Saci::CLI::Error, /is not a file/) { Saci::CLI::Test.select_specs(["spec/missing_spec.cr"]) }

        # A whole file runs through its top-level groups; a file without
        # any (specs from macros) selects all of its lines.
        Saci::CLI::Test.filter_options(files, locations).should eq([
          "--location", "spec/a_spec.cr:12",
          "--location", "spec/models/b_spec.cr:3",
          "--location", "spec/models/b_spec.cr:7",
        ])
        File.write("spec/a_spec.cr", "{% for x in %w(a b) %}\n{% end %}\n")
        Saci::CLI::Test.filter_options(["spec/a_spec.cr"], [] of {String, String}).should eq([
          "--location", "spec/a_spec.cr:1", "--location", "spec/a_spec.cr:2",
        ])
        Saci::CLI::Test.suite_files(["spec/models/helper.cr"]).should eq(["spec/a_spec.cr", "spec/models/b_spec.cr", "spec/models/helper.cr"])

        runtime, compiler = Saci::CLI::Test.split_options(["--fail-fast", "-e", "saves", "--error-trace", "--order=random", "-Dfoo", "--tag", "slow"])
        runtime.should eq(["--fail-fast", "-e", "saves", "--order=random", "--tag", "slow"])
        compiler.should eq(["--error-trace", "-Dfoo"])

        source = Saci::CLI::Test.runner_source(["spec/a_spec.cr", "spec/models/b_spec.cr"], "tmp")
        source.should eq(%(require "../spec/a_spec.cr"\nrequire "../spec/models/b_spec.cr"\n))
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
