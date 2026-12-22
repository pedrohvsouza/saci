require "./tasks"
require "./ci"
require "./db_tasks"
require "./cli/util"
require "./cli/new_command"
require "./cli/generate_command"
require "./cli/destroy_command"
require "./cli/serve_command"
require "./cli/schema_command"
require "./cli/schema_check_command"
require "./cli/test_command"
require "./cli/secret_command"
require "./cli/credentials_command"
require "./cli/inspect_command"
require "./cli/task_command"
require "./cli/db_task_command"
require "./cli/info_command"
require "./cli/ci_command"
require "./cli/app_update_command"
require "./cli/upgrade_command"
require "./cli/watch"
require "./cli/frontend"

require "./cli/util"
require "./cli/new_command"
require "./cli/generate_command"
require "./cli/destroy_command"
require "./cli/serve_command"
require "./cli/schema_command"
require "./cli/schema_check_command"
require "./cli/test_command"
require "./cli/secret_command"
require "./cli/credentials_command"
require "./cli/inspect_command"
require "./cli/task_command"
require "./cli/db_task_command"
require "./cli/info_command"
require "./cli/ci_command"
require "./cli/app_update_command"
require "./cli/importmap_command"
require "./cli/assets_command"
require "./cli/views_check_command"
require "./cli/watch"
require "./cli/dev_commands"

module Saci
  # :nodoc:
  # Command-line interface (`saci new/generate/serve/db:migrate/...`).
  module CLI
    # `saci doctor [--strict] [--json]` — rich environment, toolchain, shard
    # and opt-in feature diagnostics without compiling. Delegates the checks
    # to `Saci::Deploy.doctor` (extended mode) so the framework CLI and the
    # generated `bin/doctor` share one implementation.
    module Doctor
      def self.run(args : Array(String), io : IO = STDOUT, error : IO = STDERR) : Int32
        strict = false
        json = false
        args.each do |arg|
          case arg
          when "--strict" then strict = true
          when "--json"   then json = true
          when "-h", "--help"
            io.puts CLI.help_text("doctor")
            return 0
          else
            raise Error.new("Unknown option '#{arg}'. See `saci help doctor`.")
          end
        end
        Saci::Deploy.doctor(io, strict: strict, json: json, extended: true)
      end
    end

    # Database tasks print a summary, not every query. `--verbose` (before
    # any `--` compiler flags) or an explicit SACI_LOG_QUERIES brings the SQL
    # log back.
    def self.quiet_sql_logs(cmd : String?, args : Array(String)) : Array(String)
      return args unless cmd && cmd.starts_with?("db:")
      split = args.index("--") || args.size
      own = args[0, split]
      if own.includes?("--verbose")
        ENV["SACI_LOG_QUERIES"] = "1"
        return own.reject("--verbose") + args[split..]
      end
      ENV["SACI_LOG_QUERIES"] = "0" unless ENV.has_key?("SACI_LOG_QUERIES")
      args
    end

    def self.run(argv : Array(String), error : IO = STDERR) : Int32
      args = argv.dup
      cmd = args.shift?
      env = cmd == "test" || cmd == "t" || cmd == "db:test:prepare" ? "test" : ENV.fetch("APP_ENV", "development")
      Saci::Dotenv.load!(env: env)
      args = quiet_sql_logs(cmd, args)
      if warning = Util.version_warning
        error.puts warning
      end
      case cmd
      when nil, "-h", "--help", "help"
        puts help_text(args.first?)
        0
      when "-v", "--version", "version"
        puts "saci #{Saci::VERSION}"
        0
      when "new"
        New.run(args)
      when "generate", "g"
        Generate.run(args)
      when "destroy"
        Destroy.run(args)
      when "serve", "server", "s"
        Serve.run(args)
      when "test", "t"
        Test.run(args)
      when "db"
        if args.empty? || args == ["-h"] || args == ["--help"]
          puts Db.help
          0
        else
          raise Error.new("Unknown db task '#{args.first}'. See `saci help db`.")
        end
      when "db:migrate", "db:migrate:up"
        Db.run(args, "up")
      when "db:rollback", "db:migrate:down"
        Db.run(args, "down")
      when "db:schema:dump"
        Schema.run(args, "dump")
      when "db:schema:load"
        Schema.run(args, "load")
      when "db:schema:check"
        SchemaCheck.run(args)
      when "db:prepare", "db:setup", "db:reset", "db:version", "db:migrate:status",
           "db:fixtures:load", "db:seed:replant", "db:schema:cache:dump",
           "db:test:prepare", "db:create", "db:drop"
        Db.run_action(cmd.not_nil!.sub("db:", ""), args)
      when "secret"
        Secret.run(args)
      when "routes"
        Inspect::Routes.run(args)
      when "views:check"
        ViewsCheck.run(args)
      when "runner"
        Inspect::Runner.run(args)
      when "console"
        Inspect::Console.run(args)
      when "db:seed"
        Inspect::Seed.run(args)
      when "task", "tasks", "rake"
        TaskCommand.run(args)
      when "task:list"
        TaskCommand.run(["list"] + args)
      when "task:run"
        TaskCommand.run(["run"] + args)
      when "importmap", "importmap:help"
        puts ImportmapCommand.help
        0
      when "importmap:install"
        ImportmapCommand.run(["install"] + args)
      when "importmap:json"
        ImportmapCommand.run(["json"] + args)
      when "importmap:pin"
        ImportmapCommand.run(["pin"] + args)
      when "importmap:pin_all_from"
        ImportmapCommand.run(["pin_all_from"] + args)
      when "assets:precompile"
        AssetsCommand.run(args, "precompile")
      when "assets:clobber"
        AssetsCommand.run(args, "clobber")
      when "ci"
        CICommand.run(args)
      when "app:update"
        AppUpdate.run(args)
      when "doctor"
        Doctor.run(args, error: error)
      when "upgrade"
        Upgrade.run(args)
      when "about"
        Info.about(args)
      when "stats"
        Info.stats(args)
      when "notes"
        Info.notes(args)
      when "middleware"
        Info.middleware(args)
      when "initializers"
        Info.initializers(args)
      when "initializers:run"
        Info.initializers_run(args)
      when "dbconsole"
        Info.dbconsole(args)
      when "dev:cache"
        Info.dev_cache(args)
      when "log:clear"
        Info.log_clear(args)
      when "tmp:clear"
        Info.tmp_clear(args)
      when "time:zones", "time:zones:all"
        Info.time_zones(args)
      when "restart"
        Info.restart(args)
      when "credentials:show"
        Credentials.run(args, "show")
      when "credentials:edit"
        Credentials.run(args, "edit")
      when "credentials:keygen"
        Credentials.run(args, "keygen")
      when "credentials:fetch"
        Credentials.run(args, "fetch")
      when "credentials:get"
        Credentials.run(args, "get")
      when "credentials:set"
        Credentials.run(args, "set")
      when "credentials:unset"
        Credentials.run(args, "unset")
      else
        error.puts "Unknown command '#{cmd}'.\n"
        puts help_text(nil)
        1
      end
    rescue ex : Error
      error.puts "error: #{ex.message}"
      1
    end

    def self.help_text(topic : String?) : String
      case topic
      when "new"
        "Usage: saci new APP_NAME [--db=sqlite|postgres|mysql] [--geo] [--frontend=solid] [--saci-path PATH] [--skip-shards] [--skip-git] [--devcontainer]\n\nGenerates a runnable app skeleton in ./APP_NAME (--db picks driver deps + require lines + URL defaults; --geo adds the PostGIS geo feature; --frontend=solid adds a SolidJS frontend; --devcontainer writes a .devcontainer setup).\nCustom app templates (`--template`) are not supported; use `saci new` then `saci app:update` for existing apps."
      when "generate", "g"
        <<-HELP
        Usage:
          saci generate KIND NAME [args...] [--pretend] [--force] [--no-spec]

        Kinds:
          model NAME [field:type ...]          model + migration + spec
          controller NAME [action ...]         controller + request spec
          migration NAME [field:type ...]      migration (AddXToY, AddIndex...)
          scaffold NAME [field:type ...]       model + migration + controller + views + specs
          scaffold_controller NAME [field:type ...] controller + ECR views (existing model)
          resource NAME [field:type ...]       model + migration + JSON controller + route helper
          admin NAME [field:type ...]          namespaced admin scaffold (search/sort/pages)
          channel NAME                         cable channel (+ spec)
          job NAME                             job (+ spec)
          mailer NAME                          mailer (+ spec)
          authentication [USER]                sessions + password reset + User model/migration
          otp                                  OTP codes table migration
          task NAME                            lib/tasks/<name>.cr (reports:daily -> subdirs)
          helper NAME                          src/helpers/<name>_helper.cr
          test NAME                            spec/models/<name>_test.cr skeleton
          integration_test NAME                spec/integration/<name>_test.cr skeleton
          system_test NAME                     spec/system/<name>_test.cr browser spec
          benchmark NAME                       benchmarks/<name>_benchmark.cr
          application_record                   src/models/application_record.cr

        Field types: string, text, integer, bigint, float, boolean, datetime.
        Migration names: AddXToY emits add_column; AddIndex... (or --unique) emits add_index.
        Flags: --pretend prints would-be writes; --force overwrites without prompting;
        --no-spec/--no-test, --no-migration, --no-model, --no-controller, --no-views,
        --no-route, --no-mailer skip those artifacts.
        --database=NAME writes migrations to db/<name>_migrate/ (a named DB's own set).
        Examples:
          saci g model Post title:string views:integer published:boolean
          saci g scaffold Post title:string
          saci g resource Post title:string
          saci g authentication
          saci g authentication --scope=staff
          saci g task reports:daily
        HELP
      when "serve", "server", "s"
        "Usage: saci serve [--port N] [--host [H]] [--release] [--watch] [--watch-interval SECS] [--vite] [--vite-port N] [--no-vite] [--mt] [--workers N] [-- extra crystal args]\n\nRuns src/<app>.cr with crystal run (PORT/HOST env are set for the app). --host alone binds every interface (0.0.0.0) and prints the Network URLs other devices on the local network can open. With --watch, rebuilds and restarts on file changes. --vite starts the Vite dev server from frontend/ (npm run dev, installing dependencies if needed), detects its URL (falling back to --vite-port, default 5173), exports SACI_VITE_DEV_SERVER to the app and stops Vite when Saci exits; --watch uses Vite automatically when frontend/package.json has a dev script (--no-vite disables that). In development Saci's CSP automatically allows the dev server origin unless Saci::Vite.csp_auto = false. With --mt, compiles with multithreading (-Dexecution_context) and enables it at boot via SACI_MT."
      when "db:migrate"
        "Usage: saci db:migrate [--all|--database=NAME]\n\nRuns pending migrations in db/migrate/ (keeps db/migrations.cr in sync first). With --database=NAME, migrates only that named DB from db/<name>_migrate/. With --all, migrates primary + all named DBs, each with its own migrations. --verbose prints every SQL statement."
      when "db:rollback"
        "Usage: saci db:rollback [STEPS] [--all|--database=NAME]\n\nRolls back the last STEPS migrations (default 1). With --database=NAME, rolls back only that named DB. With --all, rolls back on all databases."
      when "db:schema:dump"
        "Usage: saci db:schema:dump [--all|--database=NAME] [-- crystal flags]\n\nDumps the schema to db/schema.cr (standalone runnable, portable across SQLite/PostgreSQL/MySQL). With --all, dumps primary + named DBs (registered via DATABASE_URL_<NAME> env vars) into per-database sections. With --database=NAME, dumps only that named DB (its migrations live in db/<name>_migrate/) to db/<name>_schema.cr, connecting through DATABASE_URL_<NAME> (else db/<app>_<name>_<env>)."
      when "db:schema:load"
        "Usage: saci db:schema:load [--database=NAME] [-- crystal flags]\n\nLoads db/schema.cr (runs it with crystal run), recreating tables + indexes. Repeatable on a fresh database. With --database=NAME, loads db/<name>_schema.cr into that named DB."
      when "db:schema:check"
        "Usage: saci db:schema:check [--all] [--ignore=SCHEMA_OR_TABLE]...\n\nWarns when the database and the models disagree (missing tables/columns on either side). Exits 1 when drift is found, 0 when clean. With --all, checks primary + all named DBs. --ignore skips schemas or tables meant to have no models (repeatable or comma-separated)."
      when "secret"
        "Usage: saci secret\n\nPrints a random secret for SECRET_KEY_BASE."
      when "importmap", "importmap:help", "importmap:install", "importmap:json", "importmap:pin", "importmap:pin_all_from"
        ImportmapCommand.help
      when "routes"
        Inspect::Routes.help
      when "views:check"
        ViewsCheck.help
      when "runner"
        Inspect::Runner.help
      when "console"
        Inspect::Console.help
      when "db:seed"
        Inspect::Seed.help
      when "credentials:show", "credentials:edit", "credentials:keygen"
        "Usage: saci credentials:show | credentials:edit [EDITOR] | credentials:keygen\n\nShows, edits ($EDITOR) or generates the key for the encrypted credentials file."
      when "credentials:fetch", "credentials:get"
        "Usage: saci credentials:fetch KEY [--to PATH|--write PATH]\n\nPrints (or writes) a (dotted) key from encrypted credentials. Exits 1 when the key is missing. `credentials:get` is an alias."
      when "credentials:set", "credentials:unset"
        "Usage: saci credentials:set KEY VALUE | credentials:set KEY --stdin | credentials:unset KEY\n\nWrites or removes a (dotted) key in the encrypted credentials without an editor (`moderation.password`). --stdin reads the value from standard input, keeping it out of shell history."
      when "destroy"
        <<-HELP
        Usage: saci destroy KIND NAME [--pretend] [--force]

        Removes the files a generator created:
          destroy model Post            destroy controller Posts
          destroy migration AddBioToUsers
          destroy scaffold Post         destroy resource Post
          destroy scaffold_controller Posts
          destroy channel Chat          destroy job Welcome
          destroy mailer User           destroy authentication
          destroy helper Posts          destroy task reports:daily
          destroy test Post             destroy integration_test Posts
          destroy system_test Checkout  destroy benchmark Post
          destroy application_record

        Modified files prompt before removal; --force removes without prompting;
        --pretend prints the plan only. Empty component directories are pruned,
        directories with unrelated files are kept, and db/migrations.cr is rebuilt.
        HELP
      when "task", "tasks", "task:list", "task:run", "rake"
        TaskCommand.help
      when "assets:precompile", "assets:clobber", "assets"
        AssetsCommand.help
      when "ci"
        CICommand.help
      when "app:update"
        AppUpdate.help
      when "doctor"
        "Usage: saci doctor [--strict] [--json]\n\nRuns environment, toolchain and project diagnostics without compiling:\n  SECRET_KEY_BASE / config/master.key + credentials (warning in dev, error in prod)\n  DATABASE_URL / config/database.yml validity and SQLite path writability\n  writable storage/, log/ and tmp/\n  Crystal and fast linker (ld.lld vs GNU ld)\n  shard.yml / shard.lock and the pinned Saci version\n  opt-in 0.14 features used in src/ without their require \"saci/...\" line\n\nExits 0 when everything passes (warnings are advisory); --strict exits 1 on\nwarnings too; --json prints a machine-readable report."
      when "upgrade"
        Upgrade.help
      when "db", "db:prepare", "db:setup", "db:reset", "db:version", "db:migrate:status",
           "db:fixtures:load", "db:seed:replant", "db:schema:cache:dump",
           "db:test:prepare", "db:create", "db:drop"
        Db.help
      when "about"
        "Usage: saci about\n\nPrints Saci/Crystal versions plus the app name, environment and database URL."
      when "stats"
        "Usage: saci stats\n\nPrints file/line counts per source directory (Rails `stats` equivalent)."
      when "notes"
        "Usage: saci notes\n\nLists TODO/FIXME/OPTIMIZE notes in src/, spec/, config/, db/ and lib/."
      when "middleware"
        "Usage: saci middleware\n\nLists the HTTP handler chain (websocket handler + Saci::Handler)."
      when "initializers", "initializers:run"
        "Usage: saci initializers | saci initializers:run NAME|all\n\nLists config/initializers/*.cr, or runs them in app context."
      when "dbconsole"
        "Usage: saci dbconsole [--open] [--all]\n\nPrints the database connection URL; --open launches sqlite3 for SQLite databases."
      when "dev:cache"
        "Usage: saci dev:cache [--on|--off]\n\nToggles tmp/caching-dev.txt (development cache flag)."
      when "log:clear"
        "Usage: saci log:clear\n\nTruncates every log/*.log file."
      when "tmp:clear"
        "Usage: saci tmp:clear\n\nClears tmp/cache, tmp/pids, tmp/sockets and stale tmp files."
      when "time:zones", "time:zones:all"
        "Usage: saci time:zones [--local]\n\nLists available time zones (from tzdata, or a compact fallback list)."
      when "restart"
        "Usage: saci restart\n\nTouches tmp/restart.txt so watchers/process managers restart the app."
      when "test", "t"
        <<-HELP
        Usage: saci test [spec files|dirs|file:line] [options] [-- crystal compiler flags]

        Runs the app's spec suite. Uses the test database via APP_ENV=test.

        The whole suite is compiled once into tmp/.saci-test/specs and reused
        until a file in src/, spec/, config/, db/ or shard.yml/shard.lock
        changes, so running another file or line needs no compile.

          --watch      rerun the same specs after every change
          --rebuild    compile even when nothing changed

        Spec runner options (--fail-fast, -e NAME, --order random, --tag TAG,
        -v, -p, --junit_output DIR, ...) are passed to the spec binary; any
        other option (--error-trace, -Dflag, ...) goes to the compiler.
        HELP
      else
        <<-HELP
        Saci #{Saci::VERSION} — Rails-compatible web framework for Crystal.

        Usage: saci COMMAND [args]

          new APP_NAME              generate a new app skeleton (--db=sqlite|postgres|mysql)
          generate (g) KIND ...     generate models, controllers, scaffolds, tasks, ...
          destroy KIND NAME ...     remove generator output (see `saci help destroy`)
          serve (s)                 run the app (see `saci help serve`)
          test (t)                  run the spec suite (see `saci help test`)
          task:list / task NAME     list/run lib/tasks/**/*.cr user tasks
          runner [-e CODE|-] [--env=ENV] run code/stdin/file in app context (no boot)
          console [--env=ENV]       interactive console (`:help`, `exit` quits)
          db:migrate|rollback       run/roll back migrations (--all for every DB)
          db:prepare|setup|reset    create/migrate/seed/reset databases
          db:version|migrate:status migration bookkeeping
          db:fixtures:load          load spec/fixtures or test/fixtures YAML
          db:seed:replant           truncate tables, then run db/seed.cr
          db:schema:dump|load|check db/schema.cr snapshot commands
          db:schema:load            load the db/schema.cr snapshot
          db:schema:cache:dump      write db/schema_cache.yml
          db:test:prepare           create + prepare the test database
          db:create|drop            create/drop databases (drop refuses production)
          db:seed                   run db/seed.cr (or db/seeds.cr) in app context
          ci                        run config/ci.cr local CI steps
          importmap:install|json    write/inspect the import map (pin, pin_all_from)
          assets:precompile|clobber fingerprint src/assets into public/assets (production)
          app:update                copy missing scaffold files (--force to overwrite)
          doctor [--strict] [--json]
                                    environment/toolchain/shard/feature diagnostics
          upgrade [--dry-run]       add 0.14 feature requires and report manual 0.14 changes
          routes [--boot] [--expanded] [--grep PATTERN]
          views:check [PATH]         lint ECR templates (block helpers, nested tags, partials, layouts)
          about|stats|notes|middleware|initializers|dbconsole
          dev:cache|log:clear|tmp:clear|time:zones|restart
          secret                    print a random SECRET_KEY_BASE
          credentials:show|edit|keygen|fetch|get|set|unset KEY
          version                   print the version
          help [COMMAND]            show this help or command help
        HELP
      end
    end
  end
end
