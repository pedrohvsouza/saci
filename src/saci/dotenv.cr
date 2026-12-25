module Saci
  # Reads `.env` / `.env.<APP_ENV>` files in development and test.
  #
  # ```
  # Saci::Dotenv.parse("KEY=value\n") # => {"KEY" => "value"}
  # Saci::Dotenv.load!                # applies .env then .env.<APP_ENV>
  # ```
  #
  # Real environment variables always win. Within the files, `.env` is
  # loaded first and `.env.<APP_ENV>` overrides values it set.
  module Dotenv
    class ParseError < Exception
    end

    private def self.valid_key?(key : String) : Bool
      return false if key.empty?
      bytes = key.to_slice
      first = bytes[0]
      return false unless (65_u8 <= first <= 90_u8) || (97_u8 <= first <= 122_u8) || first == 95_u8
      i = 1
      while i < bytes.size
        b = bytes[i]
        return false unless (65_u8 <= b <= 90_u8) || (97_u8 <= b <= 122_u8) ||
                            (48_u8 <= b <= 57_u8) || b == 95_u8 || b == 46_u8 || b == 45_u8
        i += 1
      end
      true
    end

    @@applied = {} of String => String

    # Parses dotenv source into `KEY => value`. Supports `KEY=value`,
    # `export KEY=value`, `#` comments, blank lines, single quotes and
    # double quotes (with `\n`, `\r`, `\t`, `\"`, `\\` escapes).
    def self.parse(source : String) : Hash(String, String)
      text = source.lchop("\uFEFF")
      text = text.gsub("\r\n", "\n").gsub("\r", "\n")
      lines = text.split('\n')
      result = {} of String => String
      index = 0
      while index < lines.size
        line_no = index + 1
        line = lines[index]
        index += 1
        stripped = line.strip
        next if stripped.empty? || stripped.starts_with?('#')
        if stripped.starts_with?("export") && (stripped.size == 6 || stripped[6].ascii_whitespace?)
          stripped = stripped[6..].lstrip
          next if stripped.empty? || stripped.starts_with?('#')
        end
        eq = stripped.index('=')
        raise ParseError.new("Invalid .env line #{line_no}: #{line.strip.inspect}") unless eq
        key = stripped[0...eq].strip
        raise ParseError.new("Invalid .env key on line #{line_no}: #{key.inspect}") unless valid_key?(key)
        raw = stripped[(eq + 1)..]
        value, index = parse_value(raw, lines, index, line_no)
        result[key] = value
      end
      result
    end

    def self.parse_file(path : String) : Hash(String, String)
      parse(File.read(path))
    end

    # Loads one file into `ENV`, keeping already-set keys unless `overwrite`.
    def self.load_file(path : String, overwrite : Bool = false) : Hash(String, String)
      return {} of String => String unless File.file?(path)
      values = parse_file(path)
      values.each do |key, value|
        next if !overwrite && !ENV[key]?.nil?
        ENV[key] = value
      end
      values
    end

    # Loads `.env` then `.env.<env>` from `root`. Development and test only;
    # returns the values applied to `ENV`.
    def self.load!(root : String = ENV.fetch("SACI_ROOT", Dir.current),
                   env : String = ENV.fetch("APP_ENV", "development")) : Hash(String, String)
      return {} of String => String unless env == "development" || env == "test"
      clear_applied!
      real = {} of String => Bool
      ENV.each { |key, _value| real[key] = true }
      loaded = {} of String => String
      [".env", ".env.#{env}"].each do |name|
        path = File.join(root, name)
        next unless File.file?(path)
        parse_file(path).each do |key, value|
          next if real.has_key?(key)
          ENV[key] = value
          @@applied[key] = value
          loaded[key] = value
        end
      end
      loaded
    end

    private def self.clear_applied! : Nil
      @@applied.each do |key, value|
        ENV.delete(key) if ENV[key]? == value
      end
      @@applied.clear
    end

    private def self.parse_value(rest : String, lines : Array(String), index : Int32, line_no : Int32) : Tuple(String, Int32)
      text = rest.lstrip
      return {"", index} if text.empty? || text.starts_with?('#')

      quote = text[0]
      if quote == '"' || quote == '\''
        io = IO::Memory.new
        current = text
        pos = 1
        closed = false
        while !closed
          while pos < current.size
            char = current[pos]
            if quote == '\''
              if char == '\''
                closed = true
                pos += 1
                break
              end
              io << char
              pos += 1
            elsif char == '\\'
              if pos + 1 < current.size
                escaped = current[pos + 1]
                case escaped
                when 'n'  then io << '\n'
                when 'r'  then io << '\r'
                when 't'  then io << '\t'
                when '"'  then io << '"'
                when '\'' then io << '\''
                when '\\' then io << '\\'
                when '$'  then io << '$'
                else
                  io << '\\'
                  io << escaped
                end
                pos += 2
              else
                io << '\\'
                pos += 1
              end
            elsif char == '"'
              closed = true
              pos += 1
              break
            else
              io << char
              pos += 1
            end
          end
          unless closed
            if index < lines.size
              io << '\n'
              current = lines[index]
              index += 1
              pos = 0
            else
              raise ParseError.new("Unterminated quoted value on line #{line_no}")
            end
          end
        end
        {io.to_s, index}
      else
        io = IO::Memory.new
        pos = 0
        while pos < text.size
          char = text[pos]
          break if char == '#' && (pos == 0 || text[pos - 1].ascii_whitespace?)
          io << char
          pos += 1
        end
        {io.to_s.rstrip, index}
      end
    end
  end
end
