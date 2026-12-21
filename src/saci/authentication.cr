require "uri"
require "uuid"
require "./jwt"
require "./totp"

module Saci
  # Controller authentication helpers (devise-lite conventions every app
  # hand-rolls). `Controller` is reopened here so `controller.cr` itself
  # stays untouched (same pattern as `SecureHeaders`' `skip_csp`/`csp`).
  #
  # ```
  # class ApplicationController < Saci::Controller
  #   before_action :require_login
  #
  #   memoize_current_user User
  #
  #   private def find_current_user(id : Int64) : User?
  #     User.find?(id)
  #   end
  # end
  #
  # class SessionsController < ApplicationController
  #   allow_unauthenticated_access only: [:new, :create]
  #   before_action :require_no_login, only: [:new]
  #
  #   def create
  #     if user = User.find_by?(email: params["email"]?)
  #       login(user)
  #       redirect_to after_authentication_url
  #     else
  #       render plain: "nope", status: :unauthorized
  #     end
  #   end
  # end
  # ```
  #
  # Framework-agnostic about the User class: `login` duck-types `id` (plus
  # `session_token` when the record has one), and the lookup side resolves
  # through `find_current_user` / `find_user` / `load_user` overrides, so
  # any class — `Saci::Record` models, plain classes — works.
  #
  # The session stores the id as a String. Finders declare the type they
  # want (`id : Int64`, `id : Int32`, `id : UUID` or `id : String`) and the
  # stored id is converted to it; ids that do not parse never reach the
  # finder.
  #
  # Several identities can be signed in at once through named scopes
  # (see `Saci::Auth.scope`): each scope has its own session keys, login
  # path, finder and return-to target.
  #
  # A note on types (why `memoize_current_user` exists): Crystal resolves
  # every instance variable to one concrete type per program. A
  # framework-level `@current_user` slot cannot name an app's `User`
  # class, so the memoized slot is generated *in your controller* by
  # `memoize_current_user`, where the type is spellable. The base
  # `current_user` (correct, resolves on every call) stays available for
  # controllers that skip the macro.
  module Auth
    # The scope behind the unscoped API (`login(user)`, `current_user`,
    # `require_login`, `Saci::Auth.configure`).
    DEFAULT_SCOPE = :user

    alias Key = String | Symbol

    class UnknownScopeError < ArgumentError
    end

    class Config
      getter scope : Symbol
      # Where `require_login` sends anonymous visitors.
      property login_path : String
      # Where `require_no_login` sends already-logged-in visitors.
      property already_logged_in_path : String = "/"
      # Where `after_authentication_url` sends users when no pre-login
      # target was remembered (Rails' `root_url` equivalent).
      property after_authentication_path : String = "/"
      # Session key holding the logged-in record's id.
      property session_key : Key
      # Session key holding the pre-login GET target (`require_login`).
      property redirect_key : Key
      # Session key holding the record's rolling `session_token`.
      property token_key : Key
      # Append the (validated) return-to target to the login URL as
      # `?return_to=...` when redirecting anonymous visitors.
      property return_to_param : Bool = false

      # The default scope keeps the historical keys (`:user_id`,
      # `:redirect_to`, `:session_token`, `/login`); a named scope gets
      # `"<scope>_id"`, `"<scope>_redirect_to"`, `"<scope>_session_token"`
      # and `/<scope>/login`.
      def initialize(@scope : Symbol = DEFAULT_SCOPE)
        if @scope == DEFAULT_SCOPE
          @login_path = "/login"
          @session_key = :user_id
          @redirect_key = :redirect_to
          @token_key = :session_token
        else
          @login_path = "/#{@scope}/login"
          @session_key = "#{@scope}_id"
          @redirect_key = "#{@scope}_redirect_to"
          @token_key = "#{@scope}_session_token"
        end
      end

      def keys : Array(String)
        [session_key.to_s, redirect_key.to_s, token_key.to_s]
      end

      def user_finder
        Saci::Auth.user_finder
      end

      # Assigning a finder lambda through `configure` is not supported:
      # Crystal cannot store `Proc(Int64, YourUser?)` in framework state
      # (abstract types are rejected in proc signatures and unions alike),
      # so there is no framework-spellable slot for an app-typed callback.
      # Override `find_current_user(id)` in your `ApplicationController`
      # (e.g. `User.find?(id)`) or reopen `Saci::Auth.user_finder`
      # instead — this raises loudly so a silently-ignored finder can
      # never masquerade as a working one.
      def user_finder=(finder : T) forall T
        raise "Saci::Auth: cannot assign user_finder (#{finder.class}): " \
              "override `find_current_user(id)` in ApplicationController " \
              "(e.g. `User.find?(id)`) or reopen `Saci::Auth.user_finder` instead"
      end
    end

    @@configs : Hash(Symbol, Config)? = nil
    @@mutex = Mutex.new

    private def self.configs : Hash(Symbol, Config)
      @@configs ||= {DEFAULT_SCOPE => Config.new}
    end

    # Configures the default scope.
    def self.configure(& : Config ->) : Nil
      @@mutex.synchronize do
        yield configs[DEFAULT_SCOPE]
        check_keys!
      end
    end

    # Declares (or reconfigures) a named scope. Every scope keeps its own
    # session keys, so one browser can be signed in to several scopes at
    # once:
    #
    # ```
    # Saci::Auth.scope(:staff) { |c| c.after_authentication_path = "/staff" }
    # Saci::Auth.scope(:citizen) { |c| c.login_path = "/login" }
    # ```
    #
    # Controllers then use `require_login :staff`, `current_user(:staff)`,
    # `login(user, :staff)` and `logout(:staff)`. Scope keys must not
    # collide with another scope's keys.
    def self.scope(name : Symbol, & : Config ->) : Config
      @@mutex.synchronize do
        config = (configs[name] ||= Config.new(name))
        yield config
        check_keys!
        config
      end
    end

    # Declares a scope with its default settings (no-op when it exists).
    # The controller macros (`require_login :staff`,
    # `memoize_current_user Staff, scope: :staff`, ...) call it at boot.
    def self.scope(name : Symbol) : Config
      @@mutex.synchronize do
        config = (configs[name] ||= Config.new(name))
        check_keys!
        config
      end
    end

    # The configuration of `scope`. Raises `UnknownScopeError` for a scope
    # that was never declared (typos must not create a fresh, empty scope).
    def self.config(scope : Symbol = DEFAULT_SCOPE) : Config
      @@mutex.synchronize do
        configs[scope]? || raise UnknownScopeError.new(
          "Saci::Auth: unknown scope :#{scope}; declare it with `Saci::Auth.scope(:#{scope})`")
      end
    end

    def self.scope?(name : Symbol) : Bool
      @@mutex.synchronize { configs.has_key?(name) }
    end

    def self.scopes : Array(Symbol)
      @@mutex.synchronize { configs.keys }
    end

    # Restores every declared scope to its defaults. Declared scope names
    # are kept, since controller macros declare them once at boot.
    def self.reset! : Nil
      @@mutex.synchronize do
        @@configs = configs.keys.to_h { |name| {name, Config.new(name)} }
      end
    end

    def self.login_path(scope : Symbol = DEFAULT_SCOPE) : String
      config(scope).login_path
    end

    def self.already_logged_in_path(scope : Symbol = DEFAULT_SCOPE) : String
      config(scope).already_logged_in_path
    end

    def self.after_authentication_path(scope : Symbol = DEFAULT_SCOPE) : String
      config(scope).after_authentication_path
    end

    def self.session_key(scope : Symbol = DEFAULT_SCOPE) : Key
      config(scope).session_key
    end

    def self.redirect_key(scope : Symbol = DEFAULT_SCOPE) : Key
      config(scope).redirect_key
    end

    def self.token_key(scope : Symbol = DEFAULT_SCOPE) : Key
      config(scope).token_key
    end

    # True when the scope appends the validated return target to the login
    # URL as `?return_to=...`.
    def self.return_to_param(scope : Symbol = DEFAULT_SCOPE) : Bool
      config(scope).return_to_param
    end

    # Validates a post-login target: only local paths (`/...`) are
    # accepted. Absolute URLs, protocol-relative (`//host`) and backslash
    # tricks are ignored (nil), as are control characters.
    def self.local_return_path(value : String?) : String?
      return nil if value.nil? || value.empty?
      return nil if value.includes?('\0') || value.includes?('\r') || value.includes?('\n')
      return nil unless value.starts_with?('/')
      return nil if value.starts_with?("//") || value.starts_with?("/\\") || value.starts_with?("\\")
      value
    end

    # The scope's login path with a validated `return_to` query parameter
    # appended (unchanged when the target is missing or not local).
    def self.login_location(scope : Symbol = DEFAULT_SCOPE, return_to : String? = nil) : String
      path = login_path(scope)
      target = local_return_path(return_to)
      return path unless target
      separator = path.includes?('?') ? '&' : '?'
      "#{path}#{separator}return_to=#{URI.encode_www_form(target)}"
    end

    private def self.check_keys! : Nil
      seen = {} of String => Symbol
      configs.each do |name, config|
        config.keys.uniq.each do |key|
          if owner = seen[key]?
            raise ArgumentError.new(
              "Saci::Auth: session key #{key.inspect} is used by both :#{owner} and :#{name}")
          end
          seen[key] = name
        end
      end
    end

    # The session representation of a record id: always a String, so
    # Int64, UUID and String primary keys share one format.
    def self.session_id(id) : String
      id.to_s
    end

    # Default finder lambda: resolves nobody. Apps override it by
    # reopening the module (or, preferably, by overriding
    # `find_current_user` per controller, which isolates concurrent
    # apps/specs sharing one binary). The lambda may take `Int64`,
    # `Int32`, `UUID` or `String`:
    #
    # ```
    # module Saci::Auth
    #   def self.user_finder
    #     ->(id : UUID) { User.find?(id) }
    #   end
    # end
    # ```
    def self.user_finder
      ->(id : Int64) { nil }
    end

    # Calls `user_finder` with the stored id converted to the lambda's
    # parameter type (nil when it does not parse).
    def self.find_with_user_finder(id : String)
      call_finder(user_finder, id)
    end

    def self.call_finder(finder : Proc(Int64, T), id : String) forall T
      id.to_i64?.try { |value| finder.call(value) }
    end

    def self.call_finder(finder : Proc(Int32, T), id : String) forall T
      id.to_i32?.try { |value| finder.call(value) }
    end

    def self.call_finder(finder : Proc(UUID, T), id : String) forall T
      UUID.parse?(id).try { |value| finder.call(value) }
    end

    def self.call_finder(finder : Proc(String, T), id : String) forall T
      finder.call(id)
    end

    # Resolves the record signed in to `scope` from a session: reads the
    # stored id, yields it (a String) to the finder and checks the
    # record's rolling `session_token` when it has one. Shared by
    # controllers and cable connections.
    def self.resolve(session : Session, scope : Symbol = DEFAULT_SCOPE, &)
      config = config(scope)
      id = session.string(config.session_key)
      return nil if id.nil? || id.empty?
      found = yield id
      return nil if found.nil?
      if found.responds_to?(:session_token)
        stored = session.string(config.token_key)
        return nil if stored.nil? || stored != found.session_token.to_s
      end
      found
    end

    # Whether `record` is still the one signed in to `scope` (same id and,
    # when the record has one, same `session_token`).
    def self.current?(session : Session, record, scope : Symbol = DEFAULT_SCOPE) : Bool
      config = config(scope)
      return false unless record.id.to_s == session.string(config.session_key)
      if record.responds_to?(:session_token)
        session.string(config.token_key) == record.session_token.to_s
      else
        true
      end
    end
  end

  # Stable facade for the `saci g authentication` generator and for apps
  # that prefer one documented entry point over `Saci::Auth` internals.
  # These are deliberately plain methods (no macro magic) so generated
  # controllers can call them directly:
  #
  # ```
  # user = Saci::Authentication.find_by_credentials(
  #   User, email: params["email"]?, password: params["password"]?)
  #
  # redirect_to Saci::Auth.login_path unless user
  # ```
  #
  # `require_authentication`, `redirect_unauthenticated` and
  # `after_authentication_url` live on `Saci::Controller` (they need the
  # request/session); the module exposes the session key names the
  # generator stamps into views/controllers.
  module Authentication
    def self.configure(& : Auth::Config ->) : Nil
      Auth.configure { |config| yield config }
    end

    def self.reset! : Nil
      Auth.reset!
    end

    # Session key holding the logged-in record's id.
    def self.session_key(scope : Symbol = Auth::DEFAULT_SCOPE) : Auth::Key
      Auth.session_key(scope)
    end

    # Session key holding the pre-login redirect target.
    def self.redirect_key(scope : Symbol = Auth::DEFAULT_SCOPE) : Auth::Key
      Auth.redirect_key(scope)
    end

    # Session key holding the rolling `session_token`.
    def self.token_key(scope : Symbol = Auth::DEFAULT_SCOPE) : Auth::Key
      Auth.token_key(scope)
    end

    def self.login_path(scope : Symbol = Auth::DEFAULT_SCOPE) : String
      Auth.login_path(scope)
    end

    # See `Auth.return_to_param`.
    def self.return_to_param(scope : Symbol = Auth::DEFAULT_SCOPE) : Bool
      Auth.return_to_param(scope)
    end

    def self.already_logged_in_path(scope : Symbol = Auth::DEFAULT_SCOPE) : String
      Auth.already_logged_in_path(scope)
    end

    def self.after_authentication_path(scope : Symbol = Auth::DEFAULT_SCOPE) : String
      Auth.after_authentication_path(scope)
    end

    # Authenticates a record by non-password attributes plus `password`.
    # Delegates to `Record::Base.authenticate_by` (single query + bcrypt;
    # unknown login and wrong password take the same time).
    #
    # ```
    # Saci::Authentication.authenticate_by(User, email: "a@b.c", password: "secret")
    # ```
    def self.authenticate_by(model, **attrs)
      model.authenticate_by(**attrs)
    end

    # Alias used by the Rails authentication generator's vocabulary. Same
    # contract as `authenticate_by`.
    def self.find_by_credentials(model, **credentials)
      authenticate_by(model, **credentials)
    end
  end

  class Controller
    # Logs `user` in to `scope`, fixation-safe: the session is reset first
    # (new id, pre-login data dropped), then the record's id is stored as
    # a String under the scope's `session_key`. When the record responds
    # to `session_token`, its rolling token is stored too (`current_user`
    # rejects the session once the record rotates it). Other scopes stay
    # signed in, and the scope's return-to target survives the reset so
    # `after_authentication_url` still finds it. Duck-typed: any object
    # with `id` works.
    #
    # ```
    # login(user)
    # login(staff, :staff)
    # ```
    def login(user, scope : Symbol = Saci::Auth::DEFAULT_SCOPE) : Nil
      config = Saci::Auth.config(scope)
      kept = {} of String => JSON::Any
      Saci::Auth.scopes.each do |name|
        keys = name == scope ? [config.redirect_key.to_s] : Saci::Auth.config(name).keys
        keys.each { |key| session[key].try { |value| kept[key] = value } }
      end
      reset_session
      kept.each { |key, value| session[key] = value }
      session[config.session_key] = Saci::Auth.session_id(user.id)
      if user.responds_to?(:session_token)
        session[config.token_key] = user.session_token.to_s
      end
    end

    # Logs `scope` out. While another scope is still signed in, only this
    # scope's keys are removed (and the session id rotated); otherwise
    # the whole session is reset, as a single-scope app expects.
    def logout(scope : Symbol = Saci::Auth::DEFAULT_SCOPE) : Nil
      config = Saci::Auth.config(scope)
      others = Saci::Auth.scopes.any? do |name|
        name != scope && session.key?(Saci::Auth.config(name).session_key)
      end
      if others
        config.keys.each { |key| session.delete(key) }
        session.rotate_id
      else
        reset_session
      end
    end

    # Logs every scope out: full session reset.
    def logout_all : Nil
      reset_session
    end

    # The logged-in record, `nil` when absent (no session id, unknown id,
    # or rotated `session_token`). Resolves on every call; add
    # `memoize_current_user User` to your controller for a memoized,
    # self-validating override (one finder hit per request).
    def current_user
      resolve_current_user
    end

    # The record signed in to `scope`. Written without a receiver and with
    # a literal scope, `current_user(:staff)` expands to the typed
    # `current_staff` that `memoize_current_user Staff, scope: :staff`
    # generates; any other form resolves at runtime and returns the union
    # of the scopes' types.
    macro current_user(scope)
      {% if scope.is_a?(SymbolLiteral) && scope.id == "user" %}
        current_user
      {% elsif scope.is_a?(SymbolLiteral) %}
        current_{{scope.id}}
      {% else %}
        __saci_current_user_for({{scope}})
      {% end %}
    end

    def current_user(scope : Symbol)
      __saci_current_user_for(scope)
    end

    def logged_in? : Bool
      !current_user.nil?
    end

    def logged_in?(scope : Symbol) : Bool
      !__saci_current_user_for(scope).nil?
    end

    # Finder seam (override in `ApplicationController`, e.g.
    # `User.find?(id)`). The first non-nil result across the three hooks
    # wins; all three default to consulting `Saci::Auth.user_finder`, so
    # overriding any one of them — or reopening `user_finder` — is enough.
    # The parameter type picks the id format: `Int64`, `Int32`, `UUID` or
    # `String`.
    def find_current_user(id : Int64)
      Saci::Auth.find_with_user_finder(id.to_s)
    end

    def find_current_user(id : String)
      Saci::Auth.find_with_user_finder(id)
    end

    # Fallback finder hooks (same contract as `find_current_user`).
    def find_user(id : Int64)
      Saci::Auth.find_with_user_finder(id.to_s)
    end

    def find_user(id : String)
      Saci::Auth.find_with_user_finder(id)
    end

    # Fallback finder hooks (same contract as `find_current_user`).
    def load_user(id : Int64)
      Saci::Auth.find_with_user_finder(id.to_s)
    end

    def load_user(id : String)
      Saci::Auth.find_with_user_finder(id)
    end

    # Generates a memoized, self-validating `current_user` override typed
    # for `klass`, plus its private slot. A cached record is returned only
    # while its id *and* rolling token still match the session, so
    # `login`/`logout`/rotation naturally invalidate it — no sweepers:
    #
    # ```
    # class ApplicationController < Saci::Controller
    #   memoize_current_user User
    #
    #   private def find_current_user(id : Int64) : User?
    #     User.find?(id)
    #   end
    # end
    # ```
    #
    # With `scope:`, it wires a named scope instead: `current_staff`
    # (also reachable as `current_user(:staff)`) resolves through
    # `find_current_staff(id)`, which the controller defines:
    #
    # ```
    # memoize_current_user Staff, scope: :staff
    #
    # private def find_current_staff(id : UUID) : Staff?
    #   Staff.find?(id)
    # end
    # ```
    macro memoize_current_user(klass, scope = nil)
      {% if scope.is_a?(NilLiteral) || scope.id == "user" %}
        @__saci_current_user : {{klass}}? = nil

        def current_user : {{klass}}?
          if memo = @__saci_current_user
            return memo if Saci::Auth.current?(session, memo)
          end
          @__saci_current_user = resolve_current_user.as({{klass}}?)
        end

        macro current_user(scope)
          \{% if scope.is_a?(SymbolLiteral) && scope.id == "user" %}
            current_user
          \{% elsif scope.is_a?(SymbolLiteral) %}
            current_\{{scope.id}}
          \{% else %}
            __saci_current_user_for(\{{scope}})
          \{% end %}
        end
      {% else %}
        Saci::Auth.scope({{scope}})

        @__saci_current_{{scope.id}} : {{klass}}? = nil

        def current_{{scope.id}} : {{klass}}?
          if memo = @__saci_current_{{scope.id}}
            return memo if Saci::Auth.current?(session, memo, {{scope}})
          end
          @__saci_current_{{scope.id}} = Saci::Auth.resolve(session, {{scope}}) do |%id|
            __saci_find_by_session_id(find_current_{{scope.id}}, %id)
          end.as({{klass}}?)
        end

        private def __saci_scope_current_{{scope.id}}
          current_{{scope.id}}
        end
      {% end %}
    end

    # Calls the finder overloads named `finder` that the app defines, with
    # the stored id converted to each overload's parameter type. Without
    # app overloads the framework's `String` default runs.
    macro __saci_find_by_session_id(finder, raw)
      {% app_types = [] of String %}
      {% base_types = [] of String %}
      {% for t in [@type] + @type.ancestors %}
        {% for m in t.methods %}
          {% if m.name == finder.id && m.args.size == 1 %}
            {% restriction = m.args[0].restriction.stringify.gsub(/^::/, "") %}
            {% if t.name == "Saci::Controller" %}
              {% base_types << restriction %}
            {% elsif !app_types.includes?(restriction) %}
              {% app_types << restriction %}
            {% end %}
          {% end %}
        {% end %}
      {% end %}
      {% if app_types.empty? && base_types.empty? %}
        {% raise "#{@type}: define `#{finder.id}(id)` (id : Int64, Int32, UUID or String) to resolve the signed-in record" %}
      {% end %}
      {% types = app_types.empty? ? ["String"] : app_types %}
      {% calls = [] of String %}
      {% for type in types %}
        {% if type == "Int64" %}
          {% calls << "#{raw.id}.to_i64?.try { |__saci_sid| #{finder.id}(__saci_sid) }" %}
        {% elsif type == "Int32" %}
          {% calls << "#{raw.id}.to_i32?.try { |__saci_sid| #{finder.id}(__saci_sid) }" %}
        {% elsif type == "UUID" %}
          {% calls << "UUID.parse?(#{raw.id}).try { |__saci_sid| #{finder.id}(__saci_sid) }" %}
        {% elsif type == "String" || type == "" %}
          {% calls << "#{finder.id}(#{raw.id})" %}
        {% else %}
          {% raise "#{@type}##{finder.id}(id : #{type.id}): session ids resolve to Int64, Int32, UUID or String" %}
        {% end %}
      {% end %}
      ({{calls.map { |call| "(#{call.id})" }.join(" || ").id}})
    end

    # Before-action guard: anonymous visitors are redirected to
    # `Saci::Auth.login_path`. For GET requests the original target is
    # remembered in `session[redirect_key]` so the login action can send
    # the user back (`redirect_to after_authentication_url`).
    private def require_login : Nil
      return if logged_in?
      redirect_unauthenticated
    end

    # Requires a login in a named scope and, optionally, a role or custom
    # predicate. In the class body it installs a before filter
    # (`only:`/`except:` as in `before_action`); inside a method it runs
    # the check right away:
    #
    # ```
    # class StaffController < ApplicationController
    #   require_login :staff
    #   require_login :staff, roles: %w[admin triage]
    #   require_login :staff, if: ->(user) { user.admin? }
    # end
    # ```
    #
    # `roles:` matches `user.role` (or any of `user.roles`) against the
    # list. Anonymous visitors go to the scope's `login_path`, and the
    # scope's own `redirect_key` remembers GET targets. A signed-in user
    # rejected by `if:`/`roles:` gets a 403 that respects the request
    # format: JSON for `/api/*` and JSON requests, text otherwise.
    macro require_login(scope, only = nil, except = nil, if condition = nil, roles = nil)
      {% has_guard = !(condition.is_a?(NilLiteral) && roles.is_a?(NilLiteral)) %}
      {% if @def %}
        {% if has_guard %}
          __saci_login_guard_body({{scope}}, {{condition}}, {{roles}})
        {% else %}
          __saci_require_login({{scope}})
        {% end %}
      {% elsif scope.id == "user" %}
        {% if has_guard %}
          private def require_login : Nil
            return if __saci_own_skip?(:before, :require_login, action_name)
            __saci_login_guard_body(:user, {{condition}}, {{roles}})
          end

          before_action :require_login, only: {{only}}, except: {{except}}
        {% else %}
          before_action :require_login, only: {{only}}, except: {{except}}
        {% end %}
      {% else %}
        Saci::Auth.scope({{scope}})

        private def __saci_require_login_{{scope.id}} : Nil
          return if __saci_own_skip?(:before, :require_login, action_name)
          {% if has_guard %}
            __saci_login_guard_body({{scope}}, {{condition}}, {{roles}})
          {% else %}
            __saci_require_login({{scope}})
          {% end %}
        end

        before_action :__saci_require_login_{{scope.id}}, only: {{only}}, except: {{except}}
      {% end %}
    end

    # Emits the login + role/predicate guard statements for `require_login`.
    macro __saci_login_guard_body(scope, condition, roles)
      %__saci_guard_user = current_user({{scope}})
      if %__saci_guard_user.nil?
        redirect_unauthenticated({{scope}})
      else
        %__saci_guard_ok = true
        {% unless condition.is_a?(NilLiteral) %}
          {% if condition.is_a?(ProcLiteral) && condition.args.size == 0 %}
            %__saci_guard_ok = ({{condition}}).call
          {% elsif condition.is_a?(ProcLiteral) && condition.args.size == 1 %}
            %__saci_guard_ok = __saci_login_condition(%__saci_guard_user) do |{{condition.args.first.name}}|
              {{condition.body}}
            end
          {% else %}
            %__saci_guard_ok = ({{condition}}).call(%__saci_guard_user)
          {% end %}
        {% end %}
        {% unless roles.is_a?(NilLiteral) %}
          %__saci_guard_ok = %__saci_guard_ok && __saci_login_roles_ok?(%__saci_guard_user, {{roles}})
        {% end %}
        __saci_render_forbidden unless %__saci_guard_ok
      end
    end

    private def __saci_require_login(scope : Symbol) : Nil
      return if logged_in?(scope)
      redirect_unauthenticated(scope)
    end

    private def __saci_login_condition(user : U, & : U -> Bool) : Bool forall U
      yield user
    end

    private def __saci_login_roles_ok?(user, roles : Enumerable) : Bool
      wanted = roles.map(&.to_s)
      if user.responds_to?(:role)
        wanted.includes?(user.role.to_s)
      elsif user.responds_to?(:roles)
        user.roles.any? { |r| wanted.includes?(r.to_s) }
      else
        raise ArgumentError.new("#{user.class} must define #role (or #roles) to use require_login roles:")
      end
    end

    private def __saci_login_roles_ok?(user, role : String | Symbol) : Bool
      __saci_login_roles_ok?(user, [role.to_s])
    end

    private def __saci_render_forbidden : Nil
      if request_format == :json || __saci_api_request?
        render json: {error: "Forbidden"}, status: :forbidden
      else
        render text: "Forbidden", status: :forbidden
      end
    end

    private def __saci_api_request? : Bool
      path = request.path || ""
      path == "/api" || path.starts_with?("/api/")
    end

    # Rails 8 authentication-generator name for `require_login`.
    #
    # ```
    # class ApplicationController < Saci::Controller
    #   before_action :require_authentication
    # end
    # ```
    private def require_authentication : Nil
      require_login
    end

    # Redirects to the scope's login page, remembering `return_to` (a
    # validated local path) in the scope's session key and, when given,
    # appending it as `?return_to=...`.
    #
    # ```
    # redirect_to_login(:staff, return_to: request.resource)
    # ```
    def redirect_to_login(scope : Symbol = Saci::Auth::DEFAULT_SCOPE, return_to : String? = nil) : Nil
      config = Saci::Auth.config(scope)
      target = Saci::Auth.local_return_path(return_to)
      session[config.redirect_key] = target if target
      location = target ? Saci::Auth.login_location(scope, target) : config.login_path
      redirect_to location
    end

    # Stores the requested GET target (so login can return there) and
    # redirects anonymous visitors to the scope's login path. With
    # `return_to_param = true` on the scope the target is also appended to
    # the login URL as `?return_to=...`.
    private def redirect_unauthenticated(scope : Symbol = Saci::Auth::DEFAULT_SCOPE) : Nil
      config = Saci::Auth.config(scope)
      if request.method == "GET"
        target = request.resource
        session[config.redirect_key] = target
        redirect_to_login(scope, config.return_to_param ? target : nil)
      else
        redirect_to_login(scope)
      end
    end

    # Where to send the user after a successful login: a validated local
    # `return_to` query parameter (when `return_to_param` is enabled on the
    # scope), the target saved by `require_login`/`redirect_unauthenticated`,
    # or `Saci::Auth.after_authentication_path` (`/` by default). Absolute
    # and protocol-relative targets are ignored. The saved target is
    # deleted so it can't be replayed. Each scope has its own target
    # (`after_authentication_url(:staff)`).
    #
    # ```
    # def create
    #   if user = authenticate_by(User, email: params["email"]?, password: params["password"]?)
    #     login(user)
    #     redirect_to after_authentication_url
    #   else
    #     render plain: "Invalid credentials", status: :unauthorized
    #   end
    # end
    # ```
    def after_authentication_url(scope : Symbol = Saci::Auth::DEFAULT_SCOPE) : String
      config = Saci::Auth.config(scope)
      target = session.string(config.redirect_key)
      session.delete(config.redirect_key)
      if config.return_to_param
        if param_target = params["return_to"]?
          if safe = Saci::Auth.local_return_path(param_target)
            return safe
          end
        end
      end
      Saci::Auth.local_return_path(target) || config.after_authentication_path
    end

    def authenticate_by(model, **attrs)
      Saci::Authentication.authenticate_by(model, **attrs)
    end

    # Alias matching the Rails authentication generator vocabulary.
    def find_by_credentials(model, **credentials)
      Saci::Authentication.find_by_credentials(model, **credentials)
    end

    # Before-action guard for login/signup pages: visitors that are
    # already logged in bounce to `already_logged_in_path`.
    private def require_no_login : Nil
      redirect_to Saci::Auth.already_logged_in_path if logged_in?
    end

    # `require_no_login` for a named scope: a class-body filter
    # (`require_no_login :staff, only: [:new]`) or, inside a method, an
    # immediate check.
    macro require_no_login(scope, only = nil, except = nil)
      {% if @def %}
        __saci_require_no_login({{scope}})
      {% elsif scope.id == "user" %}
        before_action :require_no_login, only: {{only}}, except: {{except}}
      {% else %}
        Saci::Auth.scope({{scope}})

        private def __saci_require_no_login_{{scope.id}} : Nil
          __saci_require_no_login({{scope}})
        end

        before_action :__saci_require_no_login_{{scope.id}}, only: {{only}}, except: {{except}}
      {% end %}
    end

    private def __saci_require_no_login(scope : Symbol) : Nil
      redirect_to Saci::Auth.already_logged_in_path(scope) if logged_in?(scope)
    end

    # Opens actions to anonymous visitors by skipping inherited login
    # filters (thin wrapper over `skip_before_action`). Without scopes it
    # skips every login requirement; with scopes, only theirs:
    #
    # ```
    # class SessionsController < ApplicationController
    #   allow_unauthenticated_access only: [:new, :create]
    # end
    #
    # class HealthController < ApplicationController
    #   allow_unauthenticated_access # whole controller is public
    # end
    #
    # class StaffSessionsController < StaffController
    #   allow_unauthenticated_access :staff, only: [:new, :create]
    # end
    # ```
    macro allow_unauthenticated_access(*scopes, only = nil, except = nil)
      {% if scopes.empty? %}
        skip_before_action :require_login, only: {{only}}, except: {{except}}
      {% else %}
        {% for scope in scopes %}
          {% if scope.id == "user" %}
            skip_before_action :require_login, only: {{only}}, except: {{except}}
          {% else %}
            skip_before_action :__saci_require_login_{{scope.id}}, only: {{only}}, except: {{except}}
          {% end %}
        {% end %}
      {% end %}
    end

    private def resolve_current_user
      Saci::Auth.resolve(session) do |id|
        __saci_find_by_session_id(find_current_user, id) ||
          __saci_find_by_session_id(find_user, id) ||
          __saci_find_by_session_id(load_user, id)
      end
    end

    private def __saci_current_user_for(scope : Symbol)
      return current_user if scope == Saci::Auth::DEFAULT_SCOPE
      {% begin %}
        {% seen = [] of String %}
        {% for t in [@type] + @type.ancestors %}
          {% for m in t.methods %}
            {% name = m.name.stringify %}
            {% if name.starts_with?("__saci_scope_current_") && !seen.includes?(name) %}
              {% seen << name %}
              return {{m.name.id}} if scope == {{name.gsub(/^__saci_scope_current_/, "").id.symbolize}}
            {% end %}
          {% end %}
        {% end %}
      {% end %}
      Saci::Auth.config(scope)
      raise Saci::Auth::UnknownScopeError.new(
        "#{self.class} cannot resolve the :#{scope} scope; add " \
        "`memoize_current_user YourModel, scope: :#{scope}` and `find_current_#{scope}(id)`")
    end
  end
end
