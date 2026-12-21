require "json"
require "yaml"
require "./support/time_zone"
require "./support/time_helpers"

class Fiber
  # Per-fiber locale stored on the fiber itself (no shared map or mutex).
  property saci_i18n_locale : String?
end

module Saci
  # Rails-I18n-style localization.
  #
  # ```
  # Saci::I18n.load_path << "config/locales/*.yml"
  # Saci::I18n.reload!
  #
  # Saci::I18n.t("hello")                                 # => "Hello"
  # Saci::I18n.t("greeting", name: "Ada")                 # interpolates %{name}
  # Saci::I18n.t("items", count: 3)                       # items.one / items.other (+zero)
  # Saci::I18n.with_locale(:es) { Saci::I18n.t("hello") } # fiber-local, nestable
  # Saci::I18n.l(Time.current, format: :long)             # localized date/time
  # ```
  #
  # Locale files mirror Rails (`config/locales/en.yml`):
  #
  # ```yaml
  # en:
  #   hello: "Hello"
  #   items:
  #     one: "%{count} item"
  #     other: "%{count} items"
  #   time:
  #     formats:
  #       short: "%d %b %H:%M"
  # ```
  #
  # Notes: locales accept `Symbol` or `String` (`:es` and `"es"` are the
  # same — Crystal has no runtime string-to-symbol conversion, so locales
  # normalize to strings internally). Missing keys fall back to the default
  # locale, then to `"translation missing: <locale>.<key>"`. The current
  # locale is stored per fiber, so concurrent requests never leak locales
  # into each other.
  module I18n
    alias Locale = Symbol | String

    class MissingInterpolation < Exception
    end

    # Raised for unknown locales when `enforce_available_locales` is on.
    class InvalidLocale < Exception
    end

    # Raised for missing keys when `raise_on_missing_translations` is on.
    class MissingTranslation < Exception
    end

    alias MissingHandler = Proc(String, String, Hash(String, String), String)
    alias PluralRule = Proc(Float64, String)

    # Immutable flat translation tables published atomically on `reload!`.
    # `tables` maps locale -> (dot path -> string value); `structured` keeps
    # typed JSON values for non-string leaves (`tree`/`i18n_json`).
    class TranslationTable
      getter tables : Hash(String, Hash(String, String))
      getter structured : Hash(String, Hash(String, JSON::Any))
      getter locales : Array(String)
      getter plural_tables : Hash(String, Hash(String, Hash(String, String)))

      def initialize(@tables : Hash(String, Hash(String, String)), @structured : Hash(String, Hash(String, JSON::Any)))
        @locales = @tables.keys.sort
        @plural_tables = build_plural_tables(@tables)
      end

      def self.empty : TranslationTable
        new({} of String => Hash(String, String), {} of String => Hash(String, JSON::Any))
      end

      def lookup(locale : String, key : String) : String?
        if table = @tables[locale]?
          table[key]?
        end
      end

      def lookup_plural(locale : String, key : String, form : String) : String?
        if table = @plural_tables[locale]?
          if forms = table[key]?
            return forms[form]?
          end
        end
        nil
      end

      def lookup_structured(locale : String, key : String) : JSON::Any?
        if table = @structured[locale]?
          table[key]?
        end
      end

      def has_locale?(locale : String) : Bool
        @tables.has_key?(locale)
      end

      private def build_plural_tables(tables : Hash(String, Hash(String, String))) : Hash(String, Hash(String, Hash(String, String)))
        result = {} of String => Hash(String, Hash(String, String))
        tables.each do |locale, entries|
          plural = nil
          entries.each do |key, value|
            dot = key.rindex('.')
            next unless dot
            suffix = key[(dot + 1)..]
            next unless I18n.standard_plural_form?(suffix)
            base = key[0, dot]
            plural ||= {} of String => Hash(String, String)
            forms = plural[base]? || (plural[base] = {} of String => String)
            forms[suffix] = value
          end
          result[locale] = plural if plural
        end
        result
      end
    end

    DEFAULT_TIME_FORMATS = {
      "short"   => "%d %b %H:%M",
      "long"    => "%B %d, %Y %H:%M",
      "default" => "%a, %d %b %Y %H:%M:%S %z",
      "db"      => "%Y-%m-%d %H:%M:%S",
      "number"  => "%Y%m%d%H%M%S",
    } of String => String

    DEFAULT_DATE_FORMATS = {
      "short"   => "%b %d",
      "long"    => "%B %d, %Y",
      "default" => "%a, %d %b %Y",
      "db"      => "%Y-%m-%d",
      "iso8601" => "%Y-%m-%d",
      "us"      => "%m/%d/%Y",
    } of String => String

    DEFAULT_DATETIME_FORMATS = {
      "short"   => "%d %b %H:%M",
      "long"    => "%B %d, %Y %H:%M",
      "default" => "%a, %d %b %Y %H:%M:%S %z",
      "db"      => "%Y-%m-%d %H:%M:%S",
    } of String => String

    @@default_locale : String = "en"
    @@load_path : Array(String) = ["config/locales/*.yml"]
    @@table = Atomic(TranslationTable).new(TranslationTable.empty)

    @@fallbacks_enabled = Atomic(Bool).new(false)
    @@fallback_chains = {} of String => Array(String)
    @@enforce_available_locales = Atomic(Bool).new(false)
    @@raise_on_missing : Bool = false
    @@missing_handler : MissingHandler? = nil
    @@plural_rules = Atomic(Hash(String, PluralRule)).new({} of String => PluralRule)
    @@config_mutex = Mutex.new

    def self.default_locale : String
      @@default_locale
    end

    def self.default_locale=(locale : Locale) : Nil
      @@default_locale = locale.to_s
    end

    def self.load_path : Array(String)
      @@load_path
    end

    def self.available_locales : Array(String)
      @@table.get.locales.dup
    end

    # Number of flattened translation entries currently loaded (diagnostics).
    def self.translation_count : Int32
      @@table.get.tables.sum { |_, table| table.size }
    end

    def self.locale : String
      Fiber.current.saci_i18n_locale || @@default_locale
    end

    # The locale set for the current fiber, nil when it uses the default.
    def self.fiber_locale? : String?
      Fiber.current.saci_i18n_locale
    end

    def self.clear_fiber_locale! : Nil
      Fiber.current.saci_i18n_locale = nil
    end

    def self.locale=(locale : Locale) : Nil
      value = locale.to_s
      validate_locale!(value)
      Fiber.current.saci_i18n_locale = value
    end

    def self.with_locale(locale : Locale, & : -> T) : T forall T
      fiber = Fiber.current
      str = locale.to_s
      validate_locale!(str)
      prev = fiber.saci_i18n_locale
      fiber.saci_i18n_locale = str
      begin
        yield
      ensure
        fiber.saci_i18n_locale = prev
      end
    end

    # `fallbacks = true` enables per-locale chains plus the default locale.
    def self.fallbacks : Bool
      @@fallbacks_enabled.get
    end

    def self.fallbacks=(value : Bool) : Nil
      @@fallbacks_enabled.set(value)
    end

    # Explicit chains, e.g. `{"es-MX" => ["es", "en"]}`.
    def self.fallbacks=(chains : Hash(String, Array(String))) : Nil
      @@config_mutex.synchronize do
        @@fallback_chains = chains.transform_values(&.dup)
        @@fallbacks_enabled.set(true)
      end
    end

    def self.fallback_chains : Hash(String, Array(String))
      @@config_mutex.synchronize { @@fallback_chains.transform_values(&.dup) }
    end

    def self.enforce_available_locales : Bool
      @@enforce_available_locales.get
    end

    def self.enforce_available_locales=(value : Bool) : Nil
      @@enforce_available_locales.set(value)
    end

    def self.raise_on_missing_translations : Bool
      @@config_mutex.synchronize { @@raise_on_missing }
    end

    def self.raise_on_missing_translations=(value : Bool) : Nil
      @@config_mutex.synchronize { @@raise_on_missing = value }
    end

    # Custom missing-translation handler `(locale, key, options) -> String`.
    def self.on_missing(&handler : String, String, Hash(String, String) -> String) : Nil
      @@config_mutex.synchronize do
        @@missing_handler = ->(locale : String, key : String, options : Hash(String, String)) do
          handler.call(locale, key, options)
        end
      end
    end

    def self.reset_missing_handler! : Nil
      @@config_mutex.synchronize { @@missing_handler = nil }
    end

    # Registers a pluralization rule for a locale; the block receives the
    # count and returns a form name ("zero"/"one"/"other"/"few"/"many").
    def self.pluralization_rule(locale : Locale, &rule : Float64 -> String) : Nil
      @@config_mutex.synchronize do
        fresh = @@plural_rules.get.dup
        fresh[locale.to_s] = rule
        @@plural_rules.set(fresh)
      end
    end

    # Loads every file matching `load_path` globs (later files win).
    def self.reload! : Nil
      fresh = {} of String => Hash(String, String)
      structured = {} of String => Hash(String, JSON::Any)
      key_pool = {} of String => String
      load_path.each do |pattern|
        Dir.glob(pattern) do |file|
          load_file_into(fresh, structured, key_pool, file)
        end
      end
      @@table.set(TranslationTable.new(fresh, structured))
    end

    # Looks up `key` ("a.b.c") with optional pluralization (`count:` picks a
    # per-locale plural form), `%{name}` interpolation (`count` is always
    # available), fallback chains, and default-locale fallback.
    def self.t(key : String | Symbol, locale : Locale? = nil, count : Int | Float | Nil = nil, default : String? = nil, **values) : String
      loc = locale.try(&.to_s) || self.locale
      table = @@table.get
      validate_locale!(loc, table)
      full_key = key.to_s
      raw : String? = nil
      if count.nil?
        raw = lookup_in_chain(table, loc, full_key)
      else
        form, found = plural_form(table, loc, full_key, count)
        raw = found || lookup_plural_in_chain(table, loc, full_key, form)
      end
      unless raw.nil?
        template = raw
        if values.empty? && count.nil?
          return template unless template.includes?("%{")
        end
        return interpolate_values(template, values, count)
      end
      return default if default
      missing_translation(loc, key.to_s, build_values(values, count))
    end

    private def self.build_values(values, count : Int | Float | Nil) : Hash(String, String)
      capacity = values.size + (count.nil? ? 0 : 1)
      merged = Hash(String, String).new(initial_capacity: capacity)
      values.each { |name, value| merged[name.to_s] = value.to_s }
      merged["count"] = count.to_s unless count.nil?
      merged
    end

    # The translation as written, `%{name}` placeholders left in place, for
    # strings that JavaScript fills in (`"%{count} parts"`).
    def self.raw(key : String | Symbol, locale : Locale? = nil, count : Int | Float | Nil = nil, default : String? = nil) : String
      loc = locale.try(&.to_s) || self.locale
      table = @@table.get
      validate_locale!(loc, table)
      full_key = key.to_s
      raw : String? = if count.nil?
        lookup_in_chain(table, loc, full_key)
      else
        form, found = plural_form(table, loc, full_key, count)
        found || lookup_plural_in_chain(table, loc, full_key, form)
      end
      return raw unless raw.nil?
      return default if default
      missing_translation(loc, key.to_s, {} of String => String)
    end

    # Every translation under *prefix* as a nested hash, uninterpolated,
    # merged along the locale's lookup chain (the most specific locale wins).
    def self.tree(prefix : String | Symbol, locale : Locale? = nil) : Hash(String, JSON::Any)
      loc = locale.try(&.to_s) || self.locale
      table = @@table.get
      validate_locale!(loc, table)
      root = {} of String => JSON::Any
      head = "#{prefix}."
      lookup_chain(loc).reverse_each do |candidate|
        entries = table.tables[candidate]?
        next unless entries
        entries.each do |key, value|
          next unless key.starts_with?(head)
          path = key[head.size..].split('.')
          node = root
          path[0...-1].each do |part|
            child = node[part]?.try(&.as_h?)
            unless child
              child = {} of String => JSON::Any
              node[part] = JSON::Any.new(child)
            end
            node = child
          end
          node[path.last] = if structured = table.lookup_structured(candidate, key)
                              dup_json(structured)
                            else
                              JSON::Any.new(value)
                            end
        end
      end
      root
    end

    def self.translate(key : String | Symbol, locale : Locale? = nil, count : Int | Float | Nil = nil, default : String? = nil, **values) : String
      t(key, **values, locale: locale, count: count, default: default)
    end

    # Raising variant (`t!` in Rails applications).
    def self.t!(key : String | Symbol, locale : Locale? = nil, count : Int | Float | Nil = nil, default : String? = nil, **values) : String
      previous = @@config_mutex.synchronize { @@raise_on_missing }
      @@config_mutex.synchronize { @@raise_on_missing = true }
      begin
        t(key, **values, locale: locale, count: count, default: default)
      ensure
        @@config_mutex.synchronize { @@raise_on_missing = previous }
      end
    end

    def self.exists?(key : String | Symbol, locale : Locale? = nil) : Bool
      loc = locale.try(&.to_s) || self.locale
      !lookup_in_chain(@@table.get, loc, key.to_s).nil?
    end

    # Localizes a `Time`/`Date` using `time.formats.*`/`date.formats.*`
    # translations, falling back to Rails' built-in patterns.
    def self.l(value : Time, format : Symbol | String = :default, locale : Locale? = nil) : String
      value.to_s(format_pattern("time", format, locale))
    end

    def self.l(value : Date, format : Symbol | String = :default, locale : Locale? = nil) : String
      value.to_s(format_pattern("date", format, locale))
    end

    def self.localize(value : Time, format : Symbol | String = :default, locale : Locale? = nil) : String
      l(value, format: format, locale: locale)
    end

    def self.localize(value : Date, format : Symbol | String = :default, locale : Locale? = nil) : String
      l(value, format: format, locale: locale)
    end

    # Matches a raw locale string against loaded locales, falling back to
    # the default locale.
    def self.parse_locale(raw : String?) : String
      return default_locale if raw.nil? || raw.empty?
      find_locale(raw) || find_locale(raw.split("-").first) || default_locale
    end

    # Picks the best locale from an `Accept-Language` header value.
    def self.locale_from_header(header : String?) : String
      return default_locale if header.nil? || header.empty?
      header.split(",").map do |part|
        tag, _, q = part.strip.partition(";q=")
        quality = q.empty? ? 1.0 : (q.to_f? || 0.0)
        {tag.strip.downcase, quality}
      end.sort_by { |_, q| -q }.each do |(tag, _)|
        if found = find_locale(tag) || find_locale(tag.split("-").first)
          return found
        end
      end
      default_locale
    end

    # Ordered lookup chain for *locale*: the locale itself, its configured
    # fallback chain (when enabled), the default locale, then `en`.
    def self.lookup_chain(locale : String) : Array(String)
      chain = [locale]
      if @@fallbacks_enabled.get
        configured = @@config_mutex.synchronize { @@fallback_chains[locale]?.try(&.dup) }
        configured.try(&.each { |item| chain << item })
        base = base_language(locale)
        chain << base if base != locale
      end
      chain << default_locale
      chain << "en" unless chain.includes?("en")
      chain.uniq
    end

    private def self.validate_locale!(locale : String, table : TranslationTable = @@table.get) : Nil
      return unless @@enforce_available_locales.get
      return if locale == default_locale
      return if table.has_locale?(locale)
      return if table.has_locale?(base_language(locale))
      raise InvalidLocale.new("Invalid locale #{locale.inspect}; available: #{table.locales.join(", ")}")
    end

    private def self.missing_translation(locale : String, key : String, options : Hash(String, String)) : String
      handler, raising = @@config_mutex.synchronize { {@@missing_handler, @@raise_on_missing} }
      if handler
        handler.call(locale, key, options)
      elsif raising
        raise MissingTranslation.new("Translation missing: #{locale}.#{key}")
      else
        "translation missing: #{locale}.#{key}"
      end
    end

    private def self.format_pattern(kind : String, format : Symbol | String, locale : Locale?) : String
      return format if format.is_a?(String) && format.includes?('%')
      loc = locale.try(&.to_s) || self.locale
      name = format.to_s
      if raw = lookup_in_chain(@@table.get, loc, "#{kind}.formats.#{name}")
        return raw
      end
      defaults = case kind
                 when "date" then DEFAULT_DATE_FORMATS
                 when "time" then DEFAULT_TIME_FORMATS
                 else             DEFAULT_DATETIME_FORMATS
                 end
      defaults[name]? || defaults["default"]? || "%Y-%m-%d %H:%M:%S"
    end

    # :nodoc:
    def self.standard_plural_form?(form : String) : Bool
      case form
      when "zero", "one", "two", "few", "many", "other"
        true
      else
        false
      end
    end

    # Picks a plural form for *count* in *locale*, preferring forms that
    # actually exist for *key*.
    private def self.plural_form(table : TranslationTable, locale : String, key : String, count : Int | Float) : {String, String?}
      value = count.to_f64
      rules = @@plural_rules.get
      if rule = rules[locale]? || rules[base_language(locale)]?
        primary = rule.call(value)
        return {"other", nil} if primary == "other"
        if raw = lookup_plural_in_chain(table, locale, key, primary)
          return {primary, raw}
        end
        return {"other", nil}
      end
      primary = case base_language(locale)
                when "fr", "pt", "tr"
                  # French/Portuguese: 0 and 1 are singular.
                  (value == 0 || value == 1) ? "one" : nil
                when "en"
                  if value == 1
                    "one"
                  elsif value == 0
                    "zero"
                  end
                else
                  value == 1 ? "one" : nil
                end
      if primary && (raw = lookup_plural_in_chain(table, locale, key, primary))
        {primary, raw}
      else
        {"other", nil}
      end
    end

    private def self.base_language(locale : String) : String
      if index = locale.index('-')
        locale[0, index]
      else
        locale
      end
    end

    private def self.find_locale(tag : String) : String?
      table = @@table.get
      table.has_locale?(tag) ? tag : nil
    end

    private def self.lookup_in_chain(table : TranslationTable, locale : String, key : String) : String?
      if raw = table.lookup(locale, key)
        return raw
      end
      if @@fallbacks_enabled.get
        configured = @@config_mutex.synchronize { @@fallback_chains[locale]?.try(&.dup) }
        configured.try(&.each do |candidate|
          next if candidate == locale
          if raw = table.lookup(candidate, key)
            return raw
          end
        end)
        base = base_language(locale)
        if base != locale
          if raw = table.lookup(base, key)
            return raw
          end
        end
      end
      default = default_locale
      if default != locale
        if raw = table.lookup(default, key)
          return raw
        end
      end
      if default != "en" && locale != "en"
        if raw = table.lookup("en", key)
          return raw
        end
      end
      nil
    end

    private def self.lookup_plural_in_chain(table : TranslationTable, locale : String, key : String, form : String) : String?
      unless standard_plural_form?(form)
        return lookup_in_chain(table, locale, "#{key}.#{form}")
      end
      if raw = table.lookup_plural(locale, key, form)
        return raw
      end
      if @@fallbacks_enabled.get
        configured = @@config_mutex.synchronize { @@fallback_chains[locale]?.try(&.dup) }
        configured.try(&.each do |candidate|
          next if candidate == locale
          if raw = table.lookup_plural(candidate, key, form)
            return raw
          end
        end)
        base = base_language(locale)
        if base != locale
          if raw = table.lookup_plural(base, key, form)
            return raw
          end
        end
      end
      default = default_locale
      if default != locale
        if raw = table.lookup_plural(default, key, form)
          return raw
        end
      end
      if default != "en" && locale != "en"
        if raw = table.lookup_plural("en", key, form)
          return raw
        end
      end
      nil
    end

    private def self.load_file_into(tables : Hash(String, Hash(String, String)), structured : Hash(String, Hash(String, JSON::Any)), key_pool : Hash(String, String), path : String) : Nil
      root = YAML.parse(File.read(path))
      root.as_h.each do |locale_key, tree|
        flatten_into(tables, structured, key_pool, locale_key.to_s, tree, "")
      end
    end

    private def self.flatten_into(tables : Hash(String, Hash(String, String)), structured : Hash(String, Hash(String, JSON::Any)), key_pool : Hash(String, String), locale : String, node : YAML::Any, prefix : String) : Nil
      if hash = node.as_h?
        hash.each do |key, value|
          flatten_into(tables, structured, key_pool, locale, value, prefix.empty? ? key.to_s : "#{prefix}.#{key}")
        end
      else
        # Share identical dot paths across locales instead of keeping a copy per locale.
        canonical = key_pool[prefix]?
        unless canonical
          key_pool[prefix] = prefix
          canonical = prefix
        end
        locale_table = tables[locale] ||= {} of String => String
        if value = node.as_s?
          locale_table[canonical] = value
          structured[locale]?.try(&.delete(canonical))
        else
          locale_table[canonical] = node.to_s
          (structured[locale] ||= {} of String => JSON::Any)[canonical] = yaml_to_json(node)
        end
      end
    end

    private def self.yaml_to_json(value : YAML::Any) : JSON::Any
      if array = value.as_a?
        JSON::Any.new(array.map { |item| yaml_to_json(item) })
      elsif hash = value.as_h?
        JSON::Any.new(hash.each_with_object({} of String => JSON::Any) { |(k, v), h| h[k.to_s] = yaml_to_json(v) })
      else
        case raw = value.raw
        when Nil, Bool, String, Float64 then JSON::Any.new(raw)
        when Int64                      then JSON::Any.new(raw)
        else                                 JSON::Any.new(raw.to_s)
        end
      end
    end

    private def self.dup_json(value : JSON::Any) : JSON::Any
      if array = value.as_a?
        JSON::Any.new(array.map { |item| dup_json(item) })
      elsif hash = value.as_h?
        JSON::Any.new(hash.each_with_object({} of String => JSON::Any) { |(k, v), h| h[k] = dup_json(v) })
      else
        value
      end
    end

    private struct InterpolationSizeWriter
      def initialize(@pos : Pointer(Int32))
      end

      def write(slice : Bytes) : Nil
        @pos.value &+= slice.size
        nil
      end

      def write_byte(byte : UInt8) : Nil
        @pos.value &+= 1
        nil
      end
    end

    private struct InterpolationSliceWriter
      def initialize(@pointer : Pointer(UInt8), @pos : Pointer(Int32))
      end

      def write(slice : Bytes) : Nil
        count = slice.size
        return if count == 0
        slice.copy_to(@pointer + @pos.value, count)
        @pos.value &+= count
        nil
      end

      def write_byte(byte : UInt8) : Nil
        @pointer[@pos.value] = byte
        @pos.value &+= 1
        nil
      end
    end

    private def self.interpolate_values(template : String, values, count : Int | Float | Nil) : String
      return template unless template.includes?("%{")
      size = 0
      write_interpolated(InterpolationSizeWriter.new(pointerof(size)), template, values, count)
      return "" if size == 0
      written = 0
      String.new(size) do |pointer|
        write_interpolated(InterpolationSliceWriter.new(pointer, pointerof(written)), template, values, count)
        {written, 0}
      end
    end

    private def self.write_interpolated(w, template : String, values, count : Int | Float | Nil) : Nil
      bytes = template.to_slice
      pos = 0
      last = 0
      while start = find_percent_brace(bytes, pos)
        close = start + 2
        while close < bytes.size && bytes[close] != 125_u8
          close += 1
        end
        break if close >= bytes.size
        if close == start + 2
          pos = start + 2
          next
        end
        w.write(bytes[last, start - last]) if start > last
        name_start = start + 2
        length = close - name_start
        matched = false
        if length == 5 && bytes[name_start] == 99_u8 && bytes[name_start + 1] == 111_u8 &&
           bytes[name_start + 2] == 117_u8 && bytes[name_start + 3] == 110_u8 && bytes[name_start + 4] == 116_u8
          if count
            write_interpolation_value(w, count)
            matched = true
          end
        end
        unless matched
          values.each do |name, raw|
            name_string = name.to_s
            next unless name_string.bytesize == length
            name_bytes = name_string.to_slice
            offset = 0
            while offset < length
              break if bytes[name_start + offset] != name_bytes[offset]
              offset += 1
            end
            if offset == length
              write_interpolation_value(w, raw)
              matched = true
              break
            end
          end
        end
        unless matched
          key = String.new(bytes[name_start, length])
          raise MissingInterpolation.new("missing interpolation argument #{key.inspect} in #{template.inspect}")
        end
        last = close + 1
        pos = close + 1
      end
      w.write(bytes[last, bytes.size - last]) if last < bytes.size
      nil
    end

    private def self.write_interpolation_value(w, value) : Nil
      case value
      when String
        w.write(value.to_slice) unless value.empty?
      when Int
        write_interpolation_int(w, value)
      when Float
        text = value.to_s
        w.write(text.to_slice) unless text.empty?
      when Bool
        text = value ? "true" : "false"
        w.write(text.to_slice)
      when Nil
        # empty
      else
        text = value.to_s
        w.write(text.to_slice) unless text.empty?
      end
      nil
    end

    private def self.write_interpolation_int(w, value : Int) : Nil
      signed = value.to_i128
      if signed == 0
        w.write_byte(48_u8)
        return nil
      end
      if signed < 0
        w.write_byte(45_u8)
        magnitude = -(signed + 1)
        write_interpolation_unsigned(w, magnitude.to_u128 + 1_u128)
      else
        write_interpolation_unsigned(w, signed.to_u128)
      end
      nil
    end

    private def self.write_interpolation_unsigned(w, value : UInt128) : Nil
      digits = uninitialized StaticArray(UInt8, 40)
      index = 40
      while value > 0
        index -= 1
        digits[index] = (48_u128 + value % 10_u128).to_u8
        value //= 10_u128
      end
      slice = digits.to_slice
      w.write(slice[index, 40 - index])
      nil
    end

    private def self.find_percent_brace(bytes : Bytes, from : Int32) : Int32?
      index = from
      limit = bytes.size - 1
      while index < limit
        return index if bytes[index] == 37_u8 && bytes[index + 1] == 123_u8
        index += 1
      end
      nil
    end
  end
end
