require "set"
require "./util"
require "./upgrade_raw_sql"

module Saci
  module CLI
    # `saci upgrade` — applies the mechanical 0.13 → 0.14 changes and
    # reports code that needs a human decision.
    #
    # It adds missing explicit feature requires (`saci/job`,
    # `saci/storage`, `saci/mailbox`, `saci/recurring`, `saci/otp`) next to
    # the app's `require "saci"` in every entry/runner file, skipping
    # features already required directly or through `require "saci/all"`.
    # `--dry-run` prints unified diffs without writing. Manual findings are
    # printed as `file:line` with a hint and a link to the matching section
    # of `docs/upgrading.md`. Exits 1 when manual items remain, 0 otherwise.
    module Upgrade
      GUIDE_URL = "https://github.com/pedrohvsouza/saci/blob/master/docs/upgrading.md"

      FEATURES  = ["job", "storage", "mailbox", "recurring", "otp"]
      SCAN_DIRS = ["src", "spec", "config", "db", "lib/tasks"]

      FEATURE_MATCHERS = [
        {"job", /\b(?:Saci::Job|Job::Base|Job::Db|Job::Redis|Job::Dashboard|Job::GlobalID|Job::Batch|perform_later|perform_now|deliver_later|Saci::Mailer::DeliveryJob|Job\.queue_adapter|Job\.with_adapter|Job\.enqueued_jobs|Job\.middleware|Job\.register_adapter)(?!\w)/},
        {"storage", /\b(?:Saci::Storage|Storage\.(?:upload|download|exists\?|valid_key\?|public_key\?|signed_url|public_url|url|service|service=|service_named|register_service|services|signing_keys|rotate_signing_key!|signed_global_id|resolve_signed_global_id)|has_one_attached|has_many_attached|render_attachments|Saci::RichText\.(?:attachment_tag|find_signed|sgid_for|attachments|render_attachments))(?!\w)/},
        {"mailbox", /\b(?:Saci::Mailbox|Mailbox::(?:Base|InboundEmail|Message|Router|Attachment)|Mailbox\.(?:mount|ensure_schema!|router|router\?|router=|draw|register|process!|deliver|mailbox_for|registered_mailboxes|mailbox_names|create_inbound_emails_table))(?!\w)/},
        {"recurring", /\b(?:Saci::Recurring|Recurring\.(?:every|cron|daily|monthly|monthly_expr|daily_expr|configure|start|stop|reset!|run_due|runs|entries|tasks|find|remove|clear|size|maintain_partitions|next_after|claim_key|cache_dedup|dedup_ttl|time_zone|store|running\?|last_run))(?!\w)/},
        {"otp", /\b(?:Saci::OTP|Saci::TOTP|OTP::(?:TestHelpers|TwilioDelivery|Delivery|Result|MissingTableError)|OTP\.(?:create_table|send_code|verify|pending\?|prune|ensure_schema!|delivery_method|message|normalize_phone)|TOTP\.(?:random_secret|code|verify|provisioning_uri|hotp|verify_hotp)|has_two_factor)(?!\w)/},
      ] of Tuple(String, Regex)

      CUSTOM_OVERRIDE_RE    = /^\s*def\s+(?:self\.)?(?:read_value|cast_value)\b/
      REMOVED_CUSTOM_RE     = /\b(?:CustomValue|TypedValue|VectorValue|GeoValue|wrap_custom|custom_value\?)(?!\w)/
      CURRENT_REGISTER_RE   = /\b(?:CurrentAttributes|Current)\.(?:register|register_capture|reset_for|reset_everything!)(?!\w)/
      STRUCT_SUBCLASS_RE    = /\bclass\s+\w+\s*<\s*(?:Saci::)?(?:Importmap::Pin|Stimulus::ControllerEntry|PermanentJar|SignedJar|EncryptedJar)\b/
      HYBRID_COOKIE_RE      = /:hybrid\b|"hybrid"/
      ROUTER_FIND_MUTATE_RE = /\bfind(?:_path)?\s*\([^)]*\)\s*(?:\.not_nil!)?\s*\[1\]\s*(?:\[[^\]]*\]\s*=|\.(?:merge!|delete|clear|update)(?!\w))/
      STRONG_ETAG_RE        = /\bstrong:\s*true\b|\bstrong_etag\b/
      ETAG_FORMAT_RE        = /etag.*(?:\{16\}|(?<!W\/)\\?"[0-9a-f]{16}\\?")/i
      ETAG_DIGEST_RE        = /\betag_digest\b(?!.*\bstrong:)/

      BUILTIN_CUSTOM_TYPES = %w[
        Saci::Vector Vector
        Saci::Geo::Geometry Saci::Geo::Point Saci::Geo::LineString Saci::Geo::Polygon
        Saci::Geo::MultiPoint Saci::Geo::MultiLineString Saci::Geo::MultiPolygon
        Saci::Geo::GeometryCollection
      ]

      private record Edit, path : String, old_content : String, new_content : String, added : Array(String)
      private record Issue, path : String, line : Int32, message : String, anchor : String

      def self.run(args : Array(String), io : IO = STDOUT) : Int32
        dry_run = false
        args.each do |arg|
          case arg
          when "--dry-run" then dry_run = true
          when "-h", "--help"
            io.puts help
            return 0
          else
            raise Error.new("Unknown option '#{arg}'. See `saci help upgrade`.")
          end
        end

        unless File.exists?("shard.yml") || Dir.exists?("src") || Dir.exists?("spec")
          raise Error.new("Run `saci upgrade` from a Saci app root (no shard.yml or src/ found).")
        end

        files = scan_files
        used = used_features(files)
        edits = planned_edits(files, used)
        custom_columns = collect_custom_columns(files)
        issues = [] of Issue
        notes = [] of String
        files.each do |path|
          issues.concat(manual_issues(path, File.read(path).lines, custom_columns))
        end
        issues.concat(raw_sql_issues(files, notes))
        issues.concat(strong_etag_issues(files, notes))
        schema_check_note(notes)
        deduped = [] of Issue
        seen = Set(Tuple(String, Int32, String)).new
        issues.each do |issue|
          key = {issue.path, issue.line, issue.message}
          next if seen.includes?(key)
          seen << key
          deduped << issue
        end
        issues = deduped
        issues.sort_by! { |issue| {issue.path, issue.line, issue.message} }

        edits.each do |edit|
          if dry_run
            io.print unified_diff(edit.path, edit.old_content, edit.new_content)
          else
            File.write(edit.path, edit.new_content)
            added = edit.added.map { |feature| %(require "saci/#{feature}") }.join(", ")
            io.puts "update #{edit.path}: added #{added}"
          end
        end

        issues.each do |issue|
          io.puts "#{issue.path}:#{issue.line}: #{issue.message} (#{GUIDE_URL}##{issue.anchor})"
        end
        notes.each { |note| io.puts "note: #{note}" }

        if edits.empty? && issues.empty?
          io.puts "upgrade: no changes needed"
        elsif issues.any?
          io.puts "upgrade: #{issues.size} manual item#{issues.size == 1 ? "" : "s"} need#{issues.size == 1 ? "s" : ""} attention"
        elsif dry_run
          io.puts "upgrade: #{edits.size} file#{edits.size == 1 ? "" : "s"} would change"
        else
          io.puts "upgrade: #{edits.size} file#{edits.size == 1 ? "" : "s"} updated"
        end

        issues.empty? ? 0 : 1
      end

      def self.help : String
        <<-HELP
        Usage: saci upgrade [--dry-run]

        Upgrades an app from Saci 0.13 to 0.14. Scans src/, spec/, config/,
        db/ and lib/tasks/ for opt-in feature usage and adds the missing
        `require "saci/<feature>"` after `require "saci"` in the app's
        entrypoints and runners (src/<app>.cr, src/app.cr, spec/spec_helper.cr,
        db/migrate.cr, script/doctor.cr, ...). Features already required
        directly or through `require "saci/all"` are skipped.

        Also reports code that needs a manual change as `file:line` with a
        fix hint and a link to the matching section of docs/upgrading.md:
        custom column type overrides and custom-column accessors, raw SQL
        numeric columns read as String, code that expects 16-digit strong
        ETags, removed CurrentAttributes registration APIs, and other
        textual breaking-change call sites. Lines starting with `note:` are
        informational and do not count as manual items.

        --dry-run  print planned edits as a unified diff without writing

        Exits 0 when nothing is left to do and 1 when manual items remain.
        HELP
      end

      private def self.scan_files : Array(String)
        files = [] of String
        SCAN_DIRS.each do |dir|
          next unless Dir.exists?(dir)
          files.concat(Dir.glob(File.join(dir, "**", "*.cr")))
          files.concat(Dir.glob(File.join(dir, "**", "*.ecr")))
        end
        files.uniq.sort!
      end

      private def self.comment_line?(line : String) : Bool
        line.lstrip.starts_with?('#')
      end

      private def self.used_features(files : Array(String)) : Set(String)
        used = Set(String).new
        files.each do |path|
          File.read(path).each_line do |line|
            next if comment_line?(line)
            FEATURE_MATCHERS.each do |(feature, regex)|
              used << feature if line.matches?(regex)
            end
          end
        end
        used
      end

      private def self.require_target(line : String) : String?
        if m = line.match(/^\s*require\s+"([^"]+)"\s*(?:#.*)?$/)
          m[1]
        end
      end

      private def self.entry_candidates(files : Array(String)) : Array(String)
        candidates = files.dup
        candidates.concat(Dir.glob(File.join("script", "**", "*.cr"))) if Dir.exists?("script")
        candidates.concat(Dir.glob("*.cr"))
        candidates.uniq.sort!
      end

      private def self.planned_edits(files : Array(String), used : Set(String)) : Array(Edit)
        edits = [] of Edit
        wanted = FEATURES.select { |feature| used.includes?(feature) }
        return edits if wanted.empty?

        entry_candidates(files).each do |path|
          next unless File.file?(path)
          content = File.read(path)
          lines = content.split("\n", remove_empty: false)
          targets = [] of String
          require_saci_index = nil
          lines.each_with_index do |line, index|
            target = require_target(line)
            next unless target
            targets << target
            require_saci_index = index if target == "saci" && require_saci_index.nil?
          end
          is_entry = targets.includes?("saci") || targets.includes?("saci/all")
          next unless is_entry
          next if targets.includes?("saci/all")
          next if require_saci_index.nil?

          existing = Set(String).new
          targets.each do |target|
            if target.starts_with?("saci/")
              existing << target.lchop("saci/")
            end
          end
          missing = wanted.reject { |feature| existing.includes?(feature) }
          next if missing.empty?

          matched = lines[require_saci_index.not_nil!]
          indent = matched[/^\s*/]? || ""
          additions = missing.map { |feature| %(#{indent}require "saci/#{feature}") }
          new_content = insert_after_line(content, require_saci_index.not_nil!, additions)
          edits << Edit.new(path, content, new_content, missing)
        end
        edits
      end

      private def self.insert_after_line(content : String, index : Int32, additions : Array(String)) : String
        newline = content.includes?("\r\n") ? "\r\n" : "\n"
        lines = content.split(newline, remove_empty: false)
        updated = [] of String
        lines.each_with_index do |line, i|
          updated << line
          additions.each { |addition| updated << addition } if i == index
        end
        updated.join(newline)
      end

      private def self.unified_diff(path : String, old_content : String, new_content : String) : String
        old_lines = old_content.split('\n', remove_empty: false)
        new_lines = new_content.split('\n', remove_empty: false)
        old_lines.pop if old_lines.last? == ""
        new_lines.pop if new_lines.last? == ""

        prefix = 0
        while prefix < old_lines.size && prefix < new_lines.size && old_lines[prefix] == new_lines[prefix]
          prefix += 1
        end
        suffix = 0
        while suffix < old_lines.size - prefix && suffix < new_lines.size - prefix &&
              old_lines[old_lines.size - 1 - suffix] == new_lines[new_lines.size - 1 - suffix]
          suffix += 1
        end

        context = 3
        old_change_end = old_lines.size - suffix
        new_change_end = new_lines.size - suffix
        old_start = Math.max(prefix - context, 0)
        old_end = Math.min(old_change_end + context, old_lines.size)
        new_start = old_start
        new_end = Math.min(new_change_end + context, new_lines.size)
        old_count = old_end - old_start
        new_count = new_end - new_start
        old_line_no = old_count == 0 ? old_start : old_start + 1
        new_line_no = new_count == 0 ? new_start : new_start + 1

        String.build do |io|
          io.puts "--- a/#{path}"
          io.puts "+++ b/#{path}"
          io.puts "@@ -#{old_line_no},#{old_count} +#{new_line_no},#{new_count} @@"
          (old_start...prefix).each { |i| io.puts " #{old_lines[i]}" }
          (prefix...old_change_end).each { |i| io.puts "-#{old_lines[i]}" }
          (prefix...new_change_end).each { |i| io.puts "+#{new_lines[i]}" }
          (old_change_end...old_end).each { |i| io.puts " #{old_lines[i]}" }
        end
      end

      private def self.collect_custom_columns(files : Array(String)) : Set(String)
        types = Set(String).new
        BUILTIN_CUSTOM_TYPES.each { |type| types << type }
        files.each do |path|
          File.read(path).scan(/register_type\s*\(?\s*(?:::)?([A-Z][A-Za-z0-9_:]*)/) do |match|
            if raw = match[1]?
              types << raw.lchop("::")
            end
          end
        end

        columns = Set(String).new
        files.each do |path|
          File.read(path).each_line do |line|
            next if comment_line?(line)
            if match = line.match(/\bcolumn\s+([a-z_][a-z0-9_]*)\s*:\s*(?:::)?([A-Z][A-Za-z0-9_:]*)/)
              type = match[2].lchop("::")
              if types.includes?(type) || types.includes?(type.split("::").last)
                columns << match[1]
              end
            end
          end
        end
        columns
      end

      private def self.manual_issues(path : String, lines : Array(String), custom_columns : Set(String)) : Array(Issue)
        issues = [] of Issue
        lines.each_with_index do |line, index|
          next if comment_line?(line)
          line_no = index + 1
          if line.matches?(CUSTOM_OVERRIDE_RE)
            issues << Issue.new(path, line_no, "custom column type overrides read_value/cast_value; remove it and use the to_db_value/from_db_value hooks", "custom-column-types")
          end
          if line.matches?(REMOVED_CUSTOM_RE)
            issues << Issue.new(path, line_no, "Saci::Record::CustomValue/TypedValue was removed; custom values now use their database form", "custom-column-types")
          end
          if line.matches?(CURRENT_REGISTER_RE)
            issues << Issue.new(path, line_no, "CurrentAttributes.register/reset_for APIs were removed; declare attributes with `attribute` and call reset", "currentattributes-registration")
          end
          if line.matches?(STRUCT_SUBCLASS_RE)
            issues << Issue.new(path, line_no, "cookie jars, importmap pins and stimulus controller entries are structs now; do not subclass them", "value-object-structs")
          end
          if line.matches?(HYBRID_COOKIE_RE) && line.includes?("serializer")
            issues << Issue.new(path, line_no, "the :hybrid cookie serializer was removed; use :json (legacy raw cookie values are no longer read)", "hybrid-cookie-serializer")
          end
          if line.matches?(ROUTER_FIND_MUTATE_RE)
            issues << Issue.new(path, line_no, "Router#find/find_path share an empty params hash; dup it before mutating", "routerfind-shared-empty-hash")
          end
          if message = custom_column_access_issue(line, custom_columns)
            issues << Issue.new(path, line_no, message, "custom-column-types")
          end
        end
        issues
      end

      private def self.custom_column_access_issue(line : String, custom_columns : Set(String)) : String?
        return nil if custom_columns.empty?

        if line.includes?("read_attribute")
          extract_keys(line, /\bread_attribute\s*\(([^)]*)\)/).each do |key|
            if custom_columns.includes?(key)
              return "read_attribute(\"#{key}\") on a custom-type column now returns the database form; use the typed getter or Saci::Record.cast_custom"
            end
          end
        end

        if line.includes?("pluck")
          extract_keys(line, /\bpluck\s*\(([^)]*)\)/).each do |key|
            if custom_columns.includes?(key)
              return "pluck(:#{key}) on a custom-type column now returns the database form; map through Saci::Record.cast_custom for typed values"
            end
          end
        end

        if match = line.match(/\b(?:changes|changes_to_save|previous_changes|saved_changes|changed_attributes)\s*\[\s*(?::([a-z_][a-z0-9_]*)|["']([a-z_][a-z0-9_]*)["'])\s*\]/)
          key = match[1]? || match[2]?
          if key && custom_columns.includes?(key)
            return "changes/saved_changes for custom-type column '#{key}' now returns the database form; use the typed getter or `#{key}_was`"
          end
        end

        if match = line.match(/\b(?:attribute_was|attribute_previously_was|attribute_before_last_save)\s*\(\s*(?::([a-z_][a-z0-9_]*)|["']([a-z_][a-z0-9_]*)["'])/)
          key = match[1]? || match[2]?
          if key && custom_columns.includes?(key)
            return "attribute_was for custom-type column '#{key}' now returns the database form; use `#{key}_was` for the typed value"
          end
        end

        custom_columns.each do |key|
          if line.matches?(/(?<![A-Za-z0-9_])#{Regex.escape(key)}_change\b/) ||
             line.matches?(/\bsaved_change_to_#{Regex.escape(key)}(?![\w?])/)
            return "change helpers for custom-type column '#{key}' now return the database form; cast with Saci::Record.cast_custom if needed"
          end
        end
        nil
      end

      private def self.extract_keys(line : String, regex : Regex) : Array(String)
        keys = [] of String
        if match = line.match(regex)
          match[1].scan(/(?::([a-z_][a-z0-9_]*)|["']([a-z_][a-z0-9_]*)["'])/) do |key_match|
            if key = (key_match[1]? || key_match[2]?)
              keys << key
            end
          end
        end
        keys
      end

      private def self.raw_sql_issues(files : Array(String), notes : Array(String)) : Array(Issue)
        issues = [] of Issue
        unknown = [] of String
        sources = files.select(&.ends_with?(".cr")).to_h { |path| {path, File.read(path)} }
        numeric_columns = UpgradeRawSql.numeric_columns(sources.values + Dir.glob("db/**/*.sql").map { |path| File.read(path) })
        sources.each do |path, source|
          source.each_line.with_index(1) do |line, line_no|
            issues << raw_sql_issue(path, line_no) if !comment_line?(line) && line.matches?(/\bPG::Numeric\b/)
          end
          UpgradeRawSql.findings(source, numeric_columns).each do |finding|
            if finding.certain
              issues << raw_sql_issue(path, finding.line)
            else
              unknown << "#{path}:#{finding.line}"
            end
          end
        end
        unless unknown.empty?
          notes << "raw SQL results read as text whose column types could not be determined; only exact decimals changed (String to BigDecimal): #{unknown.join(", ")} (#{GUIDE_URL}#raw-sql-numeric-values)"
        end
        issues
      end

      private def self.raw_sql_issue(path : String, line_no : Int32) : Issue
        Issue.new(path, line_no, "raw SQL numeric results now decode as BigDecimal; do not treat them as String (use `as: Float64`, BigDecimal, or cast in SQL)", "raw-sql-numeric-values")
      end

      private def self.strong_etag_issues(files : Array(String), notes : Array(String)) : Array(Issue)
        issues = [] of Issue
        sources = files.to_h { |path| {path, File.read(path).lines} }
        strong = sources.select { |_, lines| lines.any? { |line| !comment_line?(line) && line.matches?(STRONG_ETAG_RE) } }
        return issues if strong.empty?

        sources.each do |path, lines|
          lines.each_with_index(1) do |line, line_no|
            next if comment_line?(line)
            if line.matches?(ETAG_FORMAT_RE) && !line.matches?(/W\\?\//)
              issues << Issue.new(path, line_no, "strong ETags are SHA-256 now: 64 hex digits instead of 16", "strong-etags")
            elsif strong.has_key?(path) && line.matches?(ETAG_DIGEST_RE)
              issues << Issue.new(path, line_no, "etag_digest only matches weak ETags now; use strong_etag_digest for strong ones", "strong-etags")
            end
          end
        end
        notes << "strong ETags are SHA-256 now; clients holding one from 0.13 revalidate once (#{GUIDE_URL}#strong-etags)"
        issues
      end

      # Runners generated before 0.14 have no `--ignore` option.
      private def self.schema_check_note(notes : Array(String)) : Nil
        runner = File.join("db", "migrate.cr")
        return unless File.file?(runner)
        content = File.read(runner)
        return if !content.includes?("check_schema!") || content.includes?("schema_check_ignore")
        schemas = Set(String).new
        Dir.glob("db/**/*.{cr,sql}").each do |path|
          File.read(path).scan(/\bCREATE(?:\s+|_)SCHEMA(?:\s+IF\s+NOT\s+EXISTS)?\s*\(?\s*[:"]?([a-z_][a-z0-9_]*)/i) { |match| schemas << match[1] }
        end
        return if schemas.empty?
        notes << "schema drift checks can skip schemas without models: set `Saci::Record.schema_check_ignore = #{schemas.to_a.sort!.inspect}` in #{runner}, keeping only the ones your models do not use (#{GUIDE_URL}#schema-drift-warnings)"
      end
    end
  end
end
