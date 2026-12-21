require "./time_zone"

module Saci
  # Request/job-scoped globals, Rails `CurrentAttributes` style.
  #
  # ```
  # Saci::Current.user = user
  # Saci::Current.request_id # => "..."
  # Saci::Current.reset
  #
  # Saci::Current.set(user: user) do
  #   # request/job work
  # end
  # ```
  #
  # Values are fiber-local (stored on the running `Fiber`), so concurrent
  # requests cannot see each other's state and a finished fiber leaves no
  # entry behind. Declare typed attributes on subclasses:
  #
  # ```
  # class Current < Saci::CurrentAttributes
  #   attribute user : User?
  #   attribute account_id : Int64?
  # end
  # ```
  #
  # Crystal has no runtime `Object` hash, so every attribute has a static type
  # (declare nilable attributes with `?`).
  class CurrentAttributes
    class MissingAttribute < Exception
    end

    def self.reset : Nil
      __saci_reset_attributes
    end

    def self.__saci_reset_attributes : Nil
    end

    def self.__saci_capture_attributes : Array(Proc(Nil))
      [] of Proc(Nil)
    end

    macro inherited
      def self.__saci_reset_attributes : Nil
      end

      def self.__saci_capture_attributes : Array(Proc(Nil))
        [] of Proc(Nil)
      end
    end

    # Declares a typed fiber-local attribute plus `<name>?`, `<name>_set?`,
    # `<name>=`, and `reset_<name>` helpers.
    macro attribute(decl)
      {% name = decl.var %}
      {% type = decl.type %}
      {% cls = @type.name.stringify.gsub(/::/, "__") %}
      {% slot = ("__saci_current_" + cls + "_" + name.id.stringify).id %}
      {% type_alias = ("SaciCurrentType_" + name.id.stringify).id %}
      {% qtype = ("::" + @type.name.stringify + "::" + type_alias.stringify).id %}

      # Alias resolves the declared type in the declaring class's lexical scope
      # before it is referenced from the reopened top-level Fiber class.
      alias {{type_alias}} = {{type}}?

      class ::Fiber
        @{{slot}} : {{qtype}} = nil
        @{{slot}}_present : Bool = false

        @[AlwaysInline]
        def {{slot}} : {{qtype}}
          @{{slot}}
        end

        @[AlwaysInline]
        def {{slot}}_present? : Bool
          @{{slot}}_present
        end

        @[AlwaysInline]
        def {{slot}}_set(value : {{qtype}}) : Nil
          @{{slot}} = value
          @{{slot}}_present = true
        end

        @[AlwaysInline]
        def {{slot}}_clear : Nil
          @{{slot}} = nil
          @{{slot}}_present = false
        end
      end

      def self.__saci_reset_attributes : Nil
        previous_def
        Fiber.current.{{slot}}_clear
      end

      def self.__saci_capture_attributes : Array(Proc(Nil))
        restorers = previous_def
        fiber = Fiber.current
        if fiber.{{slot}}_present?
          value = fiber.{{slot}}
          restorers << -> {
            Fiber.current.{{slot}}_set(value)
            nil
          }
        end
        restorers
      end

      def self.{{name}} : {{type}}
        fiber = Fiber.current
        unless fiber.{{slot}}_present?
          raise Saci::CurrentAttributes::MissingAttribute.new("Current.{{name.id}} is not set")
        end
        fiber.{{slot}}.as({{type}})
      end

      def self.{{name}}? : {{type}}?
        Fiber.current.{{slot}}
      end

      def self.{{name}}_set? : Bool
        Fiber.current.{{slot}}_present?
      end

      def self.{{name}}=(value : {{type}}) : {{type}}
        Fiber.current.{{slot}}_set(value)
        value
      end

      def self.reset_{{name}} : Nil
        Fiber.current.{{slot}}_clear
      end
    end

    # Rails `Current.set(user: ...) { ... }`; restores previous values (or
    # removes them if they were unset) after the block, including on raise.
    # Without a block the assignments persist until `reset`.
    macro set(**attrs, &block)
      {% if block %}
        {% for key, value in attrs %}
          %saci_prev_present{{key.id}} = {{@type}}.{{key.id}}_set?
          %saci_prev_value{{key.id}} = {{@type}}.{{key.id}}?
        {% end %}
        {% for key, value in attrs %}
          {{@type}}.{{key.id}} = ({{value}})
        {% end %}
        begin
          {{block.body}}
        ensure
          {% for key, value in attrs %}
            if %saci_prev_present{{key.id}} && !%saci_prev_value{{key.id}}.nil?
              {{@type}}.{{key.id}} = %saci_prev_value{{key.id}}.not_nil!
            else
              {{@type}}.reset_{{key.id}}
            end
          {% end %}
        end
      {% else %}
        {% for key, value in attrs %}
          {{@type}}.{{key.id}} = ({{value}})
        {% end %}
      {% end %}
    end

    macro finished
      def self.reset_all! : Nil
        {% for sub in @type.all_subclasses %}
          {{sub.name}}.reset
        {% end %}
      end

      # Snapshot of every attribute set in the current fiber; calling the
      # result in another fiber sets the same values there.
      def self.capture : Proc(Nil)
        restorers = [] of Proc(Nil)
        {% for sub in @type.all_subclasses %}
          restorers.concat({{sub.name}}.__saci_capture_attributes)
        {% end %}
        -> {
          restorers.each(&.call)
          nil
        }
      end
    end
  end

  # `spawn` that carries the caller's `Current` attributes (every
  # `CurrentAttributes` subclass), time zone and locale into the new fiber
  # and clears them when the fiber ends.
  def self.spawn(name : String? = nil, &block : -> _) : Fiber
    restore = CurrentAttributes.capture
    zone = Saci::TimeZone.fiber_zone?
    locale = Saci::I18n.fiber_locale?
    ::spawn(name: name) do
      restore.call
      zone.try { |z| Saci::TimeZone.current = z }
      locale.try { |l| Saci::I18n.locale = l }
      begin
        block.call
      ensure
        CurrentAttributes.reset_all!
        Saci::TimeZone.clear!
        Saci::I18n.clear_fiber_locale!
      end
    end
  end

  # Values that commonly live in `Current`. `Record::Base` is included for
  # `Current.user`; add project-specific typed attributes in your own subclass
  # if you need other object types.
  alias CurrentValue = String | Int64 | Float64 | Bool | Time | Record::Base | Nil

  class Current < CurrentAttributes
    attribute user : CurrentValue
    attribute request_id : String?
    attribute locale : String?
    attribute time_zone : String?
    attribute request : HTTP::Server::Context?
    attribute job : String?
  end
end
