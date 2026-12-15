require "json"

module Saci
  module CLI
    # The app's `frontend/` package (Vite), when it has one: built by
    # `saci assets:precompile` and watched by `saci serve --watch`.
    module Frontend
      DIR = "frontend"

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

      def self.stop(process : Process?) : Nil
        return unless process
        return if process.terminated?
        process.signal(Signal::TERM)
        process.wait
      rescue RuntimeError
      end
    end
  end
end
