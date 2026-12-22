require "http/formdata"

module Saci
  # Rails-like `params` hash: merges path params, query string and request body
  # (JSON + URL-encoded forms + multipart). Top-level scalar access stays flat
  # (`params["id"]`), while bracketed keys (`story[title]`, `tags[]`) and JSON
  # bodies build a nested tree (`params.require(:story).permit(...)`).
  class Params
    # Raised by `expect!` (Rails 8.1). It subclasses `ParameterMissing` so the
    # built-in router still renders a 400; use it when code wants to
    # distinguish "developer expectation failed" from a plain missing param.
    class ExpectedParameterMissing < ParameterMissing
    end

    # A file sent as `multipart/form-data` (`params.file("avatar")`).
    #
    # The body is kept in memory as a String (bytes preserved; text
    # operations assume UTF-8) with a `bytes` accessor for binary downloads.
    # The Rails-ish API is intentionally covered: `original_filename`,
    # `content_type`, `headers`, `tempfile` (an `IO::Memory` over the body),
    # `read`, `size`, `rewind`.
    struct UploadedFile
      getter name : String
      getter filename : String
      getter content_type : String
      getter body : String
      getter headers : HTTP::Headers

      @io : IO::Memory

      def initialize(@name : String, @filename : String, @body : String, @content_type : String = "application/octet-stream", @headers : HTTP::Headers = HTTP::Headers.new)
        @io = IO::Memory.new(@body)
      end

      # Rails calls this `original_filename`.
      def original_filename : String
        @filename
      end

      def bytes : Bytes
        @body.to_slice
      end

      def size : Int32
        @body.bytesize
      end

      # Reads from the current cursor (like `File#read`). Call `rewind`
      # before reading again.
      def read : String
        @io.gets_to_end
      end

      def rewind : Nil
        @io.rewind
      end

      # In-memory stand-in for Rails' Tempfile. The cursor is shared with
      # `read`/`rewind`.
      def tempfile : IO::Memory
        @io
      end

      def to_s(io : IO) : Nil
        io << @filename
      end
    end

    # The result of `Params#require`: wraps one nested value. Scalars behave
    # like Strings (`as_s`, `to_s`, `==`, `to_json` all delegate); hashes
    # support `permit` / `[]` / `dig` (Rails `ActionController::Parameters`
    # equivalent, static subset).
    class Value
      getter raw : JSON::Any

      def initialize(@raw : JSON::Any)
      end

      # Scalar value as a String (numbers/bools stringified, null -> "").
      # Raises `TypeError` for hashes/arrays — use `permit`/`as_a` instead.
      def as_s : String
        s = Params.scalar_string(@raw)
        raise TypeCastError.new("expected scalar param, got #{@raw.to_json}") if s.nil?
        s
      end

      def as_a : Array(JSON::Any)
        @raw.as_a? || raise TypeCastError.new("expected array param, got #{@raw.to_json}")
      end

      def as_h : Hash(String, JSON::Any)
        @raw.as_h? || raise TypeCastError.new("expected hash param, got #{@raw.to_json}")
      end

      def [](key : String | Symbol) : Value
        v = self[key]?
        raise KeyError.new("missing nested param: #{key}") if v.nil?
        v
      end

      def []?(key : String | Symbol) : Value?
        h = @raw.as_h?
        return nil unless h
        v = h[key.to_s]?
        v ? Value.new(v) : nil
      end

      def has_key?(key : String | Symbol) : Bool
        @raw.as_h?.try(&.has_key?(key.to_s)) || false
      end

      # Rails strong parameters on a required hash:
      #   ps = params.require(:story).permit(:title, :url, tags: [] of String)
      #
      # Plain keys permit scalars only (nested hashes/arrays under a plain
      # key are dropped, like Rails); `name: [...]` keyword entries — or
      # symbols nested in a positional array (`permit(:title, [:tags])`) —
      # permit an array value for that key.
      #
      # NOTE: Crystal cannot infer a type for a bare `[]` literal, so the
      # keyword form needs `[] of String` (or any element type — only the
      # key is used).
      def permit(*keys : String | Symbol | Array(Symbol), **arrays) : Hash(String, JSON::Any)
        array_names = [] of String
        arrays.each { |k, _| array_names << k.to_s }
        permit_keys(keys.to_a, array_names)
      end

      def permit_keys(keys : Array(String | Symbol | Array(Symbol)), arrays : Array(String)) : Hash(String, JSON::Any)
        h = @raw.as_h? || raise TypeCastError.new("expected hash param for permit, got #{@raw.to_json}")
        out = {} of String => JSON::Any
        array_keys = arrays.to_set
        keys.each do |k|
          if k.is_a?(Array)
            k.as(Array(Symbol)).each { |ak| array_keys << ak.to_s }
          else
            ks = k.to_s
            if v = h[ks]?
              out[ks] = v if v.as_h?.nil? && v.as_a?.nil?
            end
          end
        end
        array_keys.each do |ks|
          if v = h[ks]?
            out[ks] = v if v.as_a?
          end
        end
        out
      end

      def dig(*keys : String | Symbol) : JSON::Any?
        Params.dig_raw(@raw, keys.map(&.to_s))
      end

      def empty? : Bool
        if h = @raw.as_h?
          h.empty?
        elsif a = @raw.as_a?
          a.empty?
        else
          as_s.empty?
        end
      end

      def ==(other : Value) : Bool
        @raw == other.raw
      end

      def ==(other : String) : Bool
        Params.scalar_string(@raw) == other
      end

      def ==(other) : Bool
        @raw.raw == other
      end

      def to_s : String
        as_s
      rescue TypeCastError
        @raw.to_json
      end

      def to_s(io : IO) : Nil
        io << to_s
      end

      def to_json(builder : JSON::Builder) : Nil
        @raw.to_json(builder)
      end
    end

    # Compile-time-ish description of a `params.expect` filter. Built from
    # the shapes Crystal can express at the call site:
    # * `:attr` / `[:a, :b]` — required keys under a hash (empty array means
    #   "permit an array of scalars")
    # * `[[:a, :b]]` — array of hashes with those keys
    # * `{a: [:b]}` / `{"a" => [:b]}` — nested hash
    class ExpectShape
      enum Kind
        Scalar
        ScalarArray
        Hash
        Array
      end

      getter kind : Kind
      getter children : Hash(String, ExpectShape)
      getter element : ExpectShape?

      def initialize(@kind : Kind, @children : Hash(String, ExpectShape) = {} of String => ExpectShape, @element : ExpectShape? = nil)
      end

      def self.scalar : ExpectShape
        new(Kind::Scalar)
      end

      def self.scalar_array : ExpectShape
        new(Kind::ScalarArray)
      end

      def self.hash(children : Hash(String, ExpectShape)) : ExpectShape
        new(Kind::Hash, children)
      end

      def self.array(element : ExpectShape) : ExpectShape
        new(Kind::Array, element: element)
      end
    end

    # Builds an expectation tree from the argument shapes accepted by
    # `expect`. See `ExpectShape`.
    def self.shape_for(value : Array(Symbol)) : ExpectShape
      return ExpectShape.scalar_array if value.empty?
      children = {} of String => ExpectShape
      value.each { |key| children[key.to_s] = ExpectShape.scalar }
      ExpectShape.hash(children)
    end

    def self.shape_for(value : Array(Array(Symbol))) : ExpectShape
      first = value.first? || ([] of Symbol)
      ExpectShape.array(shape_for(first))
    end

    def self.shape_for(value : NamedTuple) : ExpectShape
      children = {} of String => ExpectShape
      value.each { |key, child| children[key.to_s] = shape_for(child) }
      ExpectShape.hash(children)
    end

    def self.shape_for(value : Hash) : ExpectShape
      children = {} of String => ExpectShape
      value.each { |key, child| children[key.to_s] = shape_for(child) }
      ExpectShape.hash(children)
    end

    def self.shape_for(value : Array) : ExpectShape
      return ExpectShape.scalar_array if value.empty?
      ExpectShape.array(shape_for(value.first))
    end

    def self.shape_for(value : Symbol) : ExpectShape
      ExpectShape.scalar
    end

    def self.shape_for(value) : ExpectShape
      raise ArgumentError.new("unsupported params.expect filter: #{value.inspect}")
    end

    getter data : Hash(String, JSON::Any)
    @values : Hash(String, String)? = nil
    @files : Hash(String, UploadedFile)? = nil

    def values : Hash(String, String)
      @values ||= build_values(@data)
    end

    def files : Hash(String, UploadedFile)
      @files ||= {} of String => UploadedFile
    end

    def initialize(values : Hash(String, String) = {} of String => String)
      @values = values
      @data = {} of String => JSON::Any
      values.each { |k, v| @data[k] = JSON::Any.new(v) }
      @files = nil
    end

    protected def initialize(@data : Hash(String, JSON::Any), @files : Hash(String, UploadedFile)?)
      @values = nil
    end

    private def build_values(@data : Hash(String, JSON::Any)) : Hash(String, String)
      out = Hash(String, String).new(initial_capacity: @data.size)
      @data.each do |key, value|
        out[key] = self.class.scalar_string(value) || value.to_json
      end
      out
    end

    # Build params from an incoming request plus already-extracted path params.
    # Precedence (highest last): query < body < path.
    def self.build(request : HTTP::Request, path_params : Hash(String, String)) : Params
      query = request.query
      raw = request.raw_body
      content_type = raw.empty? ? "" : (request.headers["Content-Type"]? || "")

      capacity = path_params.size
      if query
        capacity += count_encoded_pairs(query)
      end
      unless raw.empty?
        if content_type.includes?("application/x-www-form-urlencoded") || form_like?(content_type, raw)
          capacity += count_encoded_pairs(raw)
        end
      end
      data = if capacity >= 8
               Hash(String, JSON::Any).new(initial_capacity: capacity)
             else
               {} of String => JSON::Any
             end
      files : Hash(String, UploadedFile)? = nil

      # Query string (bracket-aware: `story[title]=x`, `tags[]=y`).
      if query
        parse_encoded(query) do |key, value|
          assign_nested(data, key, value)
        end
      end

      unless raw.empty?
        if content_type.includes?("application/json")
          begin
            parsed = JSON.parse(raw)
            if overlay = parsed.as_h?
              deep_merge!(data, overlay)
            end
          rescue JSON::ParseException
            # Invalid JSON -> ignore body, like Rails would 400 later.
            # Keep query/path params only.
          end
        elsif content_type.includes?("multipart/form-data")
          if m = raw_content_boundary(content_type)
            HTTP::FormData.parse(IO::Memory.new(raw), m) do |part|
              fname = part.name
              next if fname.nil? || fname.empty?
              if fn = part.filename
                (files ||= {} of String => UploadedFile)[fname] = UploadedFile.new(
                  fname, fn, part.body.gets_to_end,
                  part.headers["Content-Type"]? || "application/octet-stream",
                  part.headers
                )
                assign_nested(data, fname, fn)
              else
                assign_nested(data, fname, part.body.gets_to_end)
              end
            end
          end
        elsif content_type.includes?("application/x-www-form-urlencoded") || form_like?(content_type, raw)
          # Form bodies, plus typeless bodies that look like forms
          # (spec clients often omit the header).
          begin
            parse_encoded(raw) do |key, value|
              assign_nested(data, key, value)
            end
          rescue
            # Not urlencoded (e.g. raw text) -> ignore body.
          end
        end
      end

      # Path params win over everything.
      path_params.each { |k, v| data[k] = JSON::Any.new(v) }

      new(data, files)
    end

    private def self.count_encoded_pairs(source : String) : Int32
      return 0 if source.empty?
      count = 1
      source.each_byte do |byte|
        count += 1 if byte == 38_u8
      end
      count
    end

    protected def set_data!(data : Hash(String, JSON::Any)) : Nil
      @data = data
      @values = nil
    end

    protected def set_files!(files : Hash(String, UploadedFile)) : Nil
      @files = files
    end

    private def value_string(any : JSON::Any) : String
      self.class.scalar_string(any) || any.to_json
    end

    def [](key : String | Symbol) : String
      if values = @values
        values[key.to_s]
      else
        value_string(@data[key.to_s])
      end
    end

    def []?(key : String | Symbol) : String?
      if values = @values
        values[key.to_s]?
      else
        @data[key.to_s]?.try { |value| value_string(value) }
      end
    end

    def has_key?(key : String | Symbol) : Bool
      if values = @values
        values.has_key?(key.to_s)
      else
        @data.has_key?(key.to_s)
      end
    end

    def fetch(key : String | Symbol, default : String? = nil) : String?
      k = key.to_s
      if values = @values
        values.fetch(k, default)
      elsif any = @data[k]?
        value_string(any)
      else
        default
      end
    end

    # Like Rails `params.require(:story)` — raises when missing (or blank, for
    # scalars). Returns a `Value`: call `as_s` for scalars, or `permit` for
    # hashes (`params.require(:story).permit(:title, tags: [])`).
    def require(key : String | Symbol) : Value
      k = key.to_s
      any = @data[k]?
      raise ParameterMissing.new("param is missing or empty: #{key}") if any.nil?
      if s = self.class.scalar_string(any)
        raise ParameterMissing.new("param is missing or empty: #{key}") if s.empty?
      end
      Value.new(any)
    end

    # Like Rails `params.permit(:a, :b)` — returns a filtered Hash of the
    # flat top-level scalars.
    def permit(*keys : String | Symbol) : Hash(String, String)
      allowed = keys.map(&.to_s).to_set
      values.select { |k, _| allowed.includes?(k) }
    end

    # Rails 8 `params.expect`: requires and permits in one step. Filters must
    # be positional scalars and/or keyword shapes (see `ExpectShape`):
    #
    # ```
    # user = params.expect(user: [:name, :email])      # required hash keys
    # id = params.expect(:id)                          # required scalar
    # tags = params.expect(tags: [] of Symbol)         # array of scalars
    # rows = params.expect(rows: [[:name, :email]])    # array of hashes
    # tree = params.expect(user: {address: [:street]}) # nested hash
    # ```
    #
    # Raises `ParameterMissing` (400 through the router) when a required
    # value/type is missing. With a single filter the permitted value is
    # returned directly; with several, a `JSON::Any` array (Rails returns an
    # array of values too).
    def expect(**expectations) : JSON::Any
      expect_impl([] of String, expectations, bang: false)
    end

    def expect(*filters : String | Symbol, **expectations) : JSON::Any
      expect_impl(filters.map(&.to_s).to_a, expectations, bang: false)
    end

    # Same as `expect`, but raises `ExpectedParameterMissing` (still a
    # `ParameterMissing` subclass) so callers/middleware can distinguish it.
    def expect!(**expectations) : JSON::Any
      expect_impl([] of String, expectations, bang: true)
    end

    def expect!(*filters : String | Symbol, **expectations) : JSON::Any
      expect_impl(filters.map(&.to_s).to_a, expectations, bang: true)
    end

    # Wraps this params hash under `root` (Rails `wrap_parameters`). Used by
    # `Controller.wrap_parameters`; existing keys are kept for backwards
    # compatibility, matching Rails' nested "user" key behavior.
    def wrap!(root : String, include_keys : Array(String) = [] of String, exclude_keys : Array(String) = [] of String) : Nil
      return if root.empty? || @data.has_key?(root)
      wrapped = {} of String => JSON::Any
      @data.each do |key, value|
        next if WRAP_PARAMETER_EXCLUDES.includes?(key)
        next unless include_keys.empty? || include_keys.includes?(key)
        next if exclude_keys.includes?(key)
        wrapped[key] = value
      end
      return if wrapped.empty?
      any = JSON::Any.new(wrapped)
      @data[root] = any
      if values = @values
        values[root] = any.to_json
      end
    end

    WRAP_PARAMETER_EXCLUDES = ["controller", "action", "format", "_method", "authenticity_token"]

    private def expect_impl(filters : Array(String), expectations, bang : Bool) : JSON::Any
      values = [] of JSON::Any
      filters.each do |key|
        values << expect_scalar_filter(key, bang)
      end
      expectations.each do |name, shape|
        key = name.to_s
        shape_node = self.class.shape_for(shape)
        any = @data[key]?
        raise_expect(key, bang) if any.nil?
        values << filter_expect(any, shape_node, key, bang)
      end
      raise ArgumentError.new("params.expect requires at least one filter") if values.empty?
      values.size == 1 ? values.first : JSON::Any.new(values)
    end

    private def expect_scalar_filter(key : String, bang : Bool) : JSON::Any
      any = @data[key]?
      raise_expect(key, bang) if any.nil?
      text = self.class.scalar_string(any)
      raise_expect(key, bang) if text.nil? || text.empty?
      any
    end

    private def filter_expect(node : JSON::Any, shape : ExpectShape, path : String, bang : Bool) : JSON::Any
      case shape.kind
      when .scalar?
        if self.class.scalar_string(node).nil?
          raise_expect(path, bang)
        end
        node
      when .scalar_array?
        arr = node.as_a?
        raise_expect(path, bang) if arr.nil?
        JSON::Any.new(arr.select { |element| !self.class.scalar_string(element).nil? })
      when .hash?
        hash = node.as_h?
        raise_expect(path, bang) if hash.nil?
        permitted = {} of String => JSON::Any
        shape.children.each do |key, child|
          value = hash[key]?
          raise_expect("#{path}.#{key}", bang) if value.nil?
          permitted[key] = filter_expect(value, child, "#{path}.#{key}", bang)
        end
        JSON::Any.new(permitted)
      when .array?
        arr = node.as_a?
        raise_expect(path, bang) if arr.nil?
        element_shape = shape.element || ExpectShape.scalar
        JSON::Any.new(arr.map { |element| filter_expect(element, element_shape, path, bang) })
      else
        node
      end
    end

    private def raise_expect(path : String, bang : Bool) : NoReturn
      message = "param is missing or of an incompatible type: #{path}"
      if bang
        raise ExpectedParameterMissing.new(message)
      else
        raise ParameterMissing.new(message)
      end
    end

    # Walk the nested tree (`params.dig(:story, :title)`). Returns nil when
    # any level is missing (or not a hash).
    def dig(*keys : String | Symbol) : JSON::Any?
      return nil if keys.empty?
      first = @data[keys.first.to_s]?
      return first if keys.size == 1
      return nil if first.nil?
      self.class.dig_raw(first, keys.to_a[1..].map(&.to_s))
    end

    # Array param as Strings (`params.array("tags")`, or nested
    # `params.array("story", "tags")`). Missing/non-array -> `[]`; non-scalar
    # elements are skipped.
    def array(key : String | Symbol) : Array(String)
      array_at(@data[key.to_s]?)
    end

    def array(first : String | Symbol, second : String | Symbol) : Array(String)
      array_at(dig(first, second))
    end

    def array(first : String | Symbol, second : String | Symbol, third : String | Symbol, *rest : String | Symbol) : Array(String)
      array_at(dig(first, second, third, *rest))
    end

    private def array_at(node : JSON::Any?) : Array(String)
      arr = node.try(&.as_a?)
      return [] of String unless arr
      arr.compact_map { |e| self.class.scalar_string(e) }
    end

    # Uploaded file for a multipart field (nil when absent).
    # NOTE: several files under one field name keep the last one only.
    def file(key : String | Symbol) : UploadedFile?
      @files.try(&.[key.to_s]?)
    end

    # Required-file counterpart used with `expect`-style controller code:
    # raises `ParameterMissing` (400) when the upload is absent.
    def expect_file(key : String | Symbol) : UploadedFile
      @files.try(&.[key.to_s]?) || raise ParameterMissing.new("file param is missing: #{key}")
    end

    def int(key : String | Symbol, default : Int32? = nil) : Int32?
      raw = self[key.to_s]?
      return default if raw.nil?
      parsed = raw.to_i?
      parsed.nil? ? default : parsed
    rescue
      default
    end

    def to_h : Hash(String, String)
      if values = @values
        values.dup
      else
        build_values(@data)
      end
    end

    # Copy with sensitive values filtered (see `Saci.filter_parameters`).
    def filtered : Hash(String, String)
      Saci.filter_params(to_h)
    end

    def each(&block : String, String ->)
      if values = @values
        values.each { |k, v| block.call(k, v) }
      else
        @data.each { |k, v| block.call(k, value_string(v)) }
      end
    end

    def empty? : Bool
      @data.empty? && (@values.nil? || @values.not_nil!.empty?)
    end

    def to_s(io : IO) : Nil
      values.to_s(io)
    end

    # Scalar as String, or nil for hashes/arrays. JSON null counts as scalar.
    def self.scalar_string(any : JSON::Any) : String?
      case r = any.raw
      when String         then r
      when Nil            then ""
      when Int64, Float64 then r.to_s
      when Bool           then r.to_s
      else                     nil
      end
    end

    def self.dig_raw(node : JSON::Any, keys : Array(String)) : JSON::Any?
      current : JSON::Any? = node
      keys.each do |k|
        h = current.try(&.as_h?)
        return nil unless h
        current = h[k]?
        return nil if current.nil?
      end
      current
    end

    private def self.raw_content_boundary(content_type : String) : String?
      if m = content_type.match(/boundary=([^;]+)/)
        m[1].strip.strip('"')
      end
    end

    # Typeless bodies that still look like `a=1&b=2` forms. JSON-looking
    # bodies are left alone (they need an explicit JSON content type).
    private def self.form_like?(content_type : String, raw : String) : Bool
      return false unless content_type.strip.empty?
      stripped = raw.lstrip
      return false if stripped.starts_with?("{") || stripped.starts_with?("[")
      raw.includes?("=")
    end

    private def self.deep_merge!(base : Hash(String, JSON::Any), overlay : Hash(String, JSON::Any)) : Nil
      overlay.each do |k, v|
        if bv = base[k]?
          bh = bv.as_h?
          oh = v.as_h?
          if bh && oh
            deep_merge!(bh, oh)
            next
          end
        end
        base[k] = v
      end
    end

    # `"story[tags][]"` -> `["story", "tags", ""]` (`""` = array append).
    private def self.parse_key(key : String) : Array(String)
      parts = [] of String
      if i = key.index('[')
        parts << key[0...i]
        pos = i
        while pos < key.size
          break unless key[pos] == '['
          close = key.index(']', pos)
          break unless close
          parts << key[pos + 1...close]
          pos = close + 1
        end
      else
        parts << key
      end
      parts
    end

    private def self.parse_encoded(source : String, & : String, String ->) : Nil
      return if source.empty?
      bytes = source.to_unsafe
      size = source.bytesize
      i = 0
      while i < size
        part_start = i
        while i < size && bytes[i] != '&'.ord.to_u8
          i += 1
        end
        part_end = i
        if part_end > part_start
          eq = -1
          j = part_start
          while j < part_end
            if bytes[j] == '='.ord.to_u8
              eq = j
              break
            end
            j += 1
          end
          if eq >= 0
            key = source.byte_slice(part_start, eq - part_start)
            value = source.byte_slice(eq + 1, part_end - eq - 1)
          else
            key = source.byte_slice(part_start, part_end - part_start)
            value = ""
          end
          yield decode_component(key), decode_component(value)
        end
        i += 1
      end
    end

    private def self.decode_component(value : String) : String
      value.includes?('%') || value.includes?('+') ? URI.decode_www_form(value) : value
    end

    private def self.assign_nested(root : Hash(String, JSON::Any), key : String, value : String) : Nil
      unless key.includes?('[')
        return if key.empty?
        root[key] = JSON::Any.new(value)
        return
      end
      assign_parts(root, parse_key(key), JSON::Any.new(value))
    end

    private def self.assign_parts(root : Hash(String, JSON::Any), parts : Array(String), value : JSON::Any) : Nil
      return if parts.empty?
      key = parts.first
      if parts.size == 1
        return if key.empty? # bare `[]=x` at hash level: nowhere to push
        root[key] = value
        return
      end
      return if key.empty?
      nxt = parts[1]
      if nxt.empty?
        if parts.size == 2
          existing = root[key]?
          arr = existing.try(&.as_a?) || (existing ? [existing] : [] of JSON::Any)
          arr << value
          root[key] = JSON::Any.new(arr)
        else
          # `key[][sub]=v`: append/merge a hash at the array tail.
          existing = root[key]?
          arr = existing.try(&.as_a?) || (existing ? [existing] : [] of JSON::Any)
          tail = arr.last?.try(&.as_h?)
          if tail.nil? || tail.has_key?(parts[2])
            tail = {} of String => JSON::Any
            arr << JSON::Any.new(tail)
          end
          assign_parts(tail, parts[2..], value)
          root[key] = JSON::Any.new(arr)
        end
      else
        sub = root[key]?.try(&.as_h?) || {} of String => JSON::Any
        assign_parts(sub, parts[1..], value)
        root[key] = JSON::Any.new(sub)
      end
    end
  end
end
