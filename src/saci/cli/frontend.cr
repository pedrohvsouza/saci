require "json"

module Saci
  module CLI
    # The app's `frontend/` package (Vite), when it has one: built by
    # `saci assets:precompile`, watched by `saci serve --watch`, and served
    # live by `saci serve --vite`.
    module Frontend
      DIR             = "frontend"
      DEV_PORT        = 5173
      DEV_URL_TIMEOUT =  5.0
      STOP_GRACE      =  2.0

      ANSI_ESCAPE = /\x1b\[[0-9;?]*[ -\/]*[@-~]/

      # A running `npm run dev` process and the origin it serves.
      class DevServer
        getter process : Process
        getter url : String

        def initialize(@process : Process, @url : String)
        end

        def stop : Nil
          Frontend.stop(@process)
        end
      end

      def self.present?(dir : String = DIR) : Bool
        File.exists?(File.join(dir, "package.json"))
      end

      def self.script?(name : String, dir : String = DIR) : Bool
        return false unless present?(dir)
        scripts = JSON.parse(File.read(File.join(dir, "package.json")))["scripts"]?
        !!scripts.try(&.as_h?.try(&.has_key?(name)))
      rescue JSON::ParseException
        false
      end

      # True when `frontend/package.json` has a `dev` script for Vite.
      def self.dev?(dir : String = DIR) : Bool
        script?("dev", dir)
      end

      def self.npm : String
        Process.find_executable("npm") || raise Error.new("npm not found; install Node.js to build #{DIR}/")
      end

      def self.install_if_needed(dir : String = DIR) : Nil
        return if Dir.exists?(File.join(dir, "node_modules"))
        args = File.exists?(File.join(dir, "package-lock.json")) ? ["ci"] : ["install"]
        status = Process.run(npm, args: args, chdir: dir, output: STDOUT, error: STDERR)
        raise Error.new("npm #{args.first} failed in #{dir}/") unless status.success?
      end

      def self.build!(dir : String = DIR) : Nil
        install_if_needed(dir)
        puts "Building #{dir}/ (npm run build)..."
        status = Process.run(npm, args: ["run", "build"], chdir: dir, output: STDOUT, error: STDERR)
        raise Error.new("npm run build failed in #{dir}/") unless status.success?
      end

      # Starts `npm run watch` in the background; nil when the package has
      # no `watch` script.
      def self.spawn_watch(dir : String = DIR) : Process?
        return nil unless script?("watch", dir)
        install_if_needed(dir)
        puts "[saci] #{dir}/: npm run watch"
        Process.new(npm, args: ["run", "watch"], chdir: dir, output: STDOUT, error: STDERR)
      end

      # Extracts the dev server origin from one or more lines of Vite output
      # (`➜ Local: http://localhost:5173/`, with or without ANSI colors).
      # Returns `scheme://host[:port]` without path or trailing slash.
      def self.parse_dev_url(output : String) : String?
        clean = output.gsub(ANSI_ESCAPE, "")
        clean.each_line do |line|
          if match = line.match(/Local:\s*(https?:\/\/[^\s"'<>]+)/i)
            if origin = origin_from_url(match[1])
              return origin
            end
          end
        end
        if match = clean.match(/(https?:\/\/[^\s"'<>]+)/i)
          if origin = origin_from_url(match[1])
            return origin
          end
        end
        nil
      end

      # Alias for `parse_dev_url`.
      def self.detect_dev_url(output : String) : String?
        parse_dev_url(output)
      end

      private def self.origin_from_url(url : String) : String?
        if match = url.match(/^(https?):\/\/(\[[^\]]+\]|[^\/:?#\s)\],]+)(?::(\d+))?/i)
          scheme = match[1].downcase
          host = match[2]
          port = match[3]?
          origin = "#{scheme}://#{host}"
          if port && !((scheme == "http" && port == "80") || (scheme == "https" && port == "443"))
            origin = "#{origin}:#{port}"
          end
          origin
        end
      end

      # Starts `npm run dev` in *dir*, installs dependencies when needed and
      # waits for Vite to print its URL (falling back to *port* after
      # *url_timeout* seconds). Returns nil when the package has no `dev`
      # script. Output is teed to *output*.
      def self.spawn_dev(dir : String = DIR, port : Int32 = DEV_PORT, output : IO = STDOUT,
                         error : IO = STDERR, url_timeout : Float64 = DEV_URL_TIMEOUT) : DevServer?
        return nil unless script?("dev", dir)
        install_if_needed(dir)
        output.puts "[saci] #{dir}/: npm run dev"
        output.flush
        args = ["run", "dev"]
        args += ["--", "--port", port.to_s] if port != DEV_PORT
        process = Process.new(npm, args: args, chdir: dir, output: Process::Redirect::Pipe, error: error)
        detected = Channel(String).new(1)
        spawn do
          begin
            process.output.each_line do |line|
              output.puts line
              output.flush
              if url = parse_dev_url(line)
                select
                when detected.send(url)
                else
                end
              end
            end
          rescue
          end
        end

        url : String? = nil
        deadline = Time.instant + url_timeout.seconds
        loop do
          select
          when candidate = detected.receive
            url = candidate
            break
          when timeout(0.02.seconds)
          end
          break if process.terminated?
          break if Time.instant >= deadline
        end
        if url.nil?
          select
          when candidate = detected.receive
            url = candidate
          else
          end
        end
        sleep 0.02.seconds if url
        DevServer.new(process, url || "http://localhost:#{port}")
      end

      # Stops a dev server or child process: TERM, a short grace period, then
      # KILL if it is still running.
      def self.stop(target : Process | DevServer | Nil) : Nil
        process = target.is_a?(DevServer) ? target.process : target
        return unless process
        unless process.terminated?
          begin
            process.signal(Signal::TERM)
          rescue RuntimeError
          end
          deadline = Time.instant + STOP_GRACE.seconds
          until process.terminated? || Time.instant >= deadline
            sleep 0.01.seconds
          end
          unless process.terminated?
            begin
              process.signal(Signal::KILL)
            rescue RuntimeError
            end
          end
        end
        begin
          process.wait
        rescue
        end
      end
    end
  end
end
