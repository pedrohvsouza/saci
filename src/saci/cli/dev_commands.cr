require "./inspect_command"

module Saci
  module CLI
    module Inspect
      # Reopened with richer argument parsing while keeping the original
      # `saci runner` interface (`-e CODE`, `FILE [args]`, `-- crystal flags`).
      module Runner
        ENV_NAMES = %w[development test production staging]

        # Crystal build options forwarded after `--`; non-option tokens there
        # are passed to the script instead, and options before `--` keep
        # their original meaning.
        CRYSTAL_FLAG_NAMES = %w[
          --release --debug --no-debug --no-codegen --cross-compile --stats
          --progress --time --no-color --error-trace --error-on-warnings
          --verbose --single-module --static --static-libc --link-flags
          --ld-flags --prelude --emit --format --output --target --mcpu
          --mattr --mcmodel --threads --warnings --exclude-warnings --define
          --include --lib --pass --codegen --gc --matching --ll
          --x86-asm-syntax --frame-pointers --stdin-filename -d -s -p -t -h
        ]
        CRYSTAL_VALUE_FLAGS = %w[
          --link-flags --ld-flags --prelude --emit --format --output --target
          --mcpu --mattr --mcmodel --threads --warnings --exclude-warnings
          --define --include --lib --pass --x86-asm-syntax --frame-pointers
          --stdin-filename --codegen -D -f -O
        ]

        # Parse runner arguments into env/source/script args/compiler flags.
        # `-e` accepts an environment name (`test`, `development`, ...) for
        # compatibility with `--env`; otherwise it is the legacy eval flag.
        def self.parse(args : Array(String)) : NamedTuple(
          env: String?, code: String?, file: String?, stdin: Bool,
          script_args: Array(String), crystal_flags: Array(String))
          env : String? = nil
          code : String? = nil
          code_explicit = false
          file : String? = nil
          stdin = false
          script_args = [] of String
          crystal_flags = [] of String
          forward = false
          expect_crystal_value = false
          i = 0

          while i < args.size
            a = args[i]
            if forward
              if expect_crystal_value
                crystal_flags << a
                expect_crystal_value = false
              elsif crystal_flag?(a)
                crystal_flags << a
                expect_crystal_value = crystal_flag_takes_value?(a)
              else
                script_args << a
              end
            elsif a == "--"
              forward = true
            elsif a == "--env"
              value = args[i + 1]? || raise Error.new("Missing value for --env. See `saci help runner`.")
              raise Error.new("Missing value for --env. See `saci help runner`.") if value.empty?
              env = value
              i += 1
            elsif a.starts_with?("--env=")
              value = a.split("=", 2)[1]
              raise Error.new("Missing value for --env. See `saci help runner`.") if value.empty?
              env = value
            elsif a == "--eval"
              raise Error.new("Pass either -e CODE or a file, not both.") if file
              code = args[i + 1]? || raise Error.new("Missing value for --eval. See `saci help runner`.")
              code_explicit = true
              i += 1
            elsif a.starts_with?("--eval=")
              raise Error.new("Pass either -e CODE or a file, not both.") if file
              code = a.split("=", 2)[1]
              code_explicit = true
            elsif a == "-e"
              value = args[i + 1]? || raise Error.new("Missing value for -e. See `saci help runner`.")
              if env_value?(value, args, i + 2)
                env = value
              else
                raise Error.new("Pass either -e CODE or a file, not both.") if file
                raise Error.new("Pass either -e CODE or --eval once.") if code
                code = value
                code_explicit = true
              end
              i += 1
            elsif a == "-"
              if code
                raise Error.new("Pass either -e CODE or a file, not both.")
              elsif file
                script_args << a
              else
                stdin = true
              end
            elsif a.starts_with?("-")
              raise Error.new("Unknown option '#{a}'. See `saci help runner`.")
            else
              if code
                if code_explicit
                  raise Error.new("Pass either -e CODE or a file, not both.")
                else
                  script_args << a
                end
              elsif stdin || file
                script_args << a
              elsif file_like?(a)
                file = a
              else
                code = a
              end
            end
            i += 1
          end

          {env: env, code: code, file: file, stdin: stdin,
           script_args: script_args, crystal_flags: crystal_flags}
        end

        def self.env_name?(value : String) : Bool
          ENV_NAMES.includes?(value)
        end

        def self.env_value?(value : String, args : Array(String), next_index : Int32) : Bool
          return true if env_name?(value)
          return false unless value.matches?(/\A[a-z][a-z0-9_-]*\z/)
          future_source?(args, next_index)
        end

        private def self.future_source?(args : Array(String), start : Int32) : Bool
          i = start
          while i < args.size
            a = args[i]
            break if a == "--"
            unless a.starts_with?("-")
              return true
            end
            i += 1 if a == "--env" || a == "--eval" || a == "-e"
            i += 1
          end
          false
        end

        private def self.file_like?(token : String) : Bool
          File.file?(token) || token.ends_with?(".cr") ||
            token.starts_with?("./") || token.starts_with?("../") || token.starts_with?("/")
        end

        def self.crystal_flag?(arg : String) : Bool
          return false unless arg.starts_with?("-")
          return true if CRYSTAL_FLAG_NAMES.includes?(arg)
          return true if CRYSTAL_FLAG_NAMES.any? { |flag| arg.starts_with?("#{flag}=") }
          arg.matches?(/\A-(?:D|O|f|I|L|l).+\z/)
        end

        private def self.crystal_flag_takes_value?(arg : String) : Bool
          CRYSTAL_VALUE_FLAGS.includes?(arg)
        end

        # Temporarily sets `APP_ENV` (and reloads dotenv for it) while the
        # block runs, restoring the previous environment afterwards.
        def self.with_env(env : String?, & : -> T) : T forall T
          return yield if env.nil? || env.empty?
          previous = ENV["APP_ENV"]?
          ENV["APP_ENV"] = env
          begin
            Saci::Dotenv.load!(env: env)
            yield
          ensure
            if previous
              ENV["APP_ENV"] = previous
            else
              ENV.delete("APP_ENV")
            end
            begin
              Saci::Dotenv.load!(env: previous || "development")
            rescue
            end
          end
        end

        def self.run(args : Array(String), input : IO = STDIN) : Int32
          if args == ["-h"] || args == ["--help"] || args == ["help"]
            puts help
            return 0
          end
          parsed = parse(args)
          if code = parsed[:code]
            run_code(code, parsed[:script_args], parsed[:crystal_flags], env: parsed[:env])
          elsif parsed[:stdin]
            run_stdin(input, parsed[:script_args], parsed[:crystal_flags], env: parsed[:env])
          elsif file = parsed[:file]
            run_file(file, parsed[:script_args], parsed[:crystal_flags], env: parsed[:env])
          else
            raise Error.new("Usage: saci runner [--env=ENV] (-e CODE | - | FILE | CODE) [args] [-- crystal flags]")
          end
        end

        def self.help : String
          <<-HELP
          Usage:
            saci runner [--env=ENV] -e CODE [args] [-- crystal flags]
            saci runner [--env=ENV] CODE [args] [-- crystal flags]
            saci runner [--env=ENV] - [args] [-- crystal flags]
            saci runner [--env=ENV] FILE [args] [-- crystal flags]

          Runs code/file/stdin in app context (models loaded, DB connected, server never booted).
          --env=ENV (or -e test/development/production/staging) sets APP_ENV for the run.
          `-` reads the program from standard input. Arguments after FILE are passed as ARGV;
          after `--`, options go to crystal build and non-options are also passed as ARGV.
          Loads every directory under src/ unless config/application.yml lists load_paths.
          HELP
        end

        def self.run_code(code : String, script_args : Array(String) = [] of String,
                          crystal_flags : Array(String) = [] of String, env : String? = nil) : Int32
          with_env(env) do
            exec_source("runner", wrapper_source(code_body: code), script_args, crystal_flags)
          end
        end

        def self.run_stdin(input : IO = STDIN, script_args : Array(String) = [] of String,
                           crystal_flags : Array(String) = [] of String, env : String? = nil) : Int32
          run_code(input.gets_to_end, script_args, crystal_flags, env: env)
        end

        def self.run_file(file : String, script_args : Array(String) = [] of String,
                          crystal_flags : Array(String) = [] of String, env : String? = nil) : Int32
          raise Error.new("File #{file} not found.") unless File.exists?(file)
          with_env(env) do
            exec_source("runner", wrapper_source(require_file: file), script_args, crystal_flags)
          end
        end
      end

      # Reopened with multi-line input, meta-commands and persistent history.
      # Non-interactive stdin still works: every submitted expression is
      # compiled and run in app context (Crystal has no runtime eval).
      module Console
        HISTORY_FILE  = File.join("tmp", ".saci_console_history")
        HISTORY_LIMIT = 500

        def self.run(args : Array(String), input : IO = STDIN, output : IO = STDOUT) : Int32
          if args == ["-h"] || args == ["--help"] || args == ["help"]
            output.puts help
            return 0
          end
          parsed = Runner.parse(args)
          if code = parsed[:code]
            Runner.run_code(code, parsed[:script_args], parsed[:crystal_flags], env: parsed[:env])
          elsif parsed[:stdin]
            Runner.run_stdin(input, parsed[:script_args], parsed[:crystal_flags], env: parsed[:env])
          elsif file = parsed[:file]
            Runner.run_file(file, parsed[:script_args], parsed[:crystal_flags], env: parsed[:env])
          else
            repl(input, output, env: parsed[:env], script_args: parsed[:script_args],
              crystal_flags: parsed[:crystal_flags])
          end
        end

        def self.help : String
          <<-HELP
          Usage: saci console [--env=ENV] [-e CODE | FILE [args] [-- crystal flags]]

          No args starts the console (each expression is compiled and run in app context;
          `exit` quits). --env=ENV (or -e test/development/production/staging) sets APP_ENV.
          Inside the console, :help lists commands (:models, :routes, :sql on|off, :env,
          :clear, :history). Multi-line blocks continue with a `*` prompt, and history is
          saved to tmp/.saci_console_history (last 500 lines).
          HELP
        end

        def self.history_path : String
          HISTORY_FILE
        end

        def self.short_env(env : String) : String
          case env
          when "development" then "dev"
          when "production"  then "prod"
          else                    env
          end
        end

        def self.prompt(env : String = Saci.env, continuation : Bool = false) : String
          "saci(#{short_env(env)})#{continuation ? "*" : ">"} "
        end

        # Returns `{command, arguments}` for a `:meta` line, or nil for code.
        def self.parse_meta(line : String) : Tuple(String, Array(String))?
          stripped = line.strip
          return nil unless stripped.starts_with?(":")
          parts = stripped[1..].split(/\s+/).reject(&.empty?)
          return {"", [] of String} if parts.empty?
          {parts[0].downcase, parts[1..]}
        end

        # True when `source` is a complete expression/block. Tracks keyword
        # blocks (`def`, `do`, `if`, `case`, ...) and (), [], {} pairs while
        # skipping strings, comments and symbols.
        def self.complete?(source : String) : Bool
          chars = source.chars
          blocks = 0
          brackets = 0
          in_single = false
          in_double = false
          in_comment = false
          escaped = false
          line_start = true
          prev_token = ""
          i = 0

          while i < chars.size
            ch = chars[i]
            if in_comment
              if ch == '\n'
                in_comment = false
                line_start = true
                prev_token = ""
              end
              i += 1
              next
            end
            if in_single
              if escaped
                escaped = false
              elsif ch == '\\'
                escaped = true
              elsif ch == '\''
                in_single = false
              end
              i += 1
              next
            end
            if in_double
              if escaped
                escaped = false
              elsif ch == '\\'
                escaped = true
              elsif ch == '"'
                in_double = false
              end
              i += 1
              next
            end

            case ch
            when '#'
              in_comment = true
              i += 1
              next
            when '\''
              in_single = true
              line_start = false
              i += 1
              next
            when '"'
              in_double = true
              line_start = false
              i += 1
              next
            when '\n'
              line_start = true
              prev_token = ""
              i += 1
              next
            when '(', '[', '{'
              brackets += 1
              line_start = false
              prev_token = ch.to_s
              i += 1
              next
            when ')', ']', '}'
              brackets -= 1 if brackets > 0
              line_start = false
              prev_token = ch.to_s
              i += 1
              next
            end

            if ch.whitespace?
              i += 1
              next
            end

            if identifier_start?(ch)
              start = i
              while i < chars.size && identifier_char?(chars[i])
                i += 1
              end
              word = String.build do |io|
                j = start
                while j < i
                  io << chars[j]
                  j += 1
                end
              end
              if word == "end"
                blocks -= 1 if blocks > 0
              elsif {"def", "class", "module", "case", "begin", "do", "for", "select"}.includes?(word)
                blocks += 1
              elsif {"if", "unless", "while", "until"}.includes?(word)
                if line_start || {"=", "(", "[", "{", ",", "do", "then", "else", "elsif", "when", "and", "or", "not"}.includes?(prev_token)
                  blocks += 1
                end
              end
              prev_token = word
              line_start = false
              next
            end

            if ch == ':' && i + 1 < chars.size && (identifier_start?(chars[i + 1]) || chars[i + 1] == '_')
              i += 1
              while i < chars.size && identifier_char?(chars[i])
                i += 1
              end
              prev_token = ":sym"
              line_start = false
              next
            end

            line_start = false
            prev_token = ch.to_s
            i += 1
          end

          blocks <= 0 && brackets <= 0
        end

        private def self.identifier_start?(ch : Char) : Bool
          ('a'..'z').includes?(ch) || ('A'..'Z').includes?(ch) || ch == '_'
        end

        private def self.identifier_char?(ch : Char) : Bool
          identifier_start?(ch) || ('0'..'9').includes?(ch) || ch == '?' || ch == '!'
        end

        def self.load_history(path : String = HISTORY_FILE) : Array(String)
          return [] of String unless File.file?(path)
          lines = File.read_lines(path).map(&.chomp)
          lines.size > HISTORY_LIMIT ? lines.last(HISTORY_LIMIT) : lines
        rescue
          [] of String
        end

        def self.save_history(path : String = HISTORY_FILE, lines : Array(String) = [] of String) : Nil
          return if lines.empty?
          Dir.mkdir_p(File.dirname(path))
          kept = lines.size > HISTORY_LIMIT ? lines.last(HISTORY_LIMIT) : lines
          File.write(path, kept.join("\n") + "\n")
        rescue
        end

        private def self.append_history(history : Array(String), lines : Enumerable(String)) : Nil
          lines.each do |line|
            history << line.chomp unless line.strip.empty?
          end
          while history.size > HISTORY_LIMIT
            history.shift
          end
        end

        def self.repl(input : IO = STDIN, output : IO = STDOUT, env : String? = nil,
                      script_args : Array(String) = [] of String,
                      crystal_flags : Array(String) = [] of String,
                      history_path : String = HISTORY_FILE) : Int32
          Runner.with_env(env) do
            history = load_history(history_path)
            output.puts "Saci console (APP_ENV=#{Saci.env}) — :help for commands, exit to quit."
            output.flush

            pending = [] of String
            loop do
              continuation = !pending.empty?
              output.print prompt(Saci.env, continuation)
              output.flush
              line = input.gets
              if line.nil?
                output.puts if continuation
                break
              end
              raw = line.chomp
              stripped = raw.strip

              if pending.empty?
                break if stripped == "exit" || stripped == "quit" || stripped == ":exit" || stripped == ":quit"
                next if stripped.empty?
                if parsed = parse_meta(stripped)
                  name, _args = parsed
                  handle_meta(stripped, output, history)
                  unless name == "history"
                    append_history(history, stripped.lines)
                    save_history(history_path, history)
                  end
                  next
                end
                pending << raw
              else
                pending << raw
              end

              source = pending.join("\n")
              next unless complete?(source)

              pending.clear
              append_history(history, source.lines)
              save_history(history_path, history)
              begin
                Runner.run_code(source, script_args, crystal_flags)
              rescue ex : Error
                output.puts "error: #{ex.message}"
              rescue ex
                output.puts "error: #{ex.message}"
              end
            end
            0
          end
        end

        def self.handle_meta(line : String, output : IO = STDOUT, history : Array(String) = [] of String) : Bool
          parsed = parse_meta(line)
          return false unless parsed
          name, args = parsed

          case name
          when "help", "h", "?"
            output.puts meta_help
          when "models"
            rows = models
            if rows.empty?
              output.puts "No models found."
            else
              output.puts "Models:"
              width = rows.map(&.[0].size).max
              rows.each { |(model, table)| output.puts "  #{model.ljust(width)}  #{table}" }
            end
          when "routes"
            rows = routes_rows
            if rows.empty?
              output.puts "No router loaded."
            else
              width = rows.map(&.[1].size).max
              rows.each do |(verb, path, target)|
                output.puts "#{verb.ljust(6)} #{path.ljust(width)} #{target}"
              end
            end
          when "sql"
            case args.first?.try(&.downcase)
            when "on", "true", "1"
              set_sql_logging(true)
              output.puts "SQL query logging: on"
            when "off", "false", "0"
              set_sql_logging(false)
              output.puts "SQL query logging: off"
            when nil
              output.puts "SQL query logging: #{Saci.log_queries ? "on" : "off"}"
            else
              output.puts "Usage: :sql on|off"
            end
          when "env"
            output.puts "Environment: #{Saci.env}"
            output.puts "Database adapters:"
            database_adapters.each do |(name, adapter)|
              output.puts "  #{name}: #{adapter}"
            end
          when "clear"
            output.print "\e[2J\e[H"
            if output.is_a?(IO::FileDescriptor) && output.tty?
              output.flush
            else
              output.puts "Console cleared."
            end
          when "history"
            limit = args.first?.try(&.to_i?) || history.size
            limit = HISTORY_LIMIT if limit > HISTORY_LIMIT
            shown = history.last(limit)
            if shown.empty?
              output.puts "No history yet."
            else
              output.puts "Console history:"
              start = history.size - shown.size + 1
              shown.each_with_index do |entry, index|
                output.puts "#{(start + index).to_s.rjust(4)}  #{entry}"
              end
            end
          else
            output.puts "Unknown command :#{name}. Type :help for available commands."
          end
          true
        end

        def self.meta_help : String
          <<-HELP
          Console commands:
            :help            show this help
            :models          list registered models and their table names
            :routes          show app routes (router or static routes)
            :sql on|off      toggle SQL query logging (Saci.log_queries)
            :env             show APP_ENV and database adapter(s)
            :clear           clear the screen
            :history [N]     show recent console history
            exit, quit       leave the console

          Tips:
            - Multi-line blocks (def/do/if/case/begin, (), [], {}) continue with a * prompt.
            - Each submitted expression is compiled and run in app context.
            - History is saved to tmp/.saci_console_history (last 500 lines).
          HELP
        end

        def self.set_sql_logging(enabled : Bool) : Bool
          Saci.log_queries = enabled
          ENV["SACI_LOG_QUERIES"] = enabled ? "1" : "0"
          Saci.log_queries
        end

        def self.models : Array(Tuple(String, String))
          rows = {} of String => String
          Saci::Record.models.each do |model|
            name = model.name
            next if name.empty? || name.starts_with?("Saci::")
            rows[name] = model.table_name
          end
          scan_models.each do |(name, table)|
            rows[name] ||= table
          end
          result = rows.to_a
          result.sort_by!(&.[0])
          result
        end

        private def self.scan_models : Array(Tuple(String, String))
          files = [] of String
          files.concat(Dir.glob("src/models/**/*.cr"))
          begin
            Util.load_paths.each do |entry|
              if Dir.exists?(entry)
                files.concat(Dir.glob(File.join(entry, "**", "*.cr")))
              elsif File.file?(entry) && entry.ends_with?(".cr")
                files << entry
              end
            end
          rescue
          end
          files.uniq!

          classes = {} of String => Tuple(String, String?)
          files.each do |path|
            source = begin
              File.read(path)
            rescue
              next
            end
            matches = [] of Tuple(String, String, Int32, Int32)
            source.scan(/\bclass\s+([A-Z][\w:]*)\s*<\s*([A-Z][\w:]*)/) do |match|
              matches << {match[1], match[2], match.begin(0), match.end(0)}
            end
            matches.each_with_index do |(name, superclass, _start, body_start), index|
              body_end = index + 1 < matches.size ? matches[index + 1][2] : source.size
              body = source[body_start...body_end]
              explicit = nil
              if match = body.match(/\bself\.table_name\s*=\s*["']([^"']+)["']/)
                explicit = match[1]
              elsif match = body.match(/\b(?:table_name|table)\s*\(?\s*["']([^"']+)["']/)
                explicit = match[1]
              end
              classes[name] = {superclass, explicit}
            end
          end

          found = {} of String => String
          changed = true
          while changed
            changed = false
            classes.each do |name, (superclass, explicit)|
              next if found.has_key?(name)
              next if name.split("::").last == "ApplicationRecord"
              next unless base_model_class?(superclass) || found.has_key?(superclass)
              found[name] = explicit || Saci::Record::Inflector.tableize(name)
              changed = true
            end
          end
          result = found.to_a
          result.sort_by!(&.[0])
          result
        end

        private def self.base_model_class?(name : String) : Bool
          return true if name == "ApplicationRecord" || name.ends_with?("ApplicationRecord")
          name == "Saci::Record::Base" || name == "Record::Base" || name == "Base"
        end

        def self.routes_rows : Array(Tuple(String, String, String))
          if router = Saci::Routes.current_router
            return router.route_rows
          end
          begin
            name = Util.shard_name(Dir.current)
            source = Routes.locate!(name)
            rows = Routes.parse(File.read(source))
            return rows.map { |row| {row.verb, row.path, row.target} }
          rescue
            return [] of Tuple(String, String, String)
          end
        end

        def self.database_adapters(env : String = Saci.env) : Array(Tuple(String, String))
          adapters = [] of Tuple(String, String)
          primary : String? = nil
          begin
            if url = Saci::ConfigFile.database_url(env)
              primary = normalize_adapter(url)
            end
          rescue
          end
          if primary.nil?
            if url = ENV["DATABASE_URL"]?
              primary = normalize_adapter(url)
            end
          end
          if primary.nil?
            primary = begin
              if app = Util.app_name?
                Util.db_kind(app)
              else
                "sqlite"
              end
            rescue
              "sqlite"
            end
          end
          adapters << {"primary", normalize_adapter(primary.not_nil!)}

          named = [] of Tuple(String, String)
          ENV.each do |key, value|
            next unless key.starts_with?("DATABASE_URL_")
            suffix = key["DATABASE_URL_".size..]
            next if suffix.empty? || suffix == "TEST"
            scheme = value.split("://", 2).first?
            next unless scheme
            named << {suffix.downcase, normalize_adapter(scheme)}
          end
          adapters.concat(named.sort_by(&.[0]).uniq)
          adapters
        end

        def self.normalize_adapter(value : String) : String
          raw = (value.includes?("://") ? value.split("://", 2).first : value).downcase
          case raw
          when "sqlite", "sqlite3"                 then "sqlite"
          when "postgres", "postgresql", "postgis" then "postgres"
          when "mysql", "mysql2", "trilogy"        then "mysql"
          else                                          raw
          end
        end
      end
    end
  end
end
