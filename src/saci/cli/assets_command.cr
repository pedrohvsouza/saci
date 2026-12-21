require "../assets"
require "./frontend"

module Saci
  module CLI
    # `saci assets:precompile` / `saci assets:clobber` — fingerprints
    # `src/assets/` into `public/assets/` for production (see
    # `Saci::Assets.precompile`). The generated Dockerfile runs the same
    # code during the image build.
    module AssetsCommand
      def self.help : String
        <<-HELP
        Usage: saci assets:precompile [--source DIR] [--output DIR] [--skip-frontend]
               saci assets:clobber [--source DIR] [--output DIR]

        precompile copies every file under the source (default src/assets) into
        the output (default public/assets) twice: as name-<sha256>.ext, which
        asset_path/stylesheet_link_tag use once the manifest exists and which
        is served with `Cache-Control: immutable`, and under its plain name.
        It writes public/assets/.manifest.json and clears earlier output first.
        Compressible files of at least 1 KB also get a best-compression
        `.gz` sibling (for the static server to send to gzip clients).
        clobber removes that output again (only files precompile wrote).

        When the app has frontend/package.json, precompile first runs its
        `npm run build` (installing packages if node_modules is missing), so
        the Vite manifest read by vite_tags exists; --skip-frontend skips it.

        In development nothing needs compiling: /assets/* is served straight
        from src/assets. Keep public/assets out of Git; build it at deploy time.
        HELP
      end

      def self.run(args : Array(String), action : String) : Int32
        if args.includes?("-h") || args.includes?("--help")
          puts help
          return 0
        end
        source = Saci::Assets::DEFAULT_SOURCE
        output = Saci::Assets::DEFAULT_OUTPUT
        skip_frontend = false
        i = 0
        while i < args.size
          arg = args[i]
          case arg
          when "--source"
            source = args[i + 1]? || raise Error.new("Missing value for --source")
            i += 1
          when .starts_with?("--source=")
            source = arg.split("=", 2)[1]
          when "--output"
            output = args[i + 1]? || raise Error.new("Missing value for --output")
            i += 1
          when .starts_with?("--output=")
            output = arg.split("=", 2)[1]
          when "--skip-frontend"
            skip_frontend = true
          else
            raise Error.new("Unknown argument '#{arg}'. See `saci help assets:#{action}`.")
          end
          i += 1
        end

        case action
        when "precompile"
          Frontend.build! if Frontend.present? && !skip_frontend
          manifest = begin
            Saci::Assets.precompile(source, output)
          rescue ex : ArgumentError
            raise Error.new(ex.message || "assets:precompile failed")
          end
          manifest.each { |logical, digested| puts "  #{logical} -> #{File.join(output, digested)}" }
          puts "Precompiled #{manifest.size} asset#{manifest.size == 1 ? "" : "s"} into #{output}."
        when "clobber"
          removed = Saci::Assets.clobber(output, source)
          puts removed.zero? ? "Nothing to clobber in #{output}." : "Removed #{removed} file#{removed == 1 ? "" : "s"} from #{output}."
        else
          raise Error.new("Unknown assets action '#{action}' (expected precompile|clobber)")
        end
        0
      end
    end
  end
end
