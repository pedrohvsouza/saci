require "yaml"

module Saci
  module CLI
    # File watching + rebuild/restart loop behind `saci serve --watch`.
    #
    # Crystal compiles to a native binary, so hot-reload means: watch source
    # files, rebuild with `crystal build`, restart the child process. Polling
    # (mtime snapshots) keeps this dependency-free and portable.
    #
    # Rebuilds happen while the old server keeps serving: the new binary is
    # compiled to `bin_path.next`, and only moved into place (and the old
    # process stopped) after the build succeeds. A compile error therefore
    # leaves the previous healthy server running.
    module Watch
      alias Snapshot = Hash(String, Time)

      DEFAULT_INTERVAL = 0.5
      DEBOUNCE_QUIET   = 0.5
      KILL_GRACE       = 5.0
      STAGING_SUFFIX   = ".next"

      WATCH_DIRS  = ["src", "db", "config"]
      WATCH_FILES = ["shard.yml", "shard.lock"]
      IGNORE_DIRS = ["tmp", "log", ".git", "lib", ".shards", "bin"]
      IGNORE_RES  = [/\.(db|sqlite3?)(-shm|-wal|-journal)?$/, /\.log$/, /\.tmp$/]
      # Editor swap/backup files and docs never affect the Crystal build.
      NOISE_SUFFIXES = [".swp", ".swo", "~", ".md"]
      GLOB_MATCH     = File::MatchOptions.glob_default | File::MatchOptions::DotFiles

      # `root` is the watched directory the path was found under; ignore
      # rules apply to the part below it, so a path dependency living under
      # e.g. `/tmp/...` or `~/bin/...` is still watched.
      def self.watched?(path : String, root : String? = nil) : Bool
        return false unless File.file?(path)
        rel = root && path.starts_with?(root) ? path[root.size..] : path
        parts = rel.split(File::SEPARATOR)
        return false if parts.any? { |p| IGNORE_DIRS.includes?(p) }
        name = File.basename(path)
        return false if name == ".DS_Store" || name.starts_with?(".#")
        lower = name.downcase
        return false if NOISE_SUFFIXES.any? { |suffix| lower.ends_with?(suffix) }
        IGNORE_RES.none? { |re| re.matches?(path) }
      end

      def self.roots : Array(String)
        dirs = WATCH_DIRS.select { |d| Dir.exists?(d) }
        files = WATCH_FILES.select { |f| File.exists?(f) }
        files += Dir.glob(".env*", match: GLOB_MATCH).select { |f| File.file?(f) }
        dirs + files + path_dependency_roots
      end

      # Source dirs of `path:` dependencies in shard.yml (e.g. a framework
      # checkout developed side by side), so editing them also rebuilds.
      # Only each dependency's `src/` is watched (its specs, lib/ and tmp/
      # are not part of the app build).
      def self.path_dependency_roots(shard_file : String = "shard.yml") : Array(String)
        return [] of String unless File.exists?(shard_file)
        yaml = YAML.parse(File.read(shard_file))
        base = File.dirname(File.expand_path(shard_file))
        found = [] of String
        ["dependencies", "development_dependencies"].each do |section|
          deps = yaml[section]?.try(&.as_h?)
          next if deps.nil?
          deps.each_value do |spec|
            path = spec.as_h?.try(&.[YAML::Any.new("path")]?).try(&.as_s?)
            next if path.nil?
            dir = File.expand_path(path, base)
            src = File.join(dir, "src")
            target = Dir.exists?(src) ? src : dir
            found << target if Dir.exists?(target) && !found.includes?(target)
          end
        end
        found
      rescue YAML::ParseException
        [] of String
      end

      def self.snapshot(paths : Array(String) = roots) : Snapshot
        snap = Snapshot.new
        paths.each do |path|
          if Dir.exists?(path)
            Dir.glob("#{path}/**/*", match: GLOB_MATCH) do |entry|
              next unless watched?(entry, path)
              begin
                snap[entry] = File.info(entry).modification_time
              rescue
                # Deleted mid-scan; ignore.
              end
            end
          elsif watched?(path)
            begin
              snap[path] = File.info(path).modification_time
            rescue
              # Deleted mid-scan; ignore.
            end
          end
        end
        snap
      end

      def self.changed?(old_snapshot : Snapshot, new_snapshot : Snapshot) : Bool
        return true if old_snapshot.size != new_snapshot.size
        old_snapshot.any? { |path, mtime| new_snapshot[path]? != mtime }
      end

      # Paths added, removed or modified between two snapshots, sorted.
      def self.diff_paths(old_snapshot : Snapshot, new_snapshot : Snapshot) : Array(String)
        paths = [] of String
        old_snapshot.each do |path, mtime|
          if new_mtime = new_snapshot[path]?
            paths << path if new_mtime != mtime
          else
            paths << path
          end
        end
        new_snapshot.each_key do |path|
          paths << path unless old_snapshot.has_key?(path)
        end
        paths.sort
      end

      def self.changed_message(paths : Array(String), cwd : String = Dir.current) : String
        displayed = paths.map do |path|
          prefix = cwd.ends_with?(File::SEPARATOR) ? cwd : "#{cwd}#{File::SEPARATOR}"
          path.starts_with?(prefix) ? path[prefix.size..] : path
        end
        shown = if displayed.size <= 3
                  displayed.join(", ")
                else
                  "#{displayed.first(2).join(", ")} (+#{displayed.size - 2} more)"
                end
        "[saci] changed: #{shown} — rebuilding..."
      end

      def self.rebuilt_message(elapsed : Time::Span) : String
        "[saci] rebuilt in #{Spinner.format_elapsed(elapsed)} — restarting"
      end

      def self.staging_path(bin_path : String) : String
        "#{bin_path}#{STAGING_SUFFIX}"
      end

      # Compiles into the fixed staging path without touching `bin_path`.
      # The fixed path lets Crystal reuse its object cache across rebuilds.
      # True when the staging binary is ready to promote.
      def self.build_staging(entry : String, bin_path : String, build_base : Array(String)) : Bool
        staging = staging_path(bin_path)
        Dir.mkdir_p(File.dirname(staging))
        # build_base is [crystal, "build", flags...].
        ok = Compile.build(build_base[2..] + ["-o", staging, entry], entry)
        Compile.remove_binary(staging) unless ok
        ok
      end

      # Atomically moves the staging binary into place.
      def self.promote_binary(bin_path : String) : Nil
        staging = staging_path(bin_path)
        File.rename(staging, bin_path)
        if File.exists?("#{staging}.dwarf")
          File.rename("#{staging}.dwarf", "#{bin_path}.dwarf")
        elsif File.exists?("#{bin_path}.dwarf")
          File.delete?("#{bin_path}.dwarf")
        end
      end

      # Supervises the app in `dir`: rebuilds with `crystal build` into
      # `tmp/` (ignored by the watcher) and restarts the resulting binary.
      # Building (instead of `crystal run`) keeps supervision to a SINGLE
      # child process — `crystal run` spawns the app as a grandchild, which
      # would survive TERM and keep holding the port (stale orphan server).
      # Returns 0 on clean shutdown (INT/TERM).
      def self.serve(entry : String, bin_path : String, env : Hash(String, String), build_base : Array(String),
                     interval : Float64 = DEFAULT_INTERVAL, output : IO = STDOUT,
                     debounce : Float64 = DEBOUNCE_QUIET, trap_signals : Bool = true,
                     stop : (-> Bool)? = nil) : Int32
        shutting_down = false
        if trap_signals
          Signal::INT.trap { shutting_down = true }
          Signal::TERM.trap { shutting_down = true }
        end
        stopped = -> { stop_requested?(shutting_down, stop) }

        Dir.mkdir_p(File.dirname(bin_path))
        baseline = snapshot
        log(output, "[saci] watching #{roots.join(", ")} — Ctrl-C to stop")

        loop do
          break 0 if stopped.call
          unless build_staging(entry, bin_path, build_base)
            break 0 if stopped.call
            log(output, "[saci] build failed — fix errors or save a file to rebuild (Ctrl-C to stop)")
            baseline = wait_for_change(baseline, interval, stopped)
            next
          end
          if stopped.call
            Compile.remove_binary(staging_path(bin_path))
            return 0
          end
          promote_binary(bin_path)
          break 0 if stopped.call

          child = spawn_app(bin_path, env, output)
          running = true
          while running
            outcome = monitor(child, baseline, interval, stopped)

            case outcome
            when :shutdown
              stop(child)
              return 0
            when :died
              stop(child)
              log(output, "[saci] process exited — fix errors or save a file to rebuild (Ctrl-C to stop)")
              baseline = wait_for_change(baseline, interval, stopped)
              running = false
            when :changed
              # Debounce: wait for writes to settle while the old server keeps
              # serving, then confirm against the fresh snapshot.
              sleep debounce.seconds if debounce > 0
              if stopped.call
                stop(child)
                return 0
              end
              fresh = snapshot
              if changed?(baseline, fresh)
                files = diff_paths(baseline, fresh)
                log(output, changed_message(files))
                baseline = fresh
                started = Time.instant
                ok = build_staging(entry, bin_path, build_base)
                elapsed = Time.instant - started
                if stopped.call
                  Compile.remove_binary(staging_path(bin_path)) if ok
                  stop(child)
                  return 0
                end

                if ok
                  log(output, rebuilt_message(elapsed))
                  stop(child)
                  if stopped.call
                    Compile.remove_binary(staging_path(bin_path))
                    return 0
                  end
                  promote_binary(bin_path)
                  child = spawn_app(bin_path, env, output)
                else
                  log(output, "[saci] build failed — keeping the previous server running; fix errors or save a file to rebuild (Ctrl-C to stop)")
                end
              else
                baseline = fresh
              end
            end
          end
        end
        0
      end

      private def self.stop_requested?(shutting_down : Bool, stop : (-> Bool)?) : Bool
        return true if shutting_down
        if callback = stop
          callback.call
        else
          false
        end
      end

      private def self.spawn_app(bin_path : String, env : Hash(String, String), output : IO) : Process
        log(output, "[saci] starting #{bin_path}")
        Process.new(bin_path, env: env, output: STDOUT, error: STDERR)
      end

      private def self.log(output : IO, message : String) : Nil
        output.puts message
        output.flush
      end

      # Blocks until the child dies, files change, or shutdown is requested.
      private def self.monitor(child : Process, baseline : Snapshot, interval : Float64, shutdown_flag : -> Bool) : Symbol
        loop do
          return :shutdown if shutdown_flag.call
          return :died if child.terminated?
          return :changed if changed?(baseline, snapshot)
          sleep interval.seconds
        end
      end

      # Blocks until files change or shutdown is requested. Returns the
      # fresh baseline.
      private def self.wait_for_change(baseline : Snapshot, interval : Float64, shutdown_flag : -> Bool) : Snapshot
        loop do
          return baseline if shutdown_flag.call
          fresh = snapshot
          return fresh if changed?(baseline, fresh)
          sleep interval.seconds
        end
      end

      private def self.stop(child : Process) : Nil
        return if child.terminated?
        begin
          child.terminate
        rescue
          return
        end
        deadline = Time.instant + KILL_GRACE.seconds
        until child.terminated? || Time.instant > deadline
          sleep 0.1.seconds
        end
        begin
          unless child.terminated?
            child.signal(Signal::KILL)
            child.wait
          end
        rescue
        end
      end
    end
  end
end
