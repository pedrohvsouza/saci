require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/cli/util"
require "../src/saci/cli/watch"
require "./support/spec_tmp"

def with_watch_dir(& : String ->) : Nil
  dir = File.join(SPEC_TMP, "saci-watch-#{Random.rand(1_000_000)}")
  begin
    Dir.mkdir_p(File.join(dir, "src"))
    Dir.mkdir_p(File.join(dir, "db"))
    File.write(File.join(dir, "src", "app.cr"), "puts 1\n")
    File.write(File.join(dir, "db", "app.db"), "binary")
    File.write(File.join(dir, "shard.yml"), "name: x\n")
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Saci::CLI::Watch do
  it "snapshots source files but ignores databases and tooling dirs" do
    with_watch_dir do |dir|
      Dir.cd(dir) do
        snap = Saci::CLI::Watch.snapshot
        snap.has_key?("src/app.cr").should be_true
        snap.has_key?("shard.yml").should be_true
        snap.has_key?("db/app.db").should be_false
      end
    end
  end

  it "ignores log files and tmp/git/lib dirs" do
    with_watch_dir do |dir|
      Dir.cd(dir) do
        Dir.mkdir_p("tmp")
        Dir.mkdir_p("log")
        Dir.mkdir_p("lib/dep")
        File.write("tmp/cache.tmp", "x")
        File.write("log/app.log", "x")
        File.write("lib/dep/a.cr", "x")
        File.write("db/app.db-wal", "x")
        File.write("db/app.db-shm", "x")
        File.write("db/app.sqlite3", "x")
        File.write("db/app.sqlite3-journal", "x")
        snap = Saci::CLI::Watch.snapshot
        snap.has_key?("tmp/cache.tmp").should be_false
        snap.has_key?("log/app.log").should be_false
        snap.has_key?("lib/dep/a.cr").should be_false
        snap.has_key?("db/app.db-wal").should be_false
        snap.has_key?("db/app.db-shm").should be_false
        snap.has_key?("db/app.sqlite3").should be_false
        snap.has_key?("db/app.sqlite3-journal").should be_false
      end
    end
  end

  it "detects modifications, additions and removals" do
    with_watch_dir do |dir|
      Dir.cd(dir) do
        before = Saci::CLI::Watch.snapshot
        Saci::CLI::Watch.changed?(before, Saci::CLI::Watch.snapshot).should be_false

        File.write("src/app.cr", "puts 2\n")
        Saci::CLI::Watch.changed?(before, Saci::CLI::Watch.snapshot).should be_true

        File.write("src/new.cr", "x\n")
        Saci::CLI::Watch.changed?(before, Saci::CLI::Watch.snapshot).should be_true

        File.delete("src/app.cr")
        after = Saci::CLI::Watch.snapshot
        Saci::CLI::Watch.changed?(before, after).should be_true
        Saci::CLI::Watch.changed?(after, after.dup).should be_false
      end
    end
  end

  it "ignores database writes" do
    with_watch_dir do |dir|
      Dir.cd(dir) do
        before = Saci::CLI::Watch.snapshot
        File.write("db/app.db", "binary-CHANGED")
        Saci::CLI::Watch.changed?(before, Saci::CLI::Watch.snapshot).should be_false
      end
    end
  end

  it "watches the src/ of path dependencies declared in shard.yml" do
    with_watch_dir do |dir|
      framework = File.join(dir, "vendor-fw")
      Dir.mkdir_p(File.join(framework, "src", "fw"))
      Dir.mkdir_p(File.join(framework, "spec"))
      File.write(File.join(framework, "src", "fw", "core.cr"), "module Fw; end\n")
      File.write(File.join(framework, "spec", "core_spec.cr"), "x\n")
      app = File.join(dir, "app")
      Dir.mkdir_p(File.join(app, "src"))
      File.write(File.join(app, "src", "app.cr"), "puts 1\n")
      File.write(File.join(app, "shard.yml"), <<-YAML)
        name: app
        dependencies:
          fw:
            path: ../vendor-fw
          pg:
            github: will/crystal-pg
        development_dependencies:
          missing:
            path: ../nope
        YAML

      Dir.cd(app) do
        roots = Saci::CLI::Watch.path_dependency_roots
        roots.size.should eq(1)
        roots.first.should end_with("vendor-fw/src")

        before = Saci::CLI::Watch.snapshot
        before.keys.any?(&.ends_with?("vendor-fw/src/fw/core.cr")).should be_true
        before.keys.any?(&.ends_with?("core_spec.cr")).should be_false

        File.write(File.join(framework, "src", "fw", "core.cr"), "module Fw; X = 1; end\n")
        Saci::CLI::Watch.changed?(before, Saci::CLI::Watch.snapshot).should be_true
      end
    end
  end

  it "keeps watching a dependency that lives under an ignored dir name" do
    with_watch_dir do |dir|
      fw = File.join(dir, "tmp", "fw")
      Dir.mkdir_p(File.join(fw, "src"))
      File.write(File.join(fw, "src", "a.cr"), "x\n")
      File.write(File.join(dir, "shard.yml"), "name: x\ndependencies:\n  fw:\n    path: tmp/fw\n")
      Dir.cd(dir) do
        Saci::CLI::Watch.snapshot.keys.any?(&.ends_with?("tmp/fw/src/a.cr")).should be_true
        File.write("tmp/cache.tmp", "x")
        Saci::CLI::Watch.snapshot.has_key?("tmp/cache.tmp").should be_false
      end
    end
  end

  it "ignores editor noise and docs but keeps source, config and env files" do
    with_watch_dir do |dir|
      Dir.cd(dir) do
        %w[src/app.cr.swp src/app.swo src/app.cr~ src/.#app.cr src/notes.md].each do |path|
          File.write(path, "noise")
          Saci::CLI::Watch.watched?(path).should be_false
        end
        File.write(".DS_Store", "noise")
        Saci::CLI::Watch.watched?(".DS_Store").should be_false

        %w[src/app.cr config/app.yml config/app.yaml config/app.json db/schema.sql
          src/app.ecr src/app.css src/app.js .env config/.env.local].each do |path|
          Dir.mkdir_p(File.dirname(path))
          File.write(path, "kept")
          Saci::CLI::Watch.watched?(path).should be_true
        end

        # .env files in the app root are part of the watched roots.
        Saci::CLI::Watch.roots.should contain(".env")
        snap = Saci::CLI::Watch.snapshot
        snap.has_key?("src/notes.md").should be_false
        snap.has_key?("src/app.cr").should be_true
        snap.has_key?(".env").should be_true
      end
    end
  end

  it "reports changed, added and removed paths" do
    base = Time.utc(2026, 1, 1, 0, 0, 0)
    old_snapshot = {"src/a.cr" => base, "src/b.cr" => base, "config/x.yml" => base}
    new_snapshot = {"src/a.cr" => base + 1.second, "src/b.cr" => base, "src/c.cr" => base}
    Saci::CLI::Watch.diff_paths(old_snapshot, new_snapshot).should eq([
      "config/x.yml", "src/a.cr", "src/c.cr",
    ])
    Saci::CLI::Watch.diff_paths(old_snapshot, old_snapshot).should be_empty
  end

  it "formats change and rebuild log lines" do
    Saci::CLI::Watch.changed_message(["/app/src/posts_controller.cr"], cwd: "/app").should eq(
      "[saci] changed: src/posts_controller.cr — rebuilding..."
    )
    Saci::CLI::Watch.changed_message(["src/a.cr", "src/b.cr", "src/c.cr", "src/d.cr"], cwd: "/app").should eq(
      "[saci] changed: src/a.cr, src/b.cr (+2 more) — rebuilding..."
    )
    Saci::CLI::Watch.rebuilt_message(1.4.seconds).should eq("[saci] rebuilt in 1.4s — restarting")
  end

  it "builds into staging and keeps the previous binary and process on failure" do
    root = File.join(SPEC_TMP, "saci-watch-build-#{Random.rand(1_000_000)}")
    tool = File.join(root, "tool")
    app = File.join(root, "app")
    previous_path = ENV["PATH"]?
    previous_no_lld = ENV["SACI_NO_LLD"]?
    previous_spinner = ENV["SACI_SPINNER"]?
    old_proc = nil
    begin
      Dir.mkdir_p(File.join(app, "src"))
      Dir.mkdir_p(tool)
      File.write(File.join(app, "shard.yml"), "name: watch_build\n")
      File.write(File.join(app, "src", "app.cr"), "puts 1\n")
      fail_flag = File.join(root, "fail")
      version = File.join(root, "version")
      File.write(version, "one\n")
      File.write(File.join(tool, "crystal"), <<-SH)
        #!/bin/sh
        out=""
        while [ $# -gt 0 ]; do
          if [ "$1" = "-o" ]; then shift; out="$1"; fi
          shift
        done
        if [ -f "#{fail_flag}" ]; then
          echo "syntax error: pick a lane" >&2
          exit 1
        fi
        if [ -n "$out" ]; then
          cp "#{version}" "$out"
        fi
        exit 0
        SH
      File.chmod(File.join(tool, "crystal"), 0o755)
      ENV["PATH"] = "#{tool}:#{ENV["PATH"]?}"
      ENV["SACI_NO_LLD"] = "1"
      ENV["SACI_SPINNER"] = "0"

      Dir.cd(app) do
        bin_path = File.join("tmp", "app-bin")
        Dir.mkdir_p("tmp")
        File.write(bin_path, "old\0binary")
        old_proc = Process.new("sleep", ["30"])

        File.write(fail_flag, "1")
        Saci::CLI::Watch.build_staging("src/app.cr", bin_path, ["crystal", "build"]).should be_false
        File.read(bin_path).should eq("old\0binary")
        old_proc.terminated?.should be_false
        File.exists?(Saci::CLI::Watch.staging_path(bin_path)).should be_false

        File.delete(fail_flag)
        Saci::CLI::Watch.build_staging("src/app.cr", bin_path, ["crystal", "build"]).should be_true
        File.read(bin_path).should eq("old\0binary")
        old_proc.terminated?.should be_false
        File.exists?(Saci::CLI::Watch.staging_path(bin_path)).should be_true
        File.read(Saci::CLI::Watch.staging_path(bin_path)).should eq("one\n")

        Saci::CLI::Watch.promote_binary(bin_path)
        File.read(bin_path).should eq("one\n")
        File.exists?(Saci::CLI::Watch.staging_path(bin_path)).should be_false
        old_proc.terminated?.should be_false
      end
    ensure
      if proc = old_proc
        begin
          proc.terminate unless proc.terminated?
          proc.wait
        rescue
        end
      end
      previous_path ? (ENV["PATH"] = previous_path) : ENV.delete("PATH")
      previous_no_lld ? (ENV["SACI_NO_LLD"] = previous_no_lld) : ENV.delete("SACI_NO_LLD")
      previous_spinner ? (ENV["SACI_SPINNER"] = previous_spinner) : ENV.delete("SACI_SPINNER")
      FileUtils.rm_rf(root)
    end
  end

  it "keeps the old server running through a failed rebuild and restarts on the next good save" do
    root = File.join(SPEC_TMP, "saci-watch-serve-#{Random.rand(1_000_000)}")
    tool = File.join(root, "tool")
    app = File.join(root, "app")
    events = File.join(root, "events")
    builds = File.join(root, "builds")
    fail_flag = File.join(root, "fail")
    previous_path = ENV["PATH"]?
    previous_no_lld = ENV["SACI_NO_LLD"]?
    previous_spinner = ENV["SACI_SPINNER"]?
    stop = false
    finished = false
    done = Channel(Int32).new(1)
    output = IO::Memory.new
    begin
      Dir.mkdir_p(File.join(app, "src"))
      Dir.mkdir_p(tool)
      File.write(File.join(app, "shard.yml"), "name: watch_serve\n")
      File.write(File.join(app, "src", "app.cr"), "puts 1\n")
      File.write(File.join(tool, "crystal"), <<-SH)
        #!/bin/sh
        out=""
        while [ $# -gt 0 ]; do
          if [ "$1" = "-o" ]; then shift; out="$1"; fi
          shift
        done
        if [ -f "#{fail_flag}" ]; then
          echo "FAIL" >> "#{builds}"
          echo "syntax error: boom" >&2
          exit 1
        fi
        echo "OK" >> "#{builds}"
        if [ -n "$out" ]; then
          cat > "$out" <<EOF
        #!/bin/sh
        echo "BOOT \\$\\$" >> "#{events}"
        trap 'echo "STOP \\$\\$" >> "#{events}"; exit 0' TERM
        while :; do /bin/sleep 0.05; done
        EOF
          chmod +x "$out"
        fi
        exit 0
        SH
      File.chmod(File.join(tool, "crystal"), 0o755)
      ENV["PATH"] = "#{tool}:#{ENV["PATH"]?}"
      ENV["SACI_NO_LLD"] = "1"
      ENV["SACI_SPINNER"] = "0"

      Dir.cd(app) do
        bin_path = File.join("tmp", "app-bin")
        spawn do
          code = Saci::CLI::Watch.serve("src/app.cr", bin_path, {"PORT" => "0"}, ["crystal", "build"],
            interval: 0.01, output: output, debounce: 0.01, trap_signals: false, stop: -> { stop })
          done.send(code)
        end

        wait_for_watch { File.exists?(events) && File.read(events).includes?("BOOT") }

        File.write(fail_flag, "1")
        File.write("src/app.cr", "puts 2\n")
        wait_for_watch { File.exists?(builds) && File.read(builds).lines.size >= 2 }
        wait_for_watch { output.to_s.includes?("build failed — keeping the previous server running") }

        events_after_failure = File.read(events)
        events_after_failure.scan("BOOT").size.should eq(1)
        events_after_failure.should_not contain("STOP")
        File.exists?(bin_path).should be_true
        File.exists?(Saci::CLI::Watch.staging_path(bin_path)).should be_false
        output.to_s.should contain("[saci] changed: src/app.cr — rebuilding...")

        File.delete(fail_flag)
        File.write("src/app.cr", "puts 3\n")
        wait_for_watch do
          File.exists?(events) && File.read(events).scan("BOOT").size >= 2 && File.read(builds).lines.size >= 3
        end
        wait_for_watch { output.to_s.includes?("rebuilt in") && output.to_s.scan("[saci] starting").size >= 2 }
        final_events = File.read(events)
        final_events.index("STOP").not_nil!.should be < final_events.rindex("BOOT").not_nil!

        stop = true
        code = wait_for_watch_channel(done)
        finished = true
        code.should eq(0)
      end
    ensure
      stop = true
      unless finished
        begin
          select
          when done.receive
          when timeout(2.seconds)
          end
        rescue
        end
      end
      previous_path ? (ENV["PATH"] = previous_path) : ENV.delete("PATH")
      previous_no_lld ? (ENV["SACI_NO_LLD"] = previous_no_lld) : ENV.delete("SACI_NO_LLD")
      previous_spinner ? (ENV["SACI_SPINNER"] = previous_spinner) : ENV.delete("SACI_SPINNER")
      FileUtils.rm_rf(root)
    end
  end
end

private def wait_for_watch(timeout : Time::Span = 8.seconds, & : -> Bool) : Nil
  deadline = Time.instant + timeout
  until yield
    raise "timed out waiting for watch change" if Time.instant > deadline
    sleep 0.02.seconds
  end
end

private def wait_for_watch_channel(channel : Channel(Int32), timeout : Time::Span = 8.seconds) : Int32
  select
  when code = channel.receive
    code
  when timeout(timeout)
    raise "timed out waiting for watch loop to stop"
  end
end
