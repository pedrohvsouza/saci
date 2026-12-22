require "json"
require "./record"

module Saci
  # ActiveModelSerializers-style JSON shaping (G304).
  #
  # Serializers are compile-time declared against one object type. Crystal
  # has no runtime `send`, so `attributes`/`has_many`/`has_one`/`attribute`
  # generate readers and a static dispatch table instead of reflecting on
  # method names at runtime.
  #
  # ```
  # class CommentSerializer < Saci::Serializer(Comment)
  #   attributes :id, :body
  # end
  #
  # class PostSerializer < Saci::Serializer(Post)
  #   attributes :id, :title, :created_at
  #   attribute(:headline) { "#{object.title.upcase}" }
  #   has_many :comments, serializer: CommentSerializer
  #   has_one :author, serializer: UserSerializer
  # end
  #
  # PostSerializer.new(post).as_json
  # PostSerializer.new(post, only: [:id, :title]).to_json
  # PostSerializer.new(post, root: "post", key_transform: :camel).to_json
  # PostSerializer.collection(Post.all, root: true).to_json
  # render json: PostSerializer.new(post) # just works: `to_json` is defined
  # ```
  #
  # Options:
  # * `only:` / `except:` — filter attributes and associations by declared
  #   name.
  # * `include:` — when present, only the named associations are emitted
  #   (attributes are unaffected).
  # * `root:` — `true` derives a root from the serializer name, a Symbol or
  #   String is used verbatim, `false` disables the class-level root.
  # * `key_transform:` — `:snake` (default), `:camel` (`firstName`),
  #   `:camel_upper`/`:pascal` (`FirstName`).
  #
  # Class-level defaults are available through `root "post"` and
  # `key_transform :camel`. `only:`/`except:`/`include:` accept arrays of
  # Symbols or Strings (do not mix the two element types in one array —
  # Crystal has no heterogeneous array literals).
  #
  # `Saci::Record::Base` is reopened below with `as_json`/`to_json` so that
  # association serialization can fall back to a model's columns when no
  # serializer is supplied, and so `render json: record` works.
  # Cached metadata for one declared serializer member. Transformed keys
  # are computed once per serializer class instead of on every render.
  struct SerializerMember
    getter name : String
    getter kind : Symbol
    getter camel : String
    getter pascal : String

    def initialize(@name : String, @kind : Symbol, @camel : String, @pascal : String)
    end
  end

  class Serializer(T)
    # Per-render options. Internal representation uses `Set(String)` so
    # membership checks are cheap and string/symbol callers converge.
    class Options
      @only : Array(String)? = nil
      @except : Array(String)? = nil
      @includes : Array(String)? = nil
      getter root : String | Symbol | Bool | Nil
      getter key_transform : Symbol?

      def initialize(
        only : Array(Symbol) | Array(String) | Nil = nil,
        except : Array(Symbol) | Array(String) | Nil = nil,
        includes : Array(Symbol) | Array(String) | Nil = nil,
        @root : String | Symbol | Bool | Nil = nil,
        @key_transform : Symbol? = nil,
      )
        @only = Options.names(only)
        @except = Options.names(except)
        @includes = Options.names(includes)
      end

      def with_root(root : String | Symbol | Bool | Nil) : Options
        Options.new(
          only_names: @only,
          except_names: @except,
          includes_names: @includes,
          root: root,
          key_transform: @key_transform,
        )
      end

      protected def initialize(
        *,
        only_names : Array(String)?,
        except_names : Array(String)?,
        includes_names : Array(String)?,
        @root : String | Symbol | Bool | Nil,
        @key_transform : Symbol?,
      )
        @only = only_names
        @except = except_names
        @includes = includes_names
      end

      # Public Set getters preserve the historical API; internal membership
      # checks use the compact immutable name arrays directly.
      def only : Set(String)?
        names = @only
        names ? names.to_set : nil
      end

      def except : Set(String)?
        names = @except
        names ? names.to_set : nil
      end

      def includes : Set(String)?
        names = @includes
        names ? names.to_set : nil
      end

      def has_filters? : Bool
        !@only.nil? || !@except.nil? || !@includes.nil?
      end

      def includes_only?(name : String) : Bool
        names = @only
        names.nil? || names.includes?(name)
      end

      def excludes?(name : String) : Bool
        names = @except
        !names.nil? && names.includes?(name)
      end

      def includes_association?(name : String) : Bool
        names = @includes
        names.nil? || names.includes?(name)
      end

      EMPTY_NAMES = [] of String

      def self.names(values : Array(Symbol) | Array(String) | Nil) : Array(String)?
        return nil if values.nil?
        return EMPTY_NAMES if values.empty?
        names = Array(String).new(values.size)
        values.each { |value| names << value.to_s }
        names
      end
    end

    DEFAULT_OPTIONS = Options.new

    # A rendered collection. Kept as a small wrapper (instead of a bare
    # `Array`) so the collection can carry a root while each item remains
    # unrooted.
    class Collection
      getter root : String?
      @items : Array(Hash(String, JSON::Any))?
      @items_builder : Proc(Array(Hash(String, JSON::Any)))? = nil
      @writer : Proc(JSON::Builder, Nil)? = nil
      @size : Int32?
      @capacity_hint : Int32 = 64

      def initialize(items : Array(Hash(String, JSON::Any)), @root : String? = nil)
        @items = items
        @size = items.size
      end

      protected def initialize(
        @items_builder : Proc(Array(Hash(String, JSON::Any))),
        @writer : Proc(JSON::Builder, Nil),
        @size : Int32,
        @root : String? = nil,
        @capacity_hint : Int32 = 64,
      )
      end

      def items : Array(Hash(String, JSON::Any))
        if items = @items
          return items
        end
        builder = @items_builder
        raise "Collection has no items" unless builder
        built = builder.call
        @items = built
        @size = built.size
        built
      end

      def size : Int32
        if list = @items
          list.size
        elsif size = @size
          size
        else
          items.size
        end
      end

      def empty? : Bool
        size == 0
      end

      def as_json : JSON::Any
        array = JSON::Any.new(items.map { |item| JSON::Any.new(item) }.to_a)
        if r = @root
          JSON::Any.new({r => array})
        else
          array
        end
      end

      def to_json : String
        String.build(@capacity_hint) do |io|
          JSON.build(io) do |json|
            to_json(json)
          end
        end
      end

      def to_json(json : JSON::Builder) : Nil
        if writer = @writer
          if r = @root
            json.object do
              json.field r do
                writer.call(json)
              end
            end
          else
            writer.call(json)
          end
        else
          items_json = items
          if r = @root
            json.object do
              json.field r do
                json.array do
                  items_json.each { |item| item.to_json(json) }
                end
              end
            end
          else
            json.array do
              items_json.each { |item| item.to_json(json) }
            end
          end
        end
      end
    end

    getter object : T
    getter options : Options

    def initialize(@object : T, @options : Options)
    end

    # Keyword form: `new(record, only: [:id], include: [:comments])`.
    # `**opts` is used (instead of explicit keyword parameters) so the
    # `include:` spelling works even though `include` is a Crystal keyword.
    def initialize(@object : T, **opts)
      @options = Serializer(T).build_options(**opts)
    end

    # Internal: allows collection/nested loops to reuse one serializer
    # instance per loop instead of allocating one per item.
    def __saci_set_object(object : T) : Nil
      @object = object
    end

    def as_json : Hash(String, JSON::Any)
      members = self.class.__saci_serializer_members
      result = Hash(String, JSON::Any).new(initial_capacity: members.size)
      options = @options
      unless options.has_filters?
        case options.key_transform || self.class.__saci_serializer_key_transform
        when :camel
          members.each { |member| result[member.camel] = __saci_json_member(member.name) }
        when :camel_upper, :pascal
          members.each { |member| result[member.pascal] = __saci_json_member(member.name) }
        else
          members.each { |member| result[member.name] = __saci_json_member(member.name) }
        end
      else
        members.each do |member|
          next unless include_member?(member.name, member.kind)
          result[output_key(member)] = __saci_json_member(member.name)
        end
      end
      if r = root_name
        {r => JSON::Any.new(result)}
      else
        result
      end
    end

    def to_json : String
      members = self.class.__saci_serializer_members
      capacity = if !@options.has_filters? && members.size >= 8
                   members.size * 32
                 else
                   64
                 end
      String.build(capacity) do |io|
        JSON.build(io) do |json|
          __saci_write_json(json)
        end
      end
    end

    def to_json(json : JSON::Builder) : Nil
      __saci_write_json(json)
    end

    private def __saci_write_json(json : JSON::Builder) : Nil
      if r = root_name
        json.object do
          json.field r do
            __saci_write_body(json)
          end
        end
      else
        __saci_write_body(json)
      end
    end

    private def __saci_write_body(json : JSON::Builder) : Nil
      members = self.class.__saci_serializer_members
      options = @options
      unless options.has_filters?
        case options.key_transform || self.class.__saci_serializer_key_transform
        when :camel
          json.object do
            members.each do |member|
              json.field(member.camel) do
                __saci_write_member(json, member.name)
              end
            end
          end
        when :camel_upper, :pascal
          json.object do
            members.each do |member|
              json.field(member.pascal) do
                __saci_write_member(json, member.name)
              end
            end
          end
        else
          json.object do
            members.each do |member|
              json.field(member.name) do
                __saci_write_member(json, member.name)
              end
            end
          end
        end
      else
        json.object do
          members.each do |member|
            next unless include_member?(member.name, member.kind)
            json.field(output_key(member)) do
              __saci_write_member(json, member.name)
            end
          end
        end
      end
    end

    # Render an enumerable of objects through this serializer.
    #
    # ```
    # PostSerializer.collection(posts, only: [:id], root: true).to_json
    # ```
    def self.collection(objects : Enumerable(T), **opts) : Collection
      options = build_options(**opts)
      root = collection_root(options)
      item_options = options.with_root(false)
      records = objects.is_a?(Array(T)) ? objects : objects.to_a
      size = records.size
      per_item = 32 + __saci_serializer_members.size * 22
      capacity = size == 0 ? 64 : Math.max(64, size * per_item)
      items_builder = -> : Array(Hash(String, JSON::Any)) do
        items = Array(Hash(String, JSON::Any)).new(size)
        unless size == 0
          serializer = new(records[0], item_options)
          records.each do |object|
            serializer.__saci_set_object(object)
            items << serializer.as_json
          end
        end
        items
      end
      writer = ->(json : JSON::Builder) : Nil do
        json.array do
          unless size == 0
            serializer = new(records[0], item_options)
            records.each do |object|
              serializer.__saci_set_object(object)
              serializer.to_json(json)
            end
          end
        end
      end
      Collection.new(items_builder, writer, size, root, capacity)
    end

    # Same as `collection.to_json`; handy for `render json:`.
    def self.render_collection(objects : Enumerable(T), **opts) : String
      collection(objects, **opts).to_json
    end

    # Declares plain attributes read from `@object` with the same reader
    # name. A missing reader is a compile error (explicit, not magic).
    macro attributes(*names)
      {% for name in names %}
        def {{name.id}}
          @object.{{name.id}}
        end
      {% end %}

      def self.__saci_serializer_members_raw : Array(Tuple(String, Symbol))
        previous_def + [
          {% for name in names %}
            { {{name.id.stringify}}, :attribute },
          {% end %}
        ]
      end

      private def __saci_json_member(member_name : String) : ::JSON::Any
        case member_name
        {% for name in names %}
        when {{name.id.stringify}}
          ::Saci::Serializer.dump(self.{{name.id}})
        {% end %}
        else
          previous_def
        end
      end

      private def __saci_write_member(json : ::JSON::Builder, member_name : String) : Nil
        case member_name
        {% for name in names %}
        when {{name.id.stringify}}
          ::Saci::Serializer.write_value(json, self.{{name.id}})
        {% end %}
        else
          previous_def
        end
      end
    end

    # Computed attribute. The block runs in serializer context, so
    # `object` and previously declared attribute readers are available.
    macro attribute(name, &block)
      def {{name.id}}
        {% if block.args.size == 1 %}
          {{block.args[0]}} = self
        {% end %}
        {{block.body}}
      end

      def self.__saci_serializer_members_raw : Array(Tuple(String, Symbol))
        previous_def + [{ {{name.id.stringify}}, :attribute }]
      end

      private def __saci_json_member(member_name : String) : ::JSON::Any
        case member_name
        when {{name.id.stringify}}
          ::Saci::Serializer.dump(self.{{name.id}})
        else
          previous_def
        end
      end

      private def __saci_write_member(json : ::JSON::Builder, member_name : String) : Nil
        case member_name
        when {{name.id.stringify}}
          ::Saci::Serializer.write_value(json, self.{{name.id}})
        else
          previous_def
        end
      end
    end

    # Association rendered with an explicit serializer. The serializer must
    # accept the association's element type (i.e. `CommentSerializer <
    # Saci::Serializer(Comment)` for `has_many :comments`).
    macro has_many(name, serializer = nil)
      def self.__saci_serializer_members_raw : Array(Tuple(String, Symbol))
        previous_def + [{ {{name.id.stringify}}, :association }]
      end

      private def __saci_json_assoc_{{name.id}} : ::JSON::Any
        {% if serializer %}
          values = [] of ::JSON::Any
          @object.{{name.id}}.each do |item|
            values << ::JSON::Any.new({{serializer}}.new(item).as_json)
          end
          ::JSON::Any.new(values)
        {% else %}
          ::Saci::Serializer.dump_collection(@object.{{name.id}})
        {% end %}
      end

      private def __saci_json_member(member_name : String) : ::JSON::Any
        case member_name
        when {{name.id.stringify}}
          __saci_json_assoc_{{name.id}}
        else
          previous_def
        end
      end

      private def __saci_write_member(json : ::JSON::Builder, member_name : String) : Nil
        case member_name
        when {{name.id.stringify}}
          {% if serializer %}
            ser : {{serializer}}? = nil
            json.array do
              @object.{{name.id}}.each do |item|
                current = ser
                if current
                  current.__saci_set_object(item)
                  current.to_json(json)
                else
                  created = {{serializer}}.new(item)
                  ser = created
                  created.to_json(json)
                end
              end
            end
          {% else %}
            json.array do
              @object.{{name.id}}.each do |item|
                ::Saci::Serializer.write_value(json, item)
              end
            end
          {% end %}
        else
          previous_def
        end
      end
    end

    # Singular association. Nil renders as JSON null.
    macro has_one(name, serializer = nil)
      def self.__saci_serializer_members_raw : Array(Tuple(String, Symbol))
        previous_def + [{ {{name.id.stringify}}, :association }]
      end

      private def __saci_json_assoc_{{name.id}} : ::JSON::Any
        {% if serializer %}
          value = @object.{{name.id}}
          return ::JSON::Any.new(nil) if value.nil?
          ::JSON::Any.new({{serializer}}.new(value).as_json)
        {% else %}
          ::Saci::Serializer.dump(@object.{{name.id}})
        {% end %}
      end

      private def __saci_json_member(member_name : String) : ::JSON::Any
        case member_name
        when {{name.id.stringify}}
          __saci_json_assoc_{{name.id}}
        else
          previous_def
        end
      end

      private def __saci_write_member(json : ::JSON::Builder, member_name : String) : Nil
        case member_name
        when {{name.id.stringify}}
          {% if serializer %}
            value = @object.{{name.id}}
            if value.nil?
              json.null
            else
              {{serializer}}.new(value).to_json(json)
            end
          {% else %}
            ::Saci::Serializer.write_value(json, @object.{{name.id}})
          {% end %}
        else
          previous_def
        end
      end
    end

    macro root(value)
      def self.__saci_serializer_root : String?
        {{value}}.to_s
      end
    end

    macro key_transform(name)
      def self.__saci_serializer_key_transform : Symbol
        {{name}}
      end
    end

    # Per-class stubs so the DSL macros can chain with `previous_def`
    # within the subclass (Crystal's `previous_def` does not reach an
    # inherited generic-base definition directly). `super` bridges to the
    # parent, mirroring `Saci::Record::Base.inherited`.
    macro inherited
      @@__saci_serializer_members_cache : Array(::Saci::SerializerMember)? = nil
      @@__saci_serializer_members_mutex = Mutex.new

      def self.__saci_serializer_members_raw : Array(Tuple(String, Symbol))
        super
      end

      private def __saci_json_member(member_name : String) : JSON::Any
        super
      end

      private def __saci_write_member(json : ::JSON::Builder, member_name : String) : Nil
        super
      end
    end

    @@__saci_serializer_members_cache : Array(::Saci::SerializerMember)? = nil
    @@__saci_serializer_members_mutex = Mutex.new

    def self.__saci_serializer_members_raw : Array(Tuple(String, Symbol))
      [] of Tuple(String, Symbol)
    end

    def self.__saci_serializer_members : Array(::Saci::SerializerMember)
      if cached = @@__saci_serializer_members_cache
        return cached
      end
      @@__saci_serializer_members_mutex.synchronize do
        @@__saci_serializer_members_cache ||= begin
          raw = __saci_serializer_members_raw
          members = Array(::Saci::SerializerMember).new(raw.size)
          raw.each do |(name, kind)|
            members << ::Saci::SerializerMember.new(name, kind, camelize(name), camelize(name, upper: true))
          end
          members
        end
      end
    end

    def self.__saci_serializer_root : String?
      nil
    end

    def self.__saci_serializer_key_transform : Symbol
      :snake
    end

    private def __saci_json_member(member_name : String) : JSON::Any
      raise ArgumentError.new("unknown serializer member #{member_name.inspect} on #{self.class}")
    end

    private def __saci_write_member(json : ::JSON::Builder, member_name : String) : Nil
      raise ArgumentError.new("unknown serializer member #{member_name.inspect} on #{self.class}")
    end

    private def include_member?(name : String, kind : Symbol) : Bool
      return false unless @options.includes_only?(name)
      return false if @options.excludes?(name)
      if kind == :association
        return false unless @options.includes_association?(name)
      end
      true
    end

    private def output_key(member : SerializerMember) : String
      case @options.key_transform || self.class.__saci_serializer_key_transform
      when :camel
        member.camel
      when :camel_upper, :pascal
        member.pascal
      else
        member.name
      end
    end

    private def root_name : String?
      case value = @options.root
      when false
        nil
      when String
        value
      when Symbol
        value.to_s
      when true
        self.class.__saci_serializer_root || Serializer.default_root(self.class.name)
      else
        self.class.__saci_serializer_root
      end
    end

    def self.build_options(**opts) : Options
      only = opts[:only]?
      except = opts[:except]?
      includes = opts[:include]?
      root = opts[:root]?
      key_transform = opts[:key_transform]?
      if only.nil? && except.nil? && includes.nil? && root.nil? && key_transform.nil?
        return DEFAULT_OPTIONS
      end
      Options.new(
        only: only,
        except: except,
        includes: includes,
        root: root,
        key_transform: key_transform,
      )
    end

    def self.collection_root(options : Options) : String?
      case value = options.root
      when false
        nil
      when String
        value
      when Symbol
        value.to_s
      when true
        Serializer.default_root(self.name, plural: true)
      else
        self.__saci_serializer_root.try { |root| Saci::Record::Inflector.pluralize(root) }
      end
    end

    # "first_name" -> "firstName" (or "FirstName" with `upper: true`).
    def self.camelize(name : String, upper : Bool = false) : String
      parts = name.split('_')
      return name if parts.empty?
      head = parts.shift
      tail = parts.map { |part| part.empty? ? part : part[0].upcase.to_s + part[1..] }
      result = ([head] + tail).join
      return result if result.empty?
      upper ? result[0].upcase.to_s + result[1..] : result
    end

    # Derives a default root from a serializer class name:
    # `PostSerializer` -> `post` / `posts`.
    def self.default_root(serializer_name : String, plural : Bool = false) : String
      base = serializer_name.split("::").last
      if base.ends_with?("Serializer") && base.size > "Serializer".size
        base = base[0...-"Serializer".size]
      end
      root = Saci::Record::Inflector.underscore(base)
      plural ? Saci::Record::Inflector.pluralize(root) : root
    end

    def self.dump(value : Nil) : JSON::Any
      JSON::Any.new(nil)
    end

    def self.dump(value : JSON::Any) : JSON::Any
      value
    end

    # `read_attribute` returns the `Record::Value` union; Crystal does not
    # distribute overload resolution over a union, so this overload is
    # required (otherwise the generic fallback would try `Slice#to_json`).
    def self.dump(value : Saci::Record::Value) : JSON::Any
      case v = value
      when Nil
        JSON::Any.new(nil)
      when Time
        JSON::Any.new(v.to_rfc3339)
      when Bytes
        JSON::Any.new(v.map { |byte| JSON::Any.new(byte.to_i64) }.to_a)
      when Array(String)
        JSON::Any.new(v.map { |item| JSON::Any.new(item) }.to_a)
      when Array(Int32), Array(Int64)
        JSON::Any.new(v.map { |item| JSON::Any.new(item.to_i64) }.to_a)
      when Array(Float64)
        JSON::Any.new(v.map { |item| JSON::Any.new(item) }.to_a)
      when Hash(String, String)
        JSON::Any.new(v.transform_values { |item| JSON::Any.new(item) })
      when Bool
        JSON::Any.new(v)
      when Int16, Int32
        JSON::Any.new(v.to_i64)
      when Float32
        JSON::Any.new(v.to_f64)
      when Int64
        JSON::Any.new(v)
      when Float64
        JSON::Any.new(v)
      else
        JSON::Any.new(v.to_s)
      end
    end

    def self.dump(value : Saci::Record::Base) : JSON::Any
      JSON::Any.new(value.as_json)
    end

    # `Slice#to_json` only takes an IO, so handle blobs explicitly.
    def self.dump(value : Bytes) : JSON::Any
      JSON::Any.new(value.map { |byte| JSON::Any.new(byte.to_i64) }.to_a)
    end

    def self.dump(value : Array) : JSON::Any
      values = [] of JSON::Any
      value.each { |item| values << dump(item) }
      JSON::Any.new(values)
    end

    def self.dump(value : Hash) : JSON::Any
      values = {} of String => JSON::Any
      value.each { |key, item| values[key.to_s] = dump(item) }
      JSON::Any.new(values)
    end

    # Fallback for primitives, Time, registered column types and anything
    # implementing `to_json`. Unknown values degrade to their string form
    # rather than failing a whole render.
    def self.dump(value : T) : JSON::Any forall T
      if json = Saci::Record.json_value_for(value)
        return json
      end
      {% begin %}
        {% builder_json = T.methods.any? { |m| m.name.stringify == "to_json" && m.args.size == 1 && m.args[0].restriction.stringify == "JSON::Builder" } %}
        {% if builder_json %}
          begin
            JSON.parse(value.to_json)
          rescue
            JSON::Any.new(value.to_s)
          end
        {% else %}
          JSON::Any.new(value.to_s)
        {% end %}
      {% end %}
    end

    # Dumps the database-form value of a column whose declared type is
    # *type_name*, rendering registered custom types through `as_json`.
    def self.dump_column(type_name : String?, value : Saci::Record::Value) : JSON::Any
      if json = Saci::Record.custom_json(type_name, value)
        json
      else
        dump(value)
      end
    end

    def self.dump_collection(items) : JSON::Any
      values = [] of JSON::Any
      items.each { |item| values << dump(item) }
      JSON::Any.new(values)
    end

    def self.write_value(json : JSON::Builder, value : T) : Nil forall T
      case v = value
      when Nil
        json.null
      when JSON::Any
        v.to_json(json)
      when Saci::Record::Base
        v.to_json(json)
      when Bytes
        json.array do
          v.each { |byte| json.number(byte.to_i64) }
        end
      when String
        json.string(v)
      when Bool
        json.bool(v)
      when Time
        json.string do |io|
          v.to_rfc3339(io)
        end
      when Int
        json.number(v)
      when Float
        json.number(v.to_f64)
      when Array
        json.array do
          v.each { |item| write_value(json, item) }
        end
      when Hash
        json.object do
          v.each do |key, item|
            json.field(key.to_s) do
              write_value(json, item)
            end
          end
        end
      when UUID, BigDecimal
        json.string(v.to_s)
      else
        if custom = Saci::Record.json_value_for(v)
          custom.to_json(json)
        else
          {% begin %}
            {% builder_json = T.methods.any? { |m| m.name.stringify == "to_json" && m.args.size == 1 && m.args[0].restriction.stringify == "JSON::Builder" } %}
            {% if builder_json %}
              begin
                JSON.parse(v.to_json).to_json(json)
              rescue
                json.string(v.to_s)
              end
            {% else %}
              json.string(v.to_s)
            {% end %}
          {% end %}
        end
      end
    end

    # Writes the database-form value of a column whose declared type is
    # *type_name*, rendering registered custom types through `as_json`.
    def self.write_column(json : JSON::Builder, type_name : String?, value : Saci::Record::Value) : Nil
      if custom = Saci::Record.custom_json(type_name, value)
        custom.to_json(json)
      else
        write_value(json, value)
      end
    end
  end
end

# `Record::Base#as_json`/`#to_json` make model values usable directly in
# serializers (`has_many` without an explicit serializer) and in
# `render json: record`. `Time` is rendered as RFC3339 by `JSON::Any`.
class Saci::Record::Base
  def as_json : Hash(String, JSON::Any)
    values = {} of String => JSON::Any
    self.class.__saci_column_names.each do |(name, type)|
      values[name] = Saci::Serializer.dump_column(type, read_attribute(name))
    end
    values
  end

  def to_json : String
    String.build do |io|
      JSON.build(io) do |json|
        to_json(json)
      end
    end
  end

  def to_json(json : JSON::Builder) : Nil
    json.object do
      self.class.__saci_column_names.each do |(name, type)|
        json.field(name) do
          Saci::Serializer.write_column(json, type, read_attribute(name))
        end
      end
    end
  end
end
