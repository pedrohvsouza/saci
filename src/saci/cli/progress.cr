require "colorize"
require "digest/sha256"

module Saci
  module CLI
    # Progress line for slow steps (compiling the app, migrations, specs):
    #
    # ```text
    # ⠹ Compiling phvsz… 4.2s
    # ✓ Compiled phvsz in 11.8s
    # ```
    #
    # It animates on STDERR only when that is a terminal, so pipes, CI logs
    # and files get two plain lines (`Compiling phvsz...` and the result).
    # `SACI_SPINNER=0` turns the animation off, `SACI_SPINNER=1` forces it;
    # `NO_COLOR` drops the colors.
    class Spinner
      FRAMES   = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
      INTERVAL = 80.milliseconds

      def self.animate?(io : IO = STDERR) : Bool
        case ENV["SACI_SPINNER"]?.try(&.downcase)
        when "1", "true", "always" then return true
        when "0", "false", "never" then return false
        end
        return false if ENV["CI"]?.presence || ENV["TERM"]? == "dumb"
        io.is_a?(IO::FileDescriptor) && io.tty?
      end

      def self.color?(io : IO = STDERR) : Bool
        return false if ENV["NO_COLOR"]?.presence
        io.is_a?(IO::FileDescriptor) && io.tty?
      end

      # "4.2s", or "1m 07s" past a minute.
      def self.format_elapsed(span : Time::Span) : String
        seconds = span.total_seconds
        return "%.1fs" % seconds if seconds < 60
        minutes = (seconds // 60).to_i
        "#{minutes}m #{"%02d" % (seconds - minutes * 60).to_i}s"
      end

      # Shows the spinner while the block runs. The block's truthiness
      # picks the final line: `✓ <done> in 1.2s` or `✗ <label> failed after 1.2s`.
      def self.run(label : String, done : String, io : IO = STDERR, & : -> Bool) : Bool
        spinner = new(label, done, io)
        spinner.start
        ok = false
        begin
          ok = yield
        ensure
          spinner.stop(ok)
        end
        ok
      end

      getter label : String

      @started : Time::Instant? = nil
      @running = false
      @finished : Channel(Nil)? = nil

      def initialize(@label : String, @done : String, @io : IO = STDERR,
                     @animate : Bool = Spinner.animate?(io), @color : Bool = Spinner.color?(io))
      end

      def start : self
        @started = Time.instant
        if @animate
          @running = true
          finished = Channel(Nil).new(1)
          @finished = finished
          spawn(name: "saci-spinner") do
            frame = 0
            while @running
              @io << "\r\e[2K" << paint(FRAMES[frame % FRAMES.size], :cyan) << ' ' << @label << "… " << paint(elapsed, :dark_gray)
              @io.flush
              frame += 1
              sleep INTERVAL
            end
            finished.send(nil)
          end
        else
          @io.puts "#{@label}..."
          @io.flush
        end
        self
      end

      def stop(success : Bool) : Nil
        if @animate && @running
          @running = false
          @finished.try(&.receive)
          @io << "\r\e[2K"
        end
        if success
          @io.puts "#{paint("✓", :green)} #{@done} #{paint("in #{elapsed}", :dark_gray)}"
        else
          @io.puts "#{paint("✗", :red)} #{@label} failed #{paint("after #{elapsed}", :dark_gray)}"
        end
        @io.flush
      end

      private def elapsed : String
        started = @started
        started ? Spinner.format_elapsed(Time.instant - started) : "0.0s"
      end

      private def paint(text : String, color : Symbol) : String
        return text unless @color
        case color
        when :green     then text.colorize(:green).to_s
        when :red       then text.colorize(:red).to_s
        when :cyan      then text.colorize(:cyan).to_s
        when :dark_gray then text.colorize(:dark_gray).to_s
        else                 text
        end
      end
    end

    # Compiles with `crystal build` behind a `Spinner`, then runs the
    # binary. `crystal run` compiles and runs in one process, so it gives no
    # moment to stop a spinner before the program's own output starts.
    # Compiler output (warnings, errors) is captured during the build and
    # printed once the progress line is done.
    #
    # Builds are cached: Crystal type-checks the whole program on every
    # build (its own cache only covers codegen), so even an unchanged app
    # costs the full compile. `cached_binary` keys each binary by a
    # fingerprint of everything that can end up in it (the compiler and its
    # env, the flags, the entry and the size + mtime of the app's and its
    # shards' files) and skips `crystal build` when one already matches.
    # Binaries live in `tmp/.saci-bin`, one per command; `SACI_BUILD_CACHE=0`
    # turns the cache off.
    module Compile
      BIN_DIR = File.join("tmp", ".saci-bin")

      CACHE_ENV = "SACI_BUILD_CACHE"

      # Walked whole (sources, ECR views, `read_file` assets), following
      # symlinks: a `path:` shard in lib/ is a symlink to its checkout.
      INPUT_DIRS = {"src", "config", "lib", "script", "app"}
      # db/ also holds database files that change on every migration, so
      # only its Crystal sources count.
      CODE_DIRS       = {"db"}
      CODE_EXTENSIONS = {".cr", ".ecr"}
      INPUT_FILES     = {"shard.yml", "shard.lock"}
      SKIPPED_DIRS    = {".git", "tmp", "node_modules", "log", "bin", "spec", "docs", "examples"}

      @@crystal_env : String?

      PLATFORM = {% if flag?(:linux) %} "linux" {% else %} "other" {% end %}

      def self.cache? : Bool
        ENV[CACHE_ENV]? != "0"
      end

      def self.mold_available? : Bool
        !Process.find_executable("mold").nil?
      end

      def self.lld_available? : Bool
        !Process.find_executable("ld.lld").nil?
      end

      # Linker flags appended to `crystal build` when the caller did not pick
      # one. On Linux, prefers `mold` when installed and falls back to `ld.lld`;
      # both noticeably shorten link times compared to GNU `ld`.
      # `SACI_LINKER=mold|lld|default` selects explicitly, `SACI_NO_LLD=1`
      # disables automatic linker selection, and an explicit `--link-flags` in
      # `existing_flags` always wins.
      def self.default_link_flags(existing_flags : Array(String) = [] of String,
                                  platform : String = PLATFORM,
                                  lld : Bool? = nil,
                                  mold : Bool? = nil) : Array(String)
        return [] of String unless platform == "linux"
        linker = ENV["SACI_LINKER"]?
        return [] of String if linker == "default" || ENV["SACI_NO_LLD"]? == "1"
        return [] of String if existing_flags.any? { |flag| flag == "--link-flags" || flag.starts_with?("--link-flags=") }

        case linker
        when "mold"
          has_mold = mold.nil? ? mold_available? : mold
          return has_mold ? ["--link-flags=-fuse-ld=mold"] : [] of String
        when "lld"
          has_lld = lld.nil? ? lld_available? : lld
          return has_lld ? ["--link-flags=-fuse-ld=lld"] : [] of String
        end

        has_mold = if !mold.nil?
                     mold
                   elsif !lld.nil?
                     false
                   else
                     mold_available?
                   end
        return ["--link-flags=-fuse-ld=mold"] if has_mold

        has_lld = lld.nil? ? lld_available? : lld
        return ["--link-flags=-fuse-ld=lld"] if has_lld

        [] of String
      end

      # `crystal build <args>`; true when it succeeded. Automatically uses
      # `lld` when available (see `default_link_flags`).
      def self.build(args : Array(String), name : String) : Bool
        crystal = Util.crystal_bin!
        full_args = default_link_flags(args) + args
        log = IO::Memory.new
        ok = Spinner.run("Compiling #{name}", "Compiled #{name}") do
          Process.run(crystal, args: ["build"] + full_args, output: log, error: log).success?
        end
        unless log.empty?
          STDERR.print(log.to_s)
          STDERR.flush
        end
        ok
      end

      # Path of a binary of `entry` built with `flags`, compiling only when
      # no cached binary matches the current inputs. With `source`, `entry`
      # is generated: the source is written to `source_path(key)` for the
      # build (see `run_source`). Nil when the build failed. Without the
      # cache the binary is a throwaway the caller removes.
      def self.cached_binary(entry : String, flags : Array(String), name : String,
                             key : String = entry, source : String? = nil) : String?
        unless cache?
          bin = transient_binary_path(key)
          return compile_to(bin, entry, flags, name, key, source) ? bin : nil
        end
        bin = cached_binary_path(key, fingerprint(entry, flags, source))
        if File.exists?(bin)
          reuse_notice(name)
          return bin
        end
        tmp = "#{bin}.tmp-#{Process.pid}"
        unless compile_to(tmp, entry, flags, name, key, source)
          remove_binary(tmp)
          return nil
        end
        File.rename(tmp, bin)
        File.rename("#{tmp}.dwarf", "#{bin}.dwarf") if File.exists?("#{tmp}.dwarf")
        prune(key, keep: bin)
        bin
      end

      private def self.compile_to(bin : String, entry : String, flags : Array(String), name : String,
                                  key : String, source : String?) : Bool
        if source
          with_source(key, source) { |path| build(flags + ["-o", bin, path], name) }
        else
          build(flags + ["-o", bin, entry], name)
        end
      end

      # Builds `entry` (or reuses its cached build) and runs it. Nil when
      # the build failed (its errors are already printed).
      def self.run_status(entry : String, flags : Array(String) = [] of String, args : Array(String) = [] of String,
                          name : String = entry, env : Hash(String, String)? = nil,
                          output : Process::Stdio = Process::Redirect::Inherit,
                          error : Process::Stdio = Process::Redirect::Inherit) : Process::Status?
        bin = cached_binary(entry, flags, name)
        return nil unless bin
        begin
          Process.run(bin, args: args, env: env, input: Process::Redirect::Inherit, output: output, error: error)
        ensure
          remove_binary(bin) unless cache?
        end
      end

      # Same as `run_status`, as a CLI exit code (0 or 1).
      def self.run(entry : String, flags : Array(String) = [] of String, args : Array(String) = [] of String,
                   name : String = entry, env : Hash(String, String)? = nil,
                   output : Process::Stdio = Process::Redirect::Inherit) : Int32
        status = run_status(entry, flags, args, name: name, env: env, output: output)
        status && status.success? ? 0 : 1
      end

      # Builds a generated program and runs it, like `run`. The source is
      # written to the same path every time (`tmp/.saci-<key>.cr`): Crystal
      # keys its object cache by the entry file's path, so a fixed path
      # lets each build reuse the objects of the previous one. A lock next
      # to the file keeps concurrent commands from overwriting each other's
      # source mid-build; it is released before the program runs. When the
      # source and the app are unchanged, nothing is written or built.
      def self.run_source(key : String, source : String, flags : Array(String) = [] of String,
                          args : Array(String) = [] of String, name : String = key,
                          env : Hash(String, String)? = nil,
                          output : Process::Stdio = Process::Redirect::Inherit) : Int32
        bin = cached_binary(source_path(key), flags, name, key: key, source: source)
        return 1 unless bin
        begin
          status = Process.run(bin, args: args, env: env, input: Process::Redirect::Inherit, output: output, error: Process::Redirect::Inherit)
          status.success? ? 0 : 1
        ensure
          remove_binary(bin) unless cache?
        end
      end

      def self.source_path(key : String) : String
        File.join("tmp", ".saci-#{key.gsub(/[^A-Za-z0-9_-]/, "-")}.cr")
      end

      # Writes `source` to `source_path(key)` under an exclusive lock,
      # yields the path and deletes the file afterwards.
      def self.with_source(key : String, source : String, & : String -> Bool) : Bool
        Dir.mkdir_p("tmp")
        path = source_path(key)
        File.open("#{path}.lock", "w") do |lock|
          lock.flock_exclusive
          begin
            File.write(path, source)
            yield path
          ensure
            File.delete?(path)
          end
        end
      end

      # Hex digest of everything a build of `entry` depends on: the
      # compiler (`crystal env`: version, CRYSTAL_PATH…), the flags, the
      # entry's path and content (or the generated `source`) and the path,
      # size and mtime of every input file (`input_files`).
      def self.fingerprint(entry : String, flags : Array(String), source : String? = nil) : String
        digest = Digest::SHA256.new
        add = ->(part : String) { digest.update(part); digest.update("\0") }
        add.call(crystal_env)
        effective_flags = default_link_flags(flags) + flags
        add.call(effective_flags.join('\0'))
        add.call(entry)
        add.call(source || (File.file?(entry) ? File.read(entry) : ""))
        input_files.each do |path|
          next unless info = File.info?(path)
          add.call("#{path}:#{info.size}:#{info.modification_time.to_unix_ns}")
        end
        digest.hexfinal[0, 16]
      end

      # Files under the current directory that can end up in a binary,
      # sorted.
      def self.input_files : Array(String)
        files = [] of String
        seen = Set(String).new
        INPUT_DIRS.each { |dir| walk(dir, files, seen, nil) }
        CODE_DIRS.each { |dir| walk(dir, files, seen, CODE_EXTENSIONS) }
        INPUT_FILES.each { |path| files << path if File.file?(path) }
        files.sort!
      end

      private def self.walk(dir : String, files : Array(String), seen : Set(String), extensions) : Nil
        return unless File.directory?(dir)
        real = File.realpath(dir) rescue return
        return unless seen.add?(real) # symlink loops
        Dir.each_child(dir) do |child|
          path = File.join(dir, child)
          if File.directory?(path)
            walk(path, files, seen, extensions) unless SKIPPED_DIRS.includes?(child)
          elsif extensions.nil? || extensions.includes?(File.extname(child))
            files << path
          end
        end
      end

      private def self.crystal_env : String
        @@crystal_env ||= begin
          io = IO::Memory.new
          Process.run(Util.crystal_bin!, args: ["env"], output: io, error: Process::Redirect::Close)
          io.to_s
        end
      end

      def self.binary_stem(key : String) : String
        key.rchop(".cr").gsub(/[^A-Za-z0-9_-]/, "-").lstrip('-')
      end

      def self.cached_binary_path(key : String, fingerprint : String) : String
        Dir.mkdir_p(BIN_DIR)
        File.join(BIN_DIR, "#{binary_stem(key)}-#{fingerprint}")
      end

      def self.transient_binary_path(key : String) : String
        Dir.mkdir_p(BIN_DIR)
        File.join(BIN_DIR, "#{binary_stem(key)}-#{Process.pid}")
      end

      # Deletes the other cached builds of `key`: only the newest is kept.
      def self.prune(key : String, keep : String) : Nil
        prefix = "#{binary_stem(key)}-"
        Dir.each_child(BIN_DIR) do |child|
          next unless child.starts_with?(prefix) && child[prefix.size..].matches?(/\A[0-9a-f]{16}(\.dwarf)?\z/)
          path = File.join(BIN_DIR, child)
          next if path == keep || path == "#{keep}.dwarf"
          File.delete?(path)
        end
      rescue File::Error
      end

      private def self.reuse_notice(name : String, io : IO = STDERR) : Nil
        check = Spinner.color?(io) ? "✓".colorize(:green).to_s : "✓"
        io.puts "#{check} #{name} unchanged, reusing the last build"
        io.flush
      end

      def self.remove_binary(bin : String) : Nil
        {bin, "#{bin}.dwarf"}.each { |path| File.delete(path) if File.exists?(path) }
      rescue File::Error
      end
    end
  end
end
