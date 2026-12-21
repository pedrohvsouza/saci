module Saci
  # Keeps the application's frames of a backtrace: frames under the
  # current directory, minus shards in `lib/` and Saci's own source. Paths
  # come back relative to the current directory.
  #
  # Crystal only reports file and line for binaries built with debug
  # information (`--debug`, the default for `crystal build` and
  # `crystal spec`; `--release --no-debug` leaves only addresses).
  module BacktraceCleaner
    FRAMEWORK_DIR = File.expand_path("..", {{ __DIR__ }})

    @@silencers = [] of Proc(String, Bool)
    @@mutex = Mutex.new

    # Drops every frame for which the block returns true.
    def self.add_silencer(&block : String -> Bool) : Nil
      @@mutex.synchronize { @@silencers << block }
    end

    def self.remove_silencers! : Nil
      @@mutex.synchronize { @@silencers.clear }
    end

    # `includes` keeps frames outside the application (a shard in `lib/`,
    # say) and `excludes` drops frames inside it; a String matches as a
    # substring of the frame. Cleaning stops at generated `__saci_*`
    # dispatch frames, dropping them and the caller frames after them.
    def self.clean(backtrace : Array(String), includes : Array(String | Regex) = [] of String | Regex,
                   excludes : Array(String | Regex) = [] of String | Regex) : Array(String)
      silencers = @@mutex.synchronize { @@silencers.dup }
      root = Dir.current + "/"
      cleaned = [] of String
      backtrace.each do |frame|
        break if generated_frame?(frame)
        next unless matches?(frame, includes) || app_frame?(frame, root)
        next if matches?(frame, excludes)
        next if silencers.any?(&.call(frame))
        cleaned << (frame.starts_with?(root) ? frame[root.size..] : frame)
      end
      cleaned
    end

    private def self.generated_frame?(frame : String) : Bool
      if index = frame.rindex(" in '")
        rest = frame[(index + 5)..]
        method = rest.ends_with?("'") ? rest[0...-1] : rest
        return method.starts_with?("__saci_")
      end
      false
    end

    private def self.matches?(frame : String, patterns : Array(String | Regex)) : Bool
      patterns.any? do |pattern|
        case pattern
        in String then frame.includes?(pattern)
        in Regex  then pattern.matches?(frame)
        end
      end
    end

    def self.app_frame?(frame : String, root : String = Dir.current + "/") : Bool
      path = frame.split(':', 2).first
      return false unless path.ends_with?(".cr")
      full = File.expand_path(path)
      return false unless full.starts_with?(root)
      return false if full.starts_with?(root + "lib/")
      !full.starts_with?(FRAMEWORK_DIR + "/")
    end
  end
end
