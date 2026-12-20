require "yaml"
require "./progress"

module Saci
  module CLI
    class Error < Exception
    end

    module Util
      APP_NAME_RE = /\A[a-z][a-z0-9_]*\z/

      def self.check_app_name!(name : String) : String
        unless APP_NAME_RE.matches?(name)
          raise Error.new("Invalid app name '#{name}'. Use lowercase letters, numbers and underscores, starting with a letter (e.g. `saci new blog`).")
        end
        name
      end

      # "blog_post" -> "BlogPost", "posts" -> "Posts"
      def self.class_name(word : String) : String
        word.split("_").map(&.capitalize).join("")
      end

      # "BlogPost" -> "blog_post"
      def self.file_name(word : String) : String
        Record::Inflector.underscore(word)
      end

      def self.timestamp_version(time : Time = Time.local) : String
        time.to_s("%Y%m%d%H%M%S")
      end

      def self.shard_name(dir : String) : String
        path = File.join(dir, "shard.yml")
        raise Error.new("No shard.yml found in #{dir}. Run this command from your app directory.") unless File.exists?(path)
        m = File.read(path).match(/^name:\s*(.+?)\s*$/m)
        raise Error.new("Could not read app name from #{path}.") unless m
        m[1].strip
      end

      def self.crystal_bin! : String
        Process.find_executable("crystal") || raise Error.new("`crystal` executable not found in PATH.")
      end

      # App name when run inside a Saci app, nil elsewhere (commands like
      # `about`/`stats` stay useful outside an app).
      def self.app_name? : String?
        path = File.join(Dir.current, "shard.yml")
        return nil unless File.exists?(path)
        if m = File.read(path).match(/^name:\s*(.+?)\s*$/m)
          m[1].strip
        end
      end

      # Version of the `saci` dependency locked in the app's shard.lock.
      # Nil outside an app, when there is no lock, or when the lock has no
      # saci entry.
      def self.locked_saci_version(dir : String = Dir.current) : String?
        return nil unless File.file?(File.join(dir, "shard.yml"))
        lock = File.join(dir, "shard.lock")
        return nil unless File.file?(lock)
        data = YAML.parse(File.read(lock))
        shards = data["shards"]?
        return nil unless shards
        entry = shards["saci"]?
        return nil unless entry
        version = entry["version"]?
        raw = version.try(&.as_s?)
        raw.try(&.strip.lchop("v").split('+').first)
      rescue ex : YAML::ParseException | File::Error
        nil
      end

      # One-line warning when the app's locked saci version differs from
      # this CLI's version; nil when there is nothing to warn about.
      def self.version_warning(dir : String = Dir.current, current : String = Saci::VERSION) : String?
        locked = locked_saci_version(dir)
        return nil if locked.nil? || locked == current
        "warning: saci CLI #{current} does not match this app's saci #{locked} (shard.lock); " \
        "run the app's CLI with `crystal run lib/saci/src/cli.cr -- <command>` or install saci #{locked}."
      end

      # Database adapter picked by `saci new`: config/database.yml for the
      # current APP_ENV, then driver dependencies in shard.yml, then the
      # entrypoint's require. Falls back to SQLite.
      def self.db_kind(name : String, dir : String = Dir.current) : String
        db_kind_from_database_yml(dir) || db_kind_from_shard(dir) || db_kind_from_entrypoint(name, dir) || "sqlite"
      end

      private def self.db_kind_from_database_yml(dir : String) : String?
        env = ENV.fetch("APP_ENV", "development")
        section = Saci::ConfigFile.config_for(:database, env: env, dir: File.join(dir, "config"))
        adapter = section["adapter"]?.try(&.as_s?)
        return nil unless adapter
        case adapter.downcase
        when "postgres", "postgresql", "postgis" then "postgres"
        when "mysql", "mysql2", "trilogy"        then "mysql"
        when "sqlite", "sqlite3"                 then "sqlite"
        end
      rescue Saci::ConfigFile::Error
        nil
      end

      private def self.db_kind_from_shard(dir : String) : String?
        path = File.join(dir, "shard.yml")
        return nil unless File.file?(path)
        data = YAML.parse(File.read(path))
        deps = data["dependencies"]?.try(&.as_h?)
        return nil unless deps
        names = deps.keys.compact_map(&.as_s?)
        return "postgres" if names.includes?("pg")
        return "mysql" if names.includes?("mysql")
        nil
      rescue YAML::ParseException
        nil
      end

      private def self.db_kind_from_entrypoint(name : String, dir : String) : String?
        entry = File.join(dir, "src", "#{name}.cr")
        return nil unless File.file?(entry)
        src = File.read(entry)
        return "postgres" if src.matches?(/require\s+["']pg["']/)
        return "mysql" if src.matches?(/require\s+["']mysql["']/)
        nil
      end

      # Default database URL for an environment (same convention as the
      # generated entrypoint / spec helper / db/migrate.cr).
      def self.db_default(name : String, kind : String, env : String) : String
        New.db_url_default(name, kind, env)
      end

      # Generated app code drops the `Saci::` prefix when the app's Saci
      # includes itself at the top level (src/saci.cr: `include Saci`).
      # Without an installed shard (spec fixtures, before `shards install`)
      # this CLI's own framework is assumed.
      def self.unprefixed_app?(dir : String = Dir.current) : Bool
        entry = File.join(dir, "lib", "saci", "src", "saci.cr")
        !File.exists?(entry) || File.read(entry).includes?("\n  include Saci\n")
      end

      # App-wide base classes and the derived migration manifest keep the
      # prefix, so they compile even when the app defines a model named
      # like a framework type (`Session`, `Job`, ...).
      def self.unprefix_target?(path : String, dir : String = Dir.current) : Bool
        return false unless path.ends_with?(".cr") || path.ends_with?(".ecr")
        return false if File.basename(path).starts_with?("application_")
        return false if path.ends_with?("db/migrations.cr")
        unprefixed_app?(dir)
      end

      # Requires for an app's models from a generated runner: the base class
      # first (globs load alphabetically, so `account.cr` would precede
      # `application_record.cr`), then every model, subdirectories included.
      def self.models_require(src : String) : String
        app_requires(src, ["models"])
      end

      # Base class of each app directory a runner loads (`saci runner`,
      # tasks, initializer checks).
      APP_BASES = {
        "models"      => "application_record",
        "controllers" => "application_controller",
        "channels"    => "application_channel",
        "jobs"        => "application_job",
        "mailers"     => "application_mailer",
      }

      # Requires for the app's `src/` dirs from a generated runner, in the
      # boot file's order: every existing base class first, then each dir
      # with `**` (subdirectories included).
      def self.app_requires(src : String, dirs : Array(String)) : String
        present = dirs.select { |dir| Dir.exists?(File.join("src", dir)) }
        String.build do |io|
          present.each do |dir|
            next unless base = APP_BASES[dir]?
            io << "require \"" << src << "/" << dir << "/" << base << "\"\n" if File.exists?(File.join("src", dir, "#{base}.cr"))
          end
          present.each { |dir| io << "require \"" << src << "/" << dir << "/**\"\n" }
        end
      end

      LOAD_PATHS_FILE = "config/application.yml"

      # Directories under `src/` that load before the others (helper and
      # service modules, then the conventional app dirs); the rest follow
      # alphabetically.
      LOAD_ORDER = ["helpers", "services", "models", "controllers", "channels", "jobs", "mailers"]

      # App code every runner that boots the app loads (`saci runner`,
      # `console`, `task`, `db:seed`, `db:seed:replant`, `initializers`).
      # `load_paths` in config/application.yml lists directories and `.cr`
      # files relative to the app root (globs allowed, e.g. `src/*`).
      # Without it, every directory under `src/` that holds `.cr` files is
      # loaded. The app's entry point (`src/<app>.cr`) is never included.
      def self.load_paths(dir : String = Dir.current) : Array(String)
        configured = configured_load_paths(dir)
        entries = configured || default_load_paths(dir)
        entry_point = File.join("src", "#{shard_name(dir)}.cr")
        result = [] of String
        entries.each do |entry|
          expand_load_path(dir, entry, configured.nil?).each do |path|
            around_entry_point(dir, path, entry_point).each do |item|
              result << item unless result.includes?(item)
            end
          end
        end
        result
      end

      # A directory that holds the entry point (`src` itself, from `src` or
      # `src/**`) is replaced by its contents minus the entry point.
      private def self.around_entry_point(dir : String, path : String, entry_point : String) : Array(String)
        return [] of String if path == entry_point
        return [path] unless entry_point.starts_with?(path + "/") && Dir.exists?(File.join(dir, path))
        full = File.join(dir, path)
        children = Dir.children(full).reject(&.starts_with?("."))
        dirs = children.select { |name| Dir.exists?(File.join(full, name)) }
        files = (children - dirs).select(&.ends_with?(".cr")).sort
        known = LOAD_ORDER.select { |name| dirs.includes?(name) }
        ordered = (known + (dirs - known).sort).map { |name| File.join(path, name) } + files.map { |name| File.join(path, name) }
        ordered.flat_map { |child| around_entry_point(dir, child, entry_point) }
      end

      def self.configured_load_paths(dir : String = Dir.current) : Array(String)?
        path = File.join(dir, LOAD_PATHS_FILE)
        return nil unless File.exists?(path)
        data = YAML.parse(File.read(path))
        value = data.as_h? ? data["load_paths"]? : nil
        return nil if value.nil? || value.raw.nil?
        list = value.as_a? || raise Error.new("#{LOAD_PATHS_FILE}: load_paths must be a list of paths.")
        list.map do |item|
          entry = item.as_s? || raise Error.new("#{LOAD_PATHS_FILE}: load_paths entries must be strings (got #{item.raw.inspect}).")
          entry = entry.strip.rchop("/**").rchop("/").lchop("./")
          raise Error.new("#{LOAD_PATHS_FILE}: load_paths entries must be relative to the app root (got #{entry.inspect}).") if entry.empty? || entry.starts_with?("/")
          entry
        end
      rescue ex : YAML::ParseException
        raise Error.new("#{LOAD_PATHS_FILE}: #{ex.message}")
      end

      def self.default_load_paths(dir : String = Dir.current) : Array(String)
        src = File.join(dir, "src")
        return [] of String unless Dir.exists?(src)
        names = Dir.children(src).select { |name| !name.starts_with?(".") && Dir.exists?(File.join(src, name)) }
        known = LOAD_ORDER.select { |name| names.includes?(name) }
        (known + (names - known).sort).map { |name| "src/#{name}" }
      end

      private def self.expand_load_path(dir : String, entry : String, lenient : Bool) : Array(String)
        unless entry.includes?('*')
          full = File.join(dir, entry)
          return [entry] if Dir.exists?(full) || (File.file?(full) && entry.ends_with?(".cr"))
          return [entry + ".cr"] if File.file?(full + ".cr")
          return [] of String if lenient
          raise Error.new("#{LOAD_PATHS_FILE}: load path #{entry.inspect} is not a directory or .cr file.")
        end
        Dir.glob(File.join(dir, entry)).sort.compact_map do |match|
          relative = match.lchop(dir.rstrip('/') + "/")
          relative if Dir.exists?(match) || match.ends_with?(".cr")
        end
      end

      HELPER_LOAD_DIRS = {"helpers", "concerns", "lib"}

      # Requires for `load_paths` from a runner in `from_dir` (`tmp/`):
      # helper directories (`helpers`, `concerns`, `lib`) first, then base
      # classes (`application_record`, ...), then every other directory with
      # `**` and each file, in order. Directories without `.cr` files (views,
      # assets) are skipped.
      def self.load_path_requires(dir : String = Dir.current, from_dir : String = "tmp") : String
        paths = load_paths(dir)
        from = File.expand_path(from_dir, dir)
        target = ->(path : String) {
          rel = relative_path(from, File.expand_path(path, dir))
          rel.starts_with?(".") ? rel : "./#{rel}"
        }
        helpers, rest = paths.partition { |path| HELPER_LOAD_DIRS.includes?(File.basename(path)) && Dir.exists?(File.join(dir, path)) }
        String.build do |io|
          emit = ->(path : String) {
            full = File.join(dir, path)
            if Dir.exists?(full)
              io << "require \"" << target.call(path) << "/**\"\n" unless Dir.glob(File.join(full, "**", "*.cr")).empty?
            else
              io << "require \"" << target.call(path.rchop(".cr")) << "\"\n"
            end
            nil
          }
          helpers.each { |path| emit.call(path) }
          rest.each do |path|
            next unless Dir.exists?(File.join(dir, path))
            next unless base = APP_BASES[File.basename(path)]?
            next unless File.exists?(File.join(dir, path, "#{base}.cr"))
            io << "require \"" << target.call(File.join(path, base)) << "\"\n"
          end
          rest.each { |path| emit.call(path) }
        end
      end

      def self.unprefix(source : String) : String
        source.gsub(/\bSaci::(?=[A-Z])/, "")
      end

      # `require` line for a file shipped inside `src/saci/` (tasks, ci,
      # db_tasks) that is called from a generated `tmp/` runner. Uses the
      # installed shard (`saci/...`) when present, else a file-relative
      # path back into this framework checkout (spec fixtures skip shards).
      def self.internal_require(relative : String, from_dir : String = "tmp") : String
        return "require \"saci/#{relative}\"" if Dir.exists?("lib/saci")
        target = File.join(New::SACI_ROOT, "src", "saci", relative)
        rel = relative_path(File.expand_path(from_dir), target)
        rel = "./#{rel}" unless rel.starts_with?(".")
        "require \"#{rel}\""
      end

      # File-relative require from `from_dir` to `to_path` (no extension).
      def self.relative_path(from_dir : String, to_path : String) : String
        from = from_dir.split("/").reject(&.empty?)
        to = to_path.split("/").reject(&.empty?)
        common = 0
        while common < from.size && common < to.size && from[common] == to[common]
          common += 1
        end
        ups = (from.size - common).times.map { ".." }.to_a
        (ups + to[common..]).join("/")
      end
    end
  end
end
