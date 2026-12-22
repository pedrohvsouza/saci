require "json"
require "set"
require "uri"
require "yaml"
require "../config_file"
require "../credentials"
require "../deploy/server_config"

module Saci
  module Deploy
    # Raised by `check_environment!` when a required deployment check fails.
    class EnvironmentError < Exception
      getter checks : Array(Check)

      def initialize(@checks : Array(Check))
        failures = @checks.reject(&.ok?).map { |check| "#{check.name}: #{check.detail}" }
        super("Deployment environment check failed:\n  #{failures.join("\n  ")}")
      end
    end

    # One environment check result. `required` separates hard boot failures
    # from advisory warnings in development.
    struct Check
      getter name : String
      getter ok : Bool
      getter detail : String
      getter required : Bool

      def initialize(@name : String, @ok : Bool, @detail : String, @required : Bool = true)
      end

      def ok? : Bool
        @ok
      end

      def required? : Bool
        @required
      end

      # Advisory failure: reported as `WARN` and only fails `doctor --strict`.
      def warning? : Bool
        !ok? && !@required
      end

      # Hard failure (`required` and not ok).
      def failure? : Bool
        !ok? && @required
      end

      def label : String
        return "OK" if ok?
        @required ? "FAIL" : "WARN"
      end

      def to_s(io : IO) : Nil
        io << '[' << label << "] " << name << ": " << detail
      end
    end

    # Pre-flight checks for deployment (G141/G142/G144): secret, database URL
    # shape, and writable runtime directories. No network or database
    # connection is attempted.
    def self.environment_checks(db_url : String? = nil, root : String = Saci.root) : Array(Check)
      checks = [] of Check

      checks << check_secret
      checks << check_database(db_url, root)
      {"storage", "log", "tmp"}.each do |dir|
        checks << check_directory(root, dir)
      end
      checks
    end

    # Like `environment_checks`, but raises `EnvironmentError` when any
    # required check fails. Call this from production boot scripts if you want
    # a hard failure instead of doctor output.
    def self.check_environment!(db_url : String? = nil, root : String = Saci.root) : Array(Check)
      checks = environment_checks(db_url, root)
      failures = checks.select { |check| check.required && !check.ok? }
      raise EnvironmentError.new(checks) unless failures.empty?
      checks
    end

    # Prints a doctor report. Returns 0 when all checks pass, 1 otherwise.
    #
    # The default report keeps the original deployment checks (secret,
    # database URL, writable runtime directories) so existing callers such as
    # `bin/doctor` / `script/doctor.cr` in slimmer runtime containers keep
    # working unchanged. Pass `extended: true` (or `strict`/`json`) for the
    # full `saci doctor` diagnostics: toolchain, shard pins and opt-in
    # feature requires.
    def self.doctor(io : IO = STDOUT, db_url : String? = nil, root : String = Saci.root,
                    strict : Bool = false, json : Bool = false, extended : Bool = false,
                    check_tools : Bool = true, feature_scan : Bool = true) : Int32
      if extended || strict || json
        return run_doctor(io, db_url: db_url, root: root, strict: strict, json: json,
          check_tools: check_tools, feature_scan: feature_scan)
      end

      checks = environment_checks(db_url, root)
      io.puts "Saci doctor — APP_ENV=#{Saci.env} root=#{root}"
      checks.each { |check| io.puts "  #{check}" }
      failed = checks.count { |check| !check.ok? }
      io.puts ""
      io.puts "#{checks.size} check#{checks.size == 1 ? "" : "s"}, #{failed} failure#{failed == 1 ? "" : "s"}"
      failed == 0 ? 0 : 1
    end

    # Full diagnostics behind `saci doctor`: the deployment checks plus
    # toolchain/linker availability, shard files and Saci version pin, and
    # opt-in feature requires in `src/`. Never compiles or connects anywhere.
    def self.doctor_checks(root : String = Saci.root, db_url : String? = nil,
                           check_tools : Bool = true, feature_scan : Bool = true) : Array(Check)
      checks = [] of Check
      checks << check_doctor_secret(root)
      checks << check_database(db_url, root)
      checks << check_database_yml(root)
      {"storage", "log", "tmp"}.each do |dir|
        checks << check_directory(root, dir)
      end
      checks << check_shard_yml(root)
      checks << check_shard_lock(root)
      checks << check_saci_version(root)
      if check_tools
        checks << check_crystal
        checks << check_linker
      end
      checks.concat(feature_require_checks(root)) if feature_scan
      checks
    end

    # Runs the extended diagnostics and prints either the human report or
    # `--json` output. Returns 0 unless a required check fails (or, with
    # `strict`, any advisory warning is present).
    def self.run_doctor(io : IO = STDOUT, db_url : String? = nil, root : String = Saci.root,
                        strict : Bool = false, json : Bool = false,
                        check_tools : Bool = true, feature_scan : Bool = true) : Int32
      checks = doctor_checks(root, db_url, check_tools: check_tools, feature_scan: feature_scan)
      failures = checks.count(&.failure?)
      warnings = checks.count(&.warning?)
      ok = failures == 0 && (!strict || warnings == 0)

      if json
        io.puts doctor_json(checks, root, strict, failures, warnings, ok)
      else
        io.puts "Saci doctor — APP_ENV=#{Saci.env} root=#{root} (Saci #{Saci::VERSION}, Crystal #{Crystal::VERSION})"
        checks.each { |check| io.puts "  #{check}" }
        io.puts ""
        warning_note = warnings == 0 ? "" : ", #{warnings} warning#{warnings == 1 ? "" : "s"}"
        strict_note = strict && warnings > 0 ? " (strict: warnings fail)" : ""
        io.puts "#{checks.size} check#{checks.size == 1 ? "" : "s"}, #{failures} failure#{failures == 1 ? "" : "s"}#{warning_note}#{strict_note}"
      end
      ok ? 0 : 1
    end

    # Serializes a doctor run as stable JSON for `saci doctor --json`.
    def self.doctor_json(checks : Array(Check), root : String, strict : Bool, failures : Int32, warnings : Int32, ok : Bool) : String
      JSON.build do |json|
        json.object do
          json.field "ok", ok
          json.field "strict", strict
          json.field "env", Saci.env
          json.field "root", root
          json.field "saci_version", Saci::VERSION
          json.field "crystal_version", Crystal::VERSION
          json.field "checks" do
            json.array do
              checks.each do |check|
                json.object do
                  json.field "name", check.name
                  json.field "ok", check.ok?
                  json.field "label", check.label
                  json.field "required", check.required?
                  json.field "detail", check.detail
                end
              end
            end
          end
          json.field "summary" do
            json.object do
              json.field "total", checks.size
              json.field "failures", failures
              json.field "warnings", warnings
            end
          end
        end
      end
    end

    # Structured boot summary (G141): one compact block instead of scattered
    # puts. Safe to call in every environment; the database URL password is
    # redacted.
    def self.boot_summary(io : IO = STDOUT, app : String? = nil, db_url : String? = nil, server : ServerConfig = ServerConfig.current) : String
      name = app || ENV["SACI_APP"]? || "app"
      database = db_url || configured_database_url
      text = String.build do |summary|
        summary << "Saci " << Saci::VERSION << " boot\n"
        summary << "  app:       " << name << " (" << Saci.env << ")\n"
        summary << "  crystal:   " << Crystal::VERSION << "\n"
        summary << "  root:      " << Saci.root << "\n"
        summary << "  server:    " << server.summary << "\n"
        summary << "  database:  " << (database ? redact_url(database) : "not configured") << "\n"
        summary << "  shutdown:  SIGTERM/SIGINT, " << server.shutdown_timeout.total_seconds.round(1) << "s deadline"
      end
      io.puts text
      text
    end

    # Hides the password in `scheme://user:password@host/...` URLs.
    def self.redact_url(url : String) : String
      url.gsub(/(\A[a-z0-9+.-]+:\/\/[^:\/@]+:)[^@\/]+(@)/i) do |_full, match|
        "#{match[1]}***#{match[2]}"
      end
    rescue
      url
    end

    private def self.check_secret : Check
      if secret = ENV["SECRET_KEY_BASE"]?
        return Check.new("SECRET_KEY_BASE", !secret.empty?, secret.empty? ? "set but empty" : "set (#{secret.size} chars)")
      end

      credentials_secret = begin
        Saci::Credentials.dig("secret_key_base")
      rescue
        nil
      end
      unless credentials_secret.nil? || credentials_secret.empty?
        return Check.new("SECRET_KEY_BASE", true, "read from config/credentials.yml.enc")
      end

      if Saci.env == "production" || Saci.env == "staging"
        Check.new("SECRET_KEY_BASE", false, "not set (required in #{Saci.env}; run `saci secret`)")
      else
        Check.new("SECRET_KEY_BASE", true, "not set; #{Saci.env} uses the generated tmp/.dev_secret fallback")
      end
    end

    private def self.check_database(db_url : String?, root : String) : Check
      url = db_url || configured_database_url(root)
      if url.nil? || url.strip.empty?
        return Check.new("database", false, "DATABASE_URL is not set and config/database.yml has no URL")
      end

      if url.starts_with?("sqlite3://") || url.starts_with?("sqlite://")
        path = url.sub(/\Asqlite3?:\/\//, "")
        path = File.join(root, path) unless path.starts_with?("/")
        if File.exists?(path)
          Check.new("database", File::Info.writable?(path), "SQLite #{path} (#{File::Info.writable?(path) ? "writable" : "read-only"})")
        else
          parent = File.dirname(path)
          ok = Dir.exists?(parent) && File::Info.writable?(parent)
          Check.new("database", ok, "SQLite #{path} (#{ok ? "parent writable" : "parent missing or read-only"})")
        end
      else
        uri = URI.parse(url) rescue nil
        if uri && !uri.host.to_s.empty? && !uri.path.to_s.strip('/').empty?
          Check.new("database", true, "#{uri.scheme}://#{uri.host}#{uri.path} (not connected)")
        else
          Check.new("database", false, "DATABASE_URL is not a usable URL: #{redact_url(url)}")
        end
      end
    end

    private def self.check_directory(root : String, name : String) : Check
      path = File.join(root, name)
      if !Dir.exists?(path)
        Check.new(name, false, "#{path} is missing")
      else
        writable = File::Info.writable?(path)
        Check.new(name, writable, "#{path} (#{writable ? "writable" : "read-only"})")
      end
    end

    private def self.configured_database_url(root : String = Saci.root) : String?
      if env_url = ENV["DATABASE_URL"]?
        return env_url unless env_url.strip.empty?
      end
      path = File.join(root, "config", "database.yml")
      if File.exists?(path)
        url = Saci::ConfigFile.database_url(Saci.env, path: path) rescue nil
        return url if url && !url.strip.empty?
      end
      Saci::ConfigFile.database_url(Saci.env)
    rescue
      ENV["DATABASE_URL"]?
    end

    # Rich `saci doctor` secret check: accepts SECRET_KEY_BASE,
    # RAILS_MASTER_KEY or config/master.key + credentials.yml.enc. Missing in
    # development is an advisory warning (tmp/.dev_secret fallback); missing
    # in production/staging is a hard failure.
    private def self.check_doctor_secret(root : String) : Check
      if secret = ENV["SECRET_KEY_BASE"]?
        return Check.new("SECRET_KEY_BASE", false, "set but empty") if secret.empty?
        return Check.new("SECRET_KEY_BASE", true, "set (#{secret.size} chars)")
      end

      if master_env = ENV["RAILS_MASTER_KEY"]?
        return Check.new("SECRET_KEY_BASE", false, "RAILS_MASTER_KEY set but empty") if master_env.strip.empty?
        return Check.new("SECRET_KEY_BASE", true, "set via RAILS_MASTER_KEY (#{master_env.size} chars)")
      end

      master_path = File.join(root, "config", "master.key")
      credentials_path = File.join(root, "config", "credentials.yml.enc")
      production_like = Saci.env == "production" || Saci.env == "staging"

      if File.file?(master_path)
        key = File.read(master_path).strip
        if key.empty?
          return Check.new("SECRET_KEY_BASE", false, "config/master.key is empty", required: true)
        end
        unless key.matches?(/\A[0-9a-fA-F]{64}\z/)
          return Check.new("SECRET_KEY_BASE", false, "config/master.key is not 64 hex characters", required: true)
        end
        unless File.file?(credentials_path)
          return Check.new("SECRET_KEY_BASE", false, "config/master.key present but config/credentials.yml.enc is missing", required: true)
        end
        return Check.new("SECRET_KEY_BASE", true, "config/master.key + config/credentials.yml.enc present")
      end

      if File.file?(credentials_path)
        if production_like
          return Check.new("SECRET_KEY_BASE", false, "credentials.yml.enc present but config/master.key, RAILS_MASTER_KEY or SECRET_KEY_BASE is missing", required: true)
        end
        return Check.new("SECRET_KEY_BASE", false, "credentials.yml.enc present but config/master.key is missing (set RAILS_MASTER_KEY/SECRET_KEY_BASE)", required: false)
      end

      if production_like
        Check.new("SECRET_KEY_BASE", false, "not set (required in #{Saci.env}; run `saci secret` or `saci credentials:keygen`)", required: true)
      else
        Check.new("SECRET_KEY_BASE", false, "#{Saci.env} uses the tmp/.dev_secret fallback; set SECRET_KEY_BASE or create config/credentials.yml.enc", required: false)
      end
    end

    private def self.check_database_yml(root : String) : Check
      path = File.join(root, "config", "database.yml")
      return Check.new("config/database.yml", true, "not present (DATABASE_URL/defaults apply)") unless File.file?(path)
      Saci::ConfigFile.load(path)
      Check.new("config/database.yml", true, "#{path} parses")
    rescue ex : Saci::ConfigFile::Error | YAML::ParseException | File::Error
      Check.new("config/database.yml", false, "invalid config/database.yml: #{ex.message}", required: true)
    end

    private def self.check_shard_yml(root : String) : Check
      path = File.join(root, "shard.yml")
      unless File.file?(path)
        return Check.new("shard.yml", false, "missing in #{root} (run from a Saci app root)", required: true)
      end
      data = YAML.parse(File.read(path))
      name = data["name"]?.try(&.as_s?)
      if name.nil? || name.empty?
        Check.new("shard.yml", false, "#{path} has no name", required: true)
      else
        Check.new("shard.yml", true, "#{path} (#{name})")
      end
    rescue ex : YAML::ParseException | File::Error
      Check.new("shard.yml", false, "invalid #{path}: #{ex.message}", required: true)
    end

    private def self.check_shard_lock(root : String) : Check
      path = File.join(root, "shard.lock")
      unless File.file?(path)
        return Check.new("shard.lock", false, "missing (run `shards install` and commit shard.lock for reproducible builds)", required: false)
      end
      YAML.parse(File.read(path))
      Check.new("shard.lock", true, path)
    rescue ex : YAML::ParseException | File::Error
      Check.new("shard.lock", false, "invalid #{path}: #{ex.message}", required: true)
    end

    private def self.check_saci_version(root : String) : Check
      shard_path = File.join(root, "shard.yml")
      return Check.new("saci version", false, "shard.yml missing", required: true) unless File.file?(shard_path)
      data = YAML.parse(File.read(shard_path))
      deps = data["dependencies"]?
      entry = deps.try(&.["saci"]?)
      unless entry
        return Check.new("saci version", false, "shard.yml has no dependencies.saci", required: true)
      end

      if locked = locked_saci_version(root)
        if locked == Saci::VERSION
          return Check.new("saci version", true, "shard.lock pins saci #{locked} (matches CLI #{Saci::VERSION})")
        end
        return Check.new("saci version", false, "shard.lock pins saci #{locked}, CLI is #{Saci::VERSION} (run `shards update` or use the app's CLI)", required: false)
      end

      if path_dep = entry["path"]?.try(&.as_s?)
        return Check.new("saci version", true, "shard.yml path dependency: #{path_dep} (CLI #{Saci::VERSION})")
      end

      if requirement = entry["version"]?.try(&.as_s?)
        if version_satisfies?(requirement, Saci::VERSION)
          return Check.new("saci version", true, "shard.yml requires saci #{requirement} (matches CLI #{Saci::VERSION})")
        end
        return Check.new("saci version", false, "shard.yml requires saci #{requirement}, CLI is #{Saci::VERSION}", required: false)
      end

      Check.new("saci version", false, "no saci version pinned in shard.yml/shard.lock", required: false)
    rescue ex : YAML::ParseException | File::Error
      Check.new("saci version", false, "cannot read #{shard_path}: #{ex.message}", required: true)
    end

    private def self.locked_saci_version(root : String) : String?
      path = File.join(root, "shard.lock")
      return nil unless File.file?(path)
      data = YAML.parse(File.read(path))
      version = data["shards"]?.try(&.["saci"]?).try(&.["version"]?)
      raw = version.try(&.as_s?)
      raw.try(&.strip.lchop("v").split('+').first)
    rescue ex : YAML::ParseException | File::Error
      nil
    end

    private def self.version_satisfies?(requirement : String, actual : String) : Bool
      req = requirement.strip
      m = req.match(/(\d+)(?:\.(\d+))?(?:\.(\d+))?/)
      return true unless m
      req_parts = [m[1].to_i, (m[2]? || "0").to_i, (m[3]? || "0").to_i]
      actual_m = actual.split(/[-+]/).first.match(/(\d+)\.(\d+)\.(\d+)/)
      return true unless actual_m
      act = [actual_m[1].to_i, actual_m[2].to_i, actual_m[3].to_i]
      if req.starts_with?("~>")
        return false unless act[0] == req_parts[0] && act[1] == req_parts[1]
        # `~> 0.13` allows 0.13.x; `~> 0.13.1` allows 0.13.1+ (< 0.14).
        return m[3]? ? compare_version(act, req_parts) >= 0 : true
      end
      if req.starts_with?(">=")
        return compare_version(act, req_parts) >= 0
      end
      if req.starts_with?(">")
        return compare_version(act, req_parts) > 0
      end
      if req.starts_with?("<=")
        return compare_version(act, req_parts) <= 0
      end
      if req.starts_with?("<")
        return compare_version(act, req_parts) < 0
      end
      compare_version(act, req_parts) == 0
    end

    private def self.compare_version(a : Array(Int32), b : Array(Int32)) : Int32
      a.each_with_index do |value, index|
        other = b[index]? || 0
        return 1 if value > other
        return -1 if value < other
      end
      0
    end

    private def self.check_crystal : Check
      bin = Process.find_executable("crystal")
      unless bin
        return Check.new("crystal", false, "not found in PATH", required: false)
      end
      output = IO::Memory.new
      status = Process.run(bin, ["--version"], output: output, error: output)
      first_line = output.to_s.lines.first?.try(&.strip) || "unknown version"
      if status.success?
        Check.new("crystal", true, first_line)
      else
        Check.new("crystal", false, "`#{bin} --version` failed: #{first_line}", required: false)
      end
    rescue ex : Exception
      Check.new("crystal", false, "cannot run #{bin || "crystal"}: #{ex.message}", required: false)
    end

    private def self.check_linker : Check
      if mold = Process.find_executable("mold")
        return Check.new("linker", true, "mold at #{mold} (fast linking)")
      end
      if lld = Process.find_executable("ld.lld")
        return Check.new("linker", true, "ld.lld at #{lld} (fast linking)")
      end
      if ld = Process.find_executable("ld")
        return Check.new("linker", false,
          "mold/ld.lld not found; falling back to GNU ld at #{ld} (install mold or lld, e.g. `apt-get install mold`, for faster rebuilds)",
          required: false)
      end
      Check.new("linker", false, "no C linker found (`mold`, `ld.lld`, or `ld`); Crystal builds need one", required: false)
    rescue ex : Exception
      Check.new("linker", false, "could not probe linkers: #{ex.message}", required: false)
    end

    # Optional 0.14 feature mentions checked in `src/`. Each pattern maps a
    # reference to the `require "saci/<feature>"` that loads the real module
    # (instead of the compile-time stub in `optional_stubs.cr`).
    OPTIONAL_FEATURE_PATTERNS = [
      {feature: "job", pattern: /\bSaci::Job\b|\bSaci::Mailer::DeliveryJob\b|\.(?:deliver_later|perform_later)\b/},
      {feature: "storage", pattern: /\bSaci::Storage\b|\bhas_(?:one|many)_attached\b/},
      {feature: "geo", pattern: /\bSaci::Geo\b/},
      {feature: "graphql", pattern: /\bSaci::GraphQL\b/},
      {feature: "otp", pattern: /\bSaci::(?:OTP|TOTP|TwoFactor)\b|\bhas_two_factor\b/},
      {feature: "rich_text", pattern: /\bSaci::RichText\b|\bhas_rich_text\b/},
      {feature: "office", pattern: /\bSaci::Office\b|\bsend_(?:xlsx|pdf|csv)\b/},
      {feature: "webauthn", pattern: /\bSaci::WebAuthn\b/},
      {feature: "n_plus_one", pattern: /\bSaci::NPlusOne\b/},
      {feature: "mailbox", pattern: /\bSaci::Mailbox\b/},
      {feature: "recurring", pattern: /\bSaci::Recurring\b/},
      {feature: "cache_db", pattern: /\bSaci::Cache::DbStore\b|\bSaci::Cache\.use_database!\b/},
      {feature: "throttle_db", pattern: /\bSaci::Throttle::DbStore\b/},
      {feature: "cable_record", pattern: /\bSaci::Cable\.broadcasting_for\b|\bbroadcasts_for\b/},
      {feature: "cable_solid", pattern: /\bSaci::Cable::(?:DbAdapter|DbServer)\b/},
      {feature: "cable_wake", pattern: /\bSaci::Cable::LocalWake\b/},
      {feature: "cable_testing", pattern: /\bSaci::Cable::TestHelpers\b|\bcable_client\b/},
    ]

    private def self.feature_require_checks(root : String) : Array(Check)
      # The framework checkout itself contains optional modules and their
      # templates; scanning it would only report its own implementation.
      if File.file?(File.join(root, "src", "saci", "cli.cr")) &&
         File.file?(File.join(root, "src", "saci", "deploy", "environment_check.cr"))
        return [Check.new("optional features", true, "skipped for the framework source tree")]
      end

      files = Dir.glob(File.join(root, "src", "**", "*.cr")).sort
      return [Check.new("optional features", true, "no src/**/*.cr files to scan")] if files.empty?

      requires = Set(String).new
      usages = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }

      files.each do |file|
        relative = file.lchop(root.ends_with?(File::SEPARATOR) ? root : root + File::SEPARATOR)
        File.read(file).each_line.with_index(1) do |line, number|
          code = strip_crystal_comment(line)
          next if code.strip.empty?
          code.scan(/require\s+["']saci\/([^"']+)["']/) do |match|
            requires << match[1]
          end
          OPTIONAL_FEATURE_PATTERNS.each do |entry|
            if entry[:pattern].matches?(code)
              ut = usages[entry[:feature]]
              ut << "#{relative}:#{number}" unless ut.includes?("#{relative}:#{number}")
            end
          end
        end
      end

      all_loaded = requires.includes?("all")
      checks = [] of Check
      OPTIONAL_FEATURE_PATTERNS.each do |entry|
        feature = entry[:feature]
        locations = usages[feature]? || next
        next if all_loaded || requires.includes?(feature)
        shown = locations.first(3).join(", ")
        shown += " (+#{locations.size - 3} more)" if locations.size > 3
        checks << Check.new(
          "feature #{feature}",
          false,
          "#{shown} references opt-in feature #{feature} without `require \"saci/#{feature}\"`",
          required: false
        )
      end

      if checks.empty?
        used = usages.keys.sort
        detail = used.empty? ? "no opt-in feature references in src/" : "referenced features required: #{used.join(", ")}"
        checks << Check.new("optional features", true, detail)
      end
      checks
    end

    # Removes a Crystal `#` comment while ignoring `#` inside string literals.
    private def self.strip_crystal_comment(line : String) : String
      in_quote : Char? = nil
      escaped = false
      line.each_char_with_index do |ch, index|
        if quote = in_quote
          if escaped
            escaped = false
          elsif ch == '\\'
            escaped = true
          elsif ch == quote
            in_quote = nil
          end
        elsif ch == '"' || ch == '\''
          in_quote = ch
        elsif ch == '#'
          return line[0, index]
        end
      end
      line
    end
  end
end
