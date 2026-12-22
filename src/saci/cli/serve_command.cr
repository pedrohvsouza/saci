require "socket"
require "./watch"
require "./frontend"

module Saci
  module CLI
    # `saci serve` — runs the app with `crystal run` (dev) or `--release`.
    # Everything after `--` is forwarded to `crystal run` (e.g. link flags).
    # With `--watch`, rebuilds + restarts on file changes (hot-reload).
    # With `--vite`, starts the Vite dev server from `frontend/` and exports
    # `SACI_VITE_DEV_SERVER` to the app. `--watch` enables `--vite`
    # automatically when `frontend/package.json` has a `dev` script.
    # With `--mt`, compiles with multithreading and enables it at boot.
    module Serve
      alias Options = NamedTuple(
        port: String,
        host: String,
        release: Bool,
        watch: Bool,
        interval: Float64,
        mt: Bool,
        workers: Int32?,
        vite: Bool,
        vite_port: Int32,
        no_vite: Bool,
        crystal_extra: Array(String),
      )

      def self.parse(args : Array(String)) : Options
        port = ENV.fetch("PORT", "3000")
        host = ENV.fetch("HOST", "127.0.0.1")
        release = false
        watch = false
        interval = Watch::DEFAULT_INTERVAL
        mt = false
        workers = nil
        vite = false
        vite_port = ENV["SACI_VITE_PORT"]?.try(&.to_i?) || Frontend::DEV_PORT
        no_vite = false
        crystal_extra = [] of String
        forward = false

        i = 0
        while i < args.size
          a = args[i]
          if forward
            crystal_extra << a
          elsif a == "--"
            forward = true
          elsif a.starts_with?("--port=")
            port = a.split("=", 2)[1]
          elsif a == "--port"
            port = args[i + 1]? || raise Error.new("Missing value for --port")
            i += 1
          elsif a.starts_with?("--host=")
            host = a.split("=", 2)[1]
          elsif a == "--host"
            # Bare `--host` (as in Vite): every interface, so other devices
            # on the network can reach the app.
            value = args[i + 1]?
            if value.nil? || value.starts_with?("-")
              host = "0.0.0.0"
            else
              host = value
              i += 1
            end
          elsif a == "--release"
            release = true
          elsif a == "--watch" || a == "-w"
            watch = true
          elsif a.starts_with?("--watch-interval=")
            interval = a.split("=", 2)[1].to_f
          elsif a == "--vite"
            vite = true
          elsif a == "--no-vite"
            no_vite = true
          elsif a.starts_with?("--vite-port=")
            vite_port = parse_vite_port(a.split("=", 2)[1])
          elsif a == "--vite-port"
            value = args[i + 1]? || raise Error.new("Missing value for --vite-port")
            vite_port = parse_vite_port(value)
            i += 1
          elsif a == "--mt"
            mt = true
          elsif a.starts_with?("--workers=")
            mt = true
            workers = a.split("=", 2)[1].to_i
          elsif a == "--workers"
            mt = true
            workers = (args[i + 1]? || raise Error.new("Missing value for --workers")).to_i
            i += 1
          else
            raise Error.new("Unknown option '#{a}'. See `saci help serve`.")
          end
          i += 1
        end

        {port: port, host: host, release: release, watch: watch,
         interval: interval, mt: mt, workers: workers, vite: vite, vite_port: vite_port,
         no_vite: no_vite, crystal_extra: crystal_extra}
      end

      def self.parse_vite_port(value : String) : Int32
        port = value.to_i?
        raise Error.new("Invalid --vite-port '#{value}' (expected 1..65535).") unless port && port > 0 && port <= 65535
        port
      end

      def self.run(args : Array(String)) : Int32
        opts = parse(args)

        name = Util.shard_name(Dir.current)
        entry = File.join("src", "#{name}.cr")
        raise Error.new("Entrypoint #{entry} not found.") unless File.exists?(entry)

        port = free_port(opts[:host], opts[:port])
        opts = opts.merge(port: port.to_s)
        crystal = Util.crystal_bin!
        # Compiler flags go BEFORE the entrypoint; program args after `--`.
        build_base = [crystal, "build"]
        build_base << "--release" if opts[:release]
        build_base << "-Dexecution_context" if opts[:mt]
        crystal_extra = opts[:crystal_extra].dup
        crystal_extra = crystal_extra + Compile.default_link_flags(crystal_extra)
        build_base = build_base + crystal_extra
        env = {"PORT" => opts[:port], "HOST" => opts[:host]}
        env["SACI_MT"] = "1" if opts[:mt]
        if workers = opts[:workers]
          env["CRYSTAL_WORKERS"] = workers.to_s
        end

        if opts[:watch]
          vite = start_vite_if_requested(opts)
          env["SACI_VITE_DEV_SERVER"] = vite.url if vite
          puts "Serving #{name} with hot-reload (PORT=#{opts[:port]} HOST=#{opts[:host]}#{opts[:mt] ? " MT" : ""})"
          out_path = File.join("tmp", ".saci-serve-#{name}")
          begin
            if vite
              Watch.serve(entry, out_path, env, build_base, opts[:interval])
            else
              frontend = Frontend.spawn_watch
              begin
                Watch.serve(entry, out_path, env, build_base, opts[:interval])
              ensure
                Frontend.stop(frontend)
              end
            end
          ensure
            Frontend.stop(vite) if vite
          end
        else
          vite = start_vite_if_requested(opts)
          begin
            if vite
              env["SACI_VITE_DEV_SERVER"] = vite.url
            else
              return 1 unless build_frontend_if_present
            end
            puts "Serving #{name} (PORT=#{opts[:port]} HOST=#{opts[:host]}#{opts[:mt] ? " MT" : ""})"
            if Compile.cache?
              bin = Compile.cached_binary(entry, build_base[2..], name, key: "serve-#{name}")
              return 1 unless bin
            else
              Dir.mkdir_p("tmp")
              bin = File.join("tmp", ".saci-serve-#{name}")
              return 1 unless Compile.build(build_base[2..] + ["-o", bin, entry], name)
            end
            if vite
              supervise_app(bin, env)
            else
              Process.exec(bin, env: env)
            end
          ensure
            Frontend.stop(vite) if vite
          end
        end
      end

      # Starts Vite when `--vite` was requested, or automatically for
      # `--watch` when `frontend/package.json` has a `dev` script (unless
      # `--no-vite`). Prints a fallback message and returns nil otherwise.
      def self.start_vite_if_requested(opts : Options, output : IO = STDOUT) : Frontend::DevServer?
        requested = opts[:vite] || (opts[:watch] && !opts[:no_vite] && Frontend.dev?)
        return nil unless requested
        if server = Frontend.spawn_dev(Frontend::DIR, port: opts[:vite_port], output: output)
          return server
        end
        output.puts %([saci] frontend/: no "dev" script — Vite dev server not started; falling back to the current frontend behavior)
        output.flush
        nil
      end

      # Runs the built app as a child while keeping Saci alive to stop the
      # Vite process on exit. Returns the app's exit code (0 on INT/TERM).
      def self.supervise_app(bin : String, env : Hash(String, String), output : IO = STDOUT) : Int32
        child = Process.new(bin, env: env, output: output, error: STDERR)
        shutting_down = false
        Signal::INT.trap { shutting_down = true }
        Signal::TERM.trap { shutting_down = true }
        until shutting_down || child.terminated?
          sleep 0.05.seconds
        end
        if shutting_down
          Frontend.stop(child)
          return 0
        end
        status = child.wait
        status.exit_code? || 1
      end

      # Plain `saci serve` builds `frontend/` once before starting the app
      # (the `--watch` branch runs `npm run watch` instead). A missing
      # package is a no-op; a failed build aborts the server with status 1.
      def self.build_frontend_if_present(dir : String = Frontend::DIR, error : IO = STDERR) : Bool
        return true unless Frontend.present?(dir)
        Frontend.build!(dir)
        true
      rescue ex : Error
        error.puts "error: #{ex.message}"
        false
      end
    end

    module Serve
      # Picks the port before a long compile: `port_value` when it is free,
      # otherwise the next free one (the app does the same at bind time,
      # which also covers restarts under `--watch`).
      def self.free_port(host : String, port_value : String, attempts : Int32 = 100) : Int32
        port = port_value.to_i? || raise Error.new("Invalid port '#{port_value}'.")
        candidate = port
        while port_in_use?(host, candidate)
          candidate += 1
          if candidate > 65535 || candidate - port >= attempts
            raise Error.new("#{host}:#{port} and the next #{attempts - 1} ports are all in use.")
          end
        end
        STDERR.puts "warning: #{host}:#{port} is already in use; using port #{candidate} instead." if candidate != port
        candidate
      end

      def self.port_in_use?(host : String, port : Int32) : Bool
        return false if port == 0
        server = TCPServer.new(host, port)
        server.close
        false
      rescue ex : Socket::BindError
        ex.os_error == Errno::EADDRINUSE || ex.message.to_s.includes?("Address already in use")
      rescue Socket::Error
        false
      end
    end

    # `saci db:migrate` / `saci db:rollback [STEPS]`.
    # Extra args before `--` are forwarded to the migrate script (e.g. STEPS,
    # `--all` to migrate primary + all named DBs, `--database=NAME` for one
    # named DB); everything after `--` is forwarded to `crystal` as compiler
    # flags. `--database NAME` is normalized to `--database=NAME`.
    module Db
      def self.parse(args : Array(String)) : NamedTuple(all: Bool, script_args: Array(String), crystal_flags: Array(String))
        script_args = [] of String
        crystal_flags = [] of String
        forward = false
        all = false
        i = 0
        while i < args.size
          a = args[i]
          if forward
            crystal_flags << a
          elsif a == "--"
            forward = true
          elsif a == "--all"
            all = true
            script_args << a
          elsif a == "--database" || a.starts_with?("--database=")
            name = a == "--database" ? (i += 1; args[i]?) : a.lchop("--database=")
            raise Error.new("--database needs a name (e.g. --database=analytics)") if name.nil? || name.empty?
            script_args << "--database=#{Generate.validate_database_name!(name)}"
          else
            script_args << a
          end
          i += 1
        end
        {all: all, script_args: script_args, crystal_flags: crystal_flags}
      end

      def self.run(args : Array(String), action : String) : Int32
        Util.shard_name(Dir.current)
        raise Error.new("db/migrate.cr not found. Is this a Saci app?") unless File.exists?("db/migrate.cr")
        Generate.regenerate_manifest!

        parsed = parse(args)
        script_args = parsed[:script_args]
        crystal_flags = parsed[:crystal_flags]

        if parsed[:all]
          puts "Running db:#{action} on all databases"
        elsif database = script_args.find(&.starts_with?("--database="))
          puts "Running db:#{action} on #{database.lchop("--database=")}"
        end
        Compile.run("db/migrate.cr", crystal_flags, [action] + script_args, name: "migrations")
      end
    end
  end
end
