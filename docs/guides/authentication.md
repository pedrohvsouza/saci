# Authentication and authorization

Saci provides bcrypt password hashing, fixation-safe session authentication with multi-scope support, stateless password-reset tokens, HTTP Basic and Bearer token helpers, phone OTP, authenticator-app TOTP / 2FA, role-based authorization policies, JSON serializers, and model audit trails.

Password hashing, session authentication, password resets, HTTP auth, policies, serializers, and audit trails are included in `require "saci"`. Phone OTP (`Saci::OTP`), TOTP (`Saci::TOTP`), and `has_two_factor` are opt-in and require:

```crystal
require "saci/otp"
```

## Password hashing and model tokens

### `has_secure_password`

Declare a `password_digest : String` column and call `has_secure_password` on your user model:

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  column email : String
  column password_digest : String

  has_secure_password
end
```

`has_secure_password` adds:

- Virtual `password` and `password_confirmation` accessors (mass-assignable through `new` and `assign`).
- Automatic bcrypt hashing into `password_digest` when `password=` is assigned.
- `user.authenticate(unencrypted_password)` — returns `user` on a match, or `nil` otherwise.
- Validations (unless `validations: false`): presence of `password` on create, confirmation match when `password_confirmation` is set, and a 72-byte maximum length (bcrypt's limit).

In specs, lower the bcrypt cost from the default (`11`) to `4`:

```crystal
Saci::Record.bcrypt_min_cost = true
```

### Timing-safe credential lookup (`authenticate_by`)

Use `User.authenticate_by` (or the controller helpers `authenticate_by(User, ...)` / `find_by_credentials(User, ...)`) to find and verify a user in one step:

```crystal
user = User.authenticate_by(email: params["email"]?, password: params["password"]?)
```

When no matching record exists, `authenticate_by` computes a dummy bcrypt digest so unknown emails and wrong passwords take comparable time. Passing no identifying attribute or omitting `password:` raises `ArgumentError`.

### Secure tokens and signed IDs

For API keys or rolling session tokens, use `has_secure_token`:

```crystal
class User < ApplicationRecord
  column api_token : String
  column session_token : String

  has_secure_token :api_token
  has_secure_token :session_token
end

user = User.create!(email: "ada@example.com") # generates 32-char URL-safe base64 tokens
user.regenerate_api_token!                    # generates a new token and saves!
```

Add a database unique index alongside `has_secure_token` so concurrent inserts cannot collide.

For tamper-proof, expiring record identifiers (such as magic login links), use `signed_id` and `find_signed`:

```crystal
token = user.signed_id(purpose: "magic_login", expires_in: 15.minutes)
user = User.find_signed(token, purpose: "magic_login") # => User? (nil if tampered, expired, or wrong purpose)
```

## Session authentication

`Saci::Auth` and `Saci::Controller` provide session-based authentication without coupling the framework to a specific user class. You can scaffold a complete authentication flow (model, sessions controller, password resets, views, routes, and spec helpers) with `saci g authentication` (or `saci g authentication --scope=staff`).

### Controller setup

Override `find_current_user` in `ApplicationController` and declare `memoize_current_user` so `current_user` is typed and memoized per request:

```crystal
class ApplicationController < Saci::Controller
  before_action :require_login
  memoize_current_user User

  private def find_current_user(id : Int64) : User?
    User.find?(id)
  end
end

class SessionsController < ApplicationController
  allow_unauthenticated_access only: [:new, :create]
  before_action :require_no_login, only: [:new]

  def new
    render_template :new
  end

  def create
    if user = authenticate_by(User, email: params["email"]?, password: params["password"]?)
      login(user)
      redirect_to after_authentication_url
    else
      flash.now[:alert] = "Invalid email or password"
      render_template :new, status: 422
    end
  end

  def destroy
    logout
    redirect_to Saci::Auth.login_path
  end
end
```

Key behaviors:

- **Fixation safety**: `login(user)` resets the session (rotating the session ID and clearing pre-login data) before writing the user ID, while preserving the return-to URL and any other signed-in auth scopes.
- **Rolling `session_token` invalidation**: if `user` responds to `session_token`, `login` stores it alongside the ID, and `current_user` rejects the session once the record rotates `session_token` (for example after a password change or "log out all devices").
- **ID types**: the session stores IDs as `String`. Your `find_current_user(id)` parameter type (`Int64`, `Int32`, `UUID`, or `String`) selects the conversion automatically; unparseable IDs return `nil` without calling the finder.
- **Return-to handling**: `require_login` (also aliased as `require_authentication`) saves the requested `GET` path in the session and redirects anonymous visitors to `login_path`. After login, `after_authentication_url` consumes the saved target (rejecting absolute URLs, `//host`, or control characters) or falls back to `after_authentication_path`.
- **Public actions**: `allow_unauthenticated_access` skips `require_login` for the listed actions (or the entire controller when called without `only:` / `except:`).

### Configuration (`Saci::Auth.configure`)

```crystal
Saci::Auth.configure do |c|
  c.login_path = "/sign_in"
  c.after_authentication_path = "/dashboard"
  c.already_logged_in_path = "/dashboard"
  c.return_to_param = true
end
```

| Option | Default (default `:user` scope) | Default (named `:staff` scope) | Description |
| --- | --- | --- | --- |
| `login_path` | `"/login"` | `"/staff/login"` | Redirect destination for unauthenticated visitors. |
| `already_logged_in_path` | `"/"` | `"/"` | Redirect destination for `require_no_login`. |
| `after_authentication_path` | `"/"` | `"/"` | Fallback destination for `after_authentication_url`. |
| `session_key` | `:user_id` | `"staff_id"` | Session key holding the record ID. |
| `redirect_key` | `:redirect_to` | `"staff_redirect_to"` | Session key holding the saved pre-login `GET` path. |
| `token_key` | `:session_token` | `"staff_session_token"` | Session key holding the rolling `session_token`. |
| `return_to_param` | `false` | `false` | When `true`, appends `?return_to=...` to login redirects and honors a validated local `params["return_to"]` in `after_authentication_url`. |

### Multiple auth scopes and role guards

Named scopes allow one browser session to hold separate identities simultaneously (for example `:staff` and `:citizen`), each with isolated session keys, login path, and finder:

```crystal
Saci::Auth.scope(:staff) do |c|
  c.after_authentication_path = "/staff"
  c.return_to_param = true
end

class StaffController < ApplicationController
  allow_unauthenticated_access :user
  memoize_current_user Staff, scope: :staff
  require_login :staff, roles: %w[admin triage]

  private def find_current_staff(id : UUID) : Staff?
    Staff.find?(id)
  end

  def show
    render plain: current_user(:staff).try(&.name) || ""
  end
end
```

- `memoize_current_user Staff, scope: :staff` defines `current_staff : Staff?`, which `current_user(:staff)` expands to at compile time.
- `login(staff, :staff)`, `logout(:staff)` (leaves other scopes signed in and rotates the session ID; `logout_all` resets everything), `logged_in?(:staff)`, `after_authentication_url(:staff)`, `redirect_to_login(:staff, return_to: ...)`, `require_no_login :staff, only: [:new]`, and `allow_unauthenticated_access :staff, only: [:new, :create]`.
- `require_login :staff, roles: %w[admin triage]` checks `user.role` or `user.roles`, and `require_login :staff, if: ->(user) { user.active? }` runs a custom predicate. Signed-in users failing the guard receive `403` (JSON for `/api/*` or JSON requests, plain text otherwise).
- WebSocket connections can read the same session with `connection.authenticated_user(:staff) { |id| Staff.find?(UUID.new(id)) }` (see [WebSockets](websockets.md)).

## HTTP Basic and Bearer token authentication

Controllers include helpers for stateless API and admin endpoints:

```crystal
class AdminController < ApplicationController
  # Reads admin.name (or admin.user) and admin.password from config/credentials.yml.enc.
  # Fails closed (denies all requests) if either value is missing or empty.
  http_basic_authenticate_with credentials: "admin", realm: "Admin"
end

class MetricsController < ApplicationController
  http_basic_authenticate_with name: ENV["METRICS_USER"]?, password: ENV["METRICS_PASS"]?
end
```

For manual HTTP Basic or Bearer / Token header authentication:

```crystal
class Api::BaseController < Saci::Controller
  before_action :authenticate_token!

  private def authenticate_token!
    authenticate_or_request_with_http_token("API") do |token, _options|
      if user = User.find_by(api_token: token)
        @api_user = user
        true
      else
        false
      end
    end
  end
end
```

`authenticate_with_http_token` accepts both `Authorization: Bearer <token>` and `Authorization: Token token="<token>"`. `authenticate_with_http_basic` and `authenticate_with_http_token` return `Bool` without writing a response; the `authenticate_or_request_with_*` variants write `401` with `WWW-Authenticate` when the block returns `false`.

## Password resets and purpose tokens

### Stateless tokens (`generates_token_for`)

Declare purpose-scoped, HMAC-signed tokens on any `Record::Base` model. The block return value is hashed as a fingerprint (never embedded in plaintext), so changing that attribute automatically invalidates all previously issued tokens:

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  column email : String
  column password_digest : String

  has_secure_password

  # Shorthand for password resets (defaults to expires_in: 15.minutes, uses password_salt):
  generates_password_reset_token

  # Or define any custom purpose:
  generates_token_for :email_confirmation, expires_in: 24.hours do |user|
    user.email
  end
end

token = user.generate_token_for(:password_reset)
user = User.find_by_token_for(:password_reset, token)   # => User? (nil if expired/invalid/password changed)
user = User.find_by_token_for!(:password_reset, token)  # raises RecordNotFound on failure

user.reset_password(params["password"], params["password_confirmation"]) # => Bool
user.reset_password!(params["password"], params["password_confirmation"]) # raises RecordInvalid
```

### Stateful reset tokens

If you prefer database-stored reset tokens, add `reset_password_token : String` and `reset_password_token_expires_at : Time` columns to the model:

```crystal
token = user.issue_password_reset_token!(expires_in: 15.minutes) # stores HMAC digest, returns plaintext once
found = User.find_by_reset_password_token(token)
found.try(&.password_reset_token_valid?(token)) # => true
found.try(&.reset_password(new_password, confirmation)) # clears token columns and saves
```

## Phone one-time codes (`Saci::OTP`)

Requires `require "saci/otp"`.

`Saci::OTP` sends and verifies one-time codes over SMS or WhatsApp. Only HMAC-SHA256 digests of the phone number and code are stored in `saci_otp_codes`; plaintext codes are never persisted.

### Schema and configuration

Generate a migration with `saci generate otp` (which calls `Saci::OTP.create_table(self)`), or create the table idempotently at boot with `Saci::OTP.ensure_schema!`. By default `Saci::OTP.auto_create_table` is `true`; set it to `false` in production after running the migration so missing tables raise `Saci::OTP::MissingTableError` instead of running DDL at request time.

```crystal
require "saci"
require "saci/otp"

Saci::OTP.delivery_method = Saci::OTP::TwilioDelivery.new
Saci::OTP.message = "Your Acme code is %{code}. It expires in %{minutes} minutes."
Saci::OTP.auto_create_table = false
```

| Setting | Default | Description |
| --- | --- | --- |
| `code_length` | `6` | Numeric code length (`4..12`). |
| `expires_in` | `10.minutes` | Code validity duration. |
| `max_attempts` | `5` | Wrong guesses allowed before returning `:too_many_attempts`. |
| `resend_cooldown` | `60.seconds` | Minimum wait before issuing a new code for the same phone and purpose. |
| `phone_limit` / `phone_period` | `5` / `1.hour` | `Saci::Throttle` send cap per normalized phone. |
| `ip_limit` / `ip_period` | `20` / `1.hour` | `Saci::Throttle` send cap per client IP. |
| `verify_ip_limit` / `verify_ip_period` | `50` / `1.hour` | `Saci::Throttle` verify cap per client IP. |
| `verify_phone_limit` / `verify_phone_period` | `20` / `1.hour` | `Saci::Throttle` verify cap per phone (across IPs and resends). |
| `auto_create_table` | `true` | Auto-creates `saci_otp_codes` on first use. |
| `message` | `"Your verification code is %{code}"` | Message template (`%{code}`, `%{minutes}`, `%{purpose}`). |
| `normalize_phone` | Keeps digits and leading `+` | `Proc(String, String)` normalizing phone numbers. |
| `database` | `nil` | Optional dedicated `DB::Database` (defaults to primary `Saci::Record.connection`). |

Because send and verify caps run through `Saci::Throttle`, configure `Saci::Throttle.store = :db` or `RedisStore` in multi-process deployments (see [Security](security.md#rate-limiting)).

### Sending, verifying, and pruning

```crystal
ip = Saci::Throttle.client_ip(context)

result = Saci::OTP.send_code(params["phone"], purpose: "login", ip: ip, channel: :sms)
case result.status
when .sent?
  # result.expires_at holds expiry Time
  redirect_to "/login/verify"
when .cooldown?
  flash[:alert] = "Wait #{result.retry_after}s before requesting a new code."
when .throttled?
  head :too_many_requests
end

check = Saci::OTP.verify(params["phone"], params["code"], purpose: "login", ip: ip)
case check.status
when .verified?          then login(user)
when .invalid?           then flash[:alert] = "Wrong code (#{check.attempts_left} attempts left)."
when .expired?           then flash[:alert] = "Code expired."
when .too_many_attempts? then flash[:alert] = "Too many attempts; request a new code."
when .not_found?         then flash[:alert] = "No active code found."
when .throttled?         then head :too_many_requests
end
```

Use `Saci::OTP.pending?(phone, purpose: "login")` to check whether an active code exists, and schedule `Saci::OTP.prune` in a recurring job to remove expired rows.

### Delivery adapters and testing

| Adapter | Usage | Notes |
| --- | --- | --- |
| `:log` (`OTP::LogDelivery`) | Default | Logs message (including code) to `Saci.logger`. |
| `:test` (`OTP::TestDelivery`) | `Saci::OTP.delivery_method = :test` | Records messages in `Saci::OTP.deliveries`; read with `OTP.last_code(phone)`. |
| `OTP::TwilioDelivery` | `OTP::TwilioDelivery.new` | Sends SMS or WhatsApp (`channel: :whatsapp`) using `TWILIO_ACCOUNT_SID`, `TWILIO_AUTH_TOKEN`, and `TWILIO_FROM` (number or `MG...` Messaging Service SID). |
| `OTP::WebhookDelivery` | `OTP::WebhookDelivery.new(url, token: ...)` | POSTs JSON `{"to", "body", "channel", "purpose"}` with optional Bearer token. |
| Custom `OTP::HttpDeliveryMethod` | Subclass and implement `deliver(message)` | Provides `post_json`, `post_form`, `basic_auth`, and `connect_timeout` / `read_timeout`. Raises `OTP::DeliveryError` on failures. |

Include `Saci::OTP::TestHelpers` in specs for `last_otp_code`, `last_otp_message`, `assert_otp_sent`, and `assert_no_otp_sent`.

## Authenticator-app 2FA (`Saci::TOTP` and `has_two_factor`)

Requires `require "saci/otp"`.

### `Saci::TOTP`

`Saci::TOTP` implements RFC 6238 TOTP (HMAC-SHA1), RFC 4226 HOTP, `otpauth://` provisioning URIs, and one-time backup codes:

```crystal
require "saci/otp"

secret = Saci::TOTP.random_secret # 160-bit base32 secret (never log it)
code = Saci::TOTP.code(secret)    # => "492039"
Saci::TOTP.verify(secret, params["code"], drift: 1) # => Bool (allows +/- 1 period skew)

uri = Saci::TOTP.provisioning_uri(secret, issuer: "Acme", account: "ada@example.com")
# Pass `uri` to a QR generator

# Backup codes (store only digests, never plaintext)
codes = Saci::TOTP.generate_backup_codes(count: 10, length: 10)
digests = codes.map { |c| Saci::TOTP.backup_code_digest(c) }
Saci::TOTP.verify_backup_code_digest(submitted, stored_digest) # => Bool
```

### Model integration (`has_two_factor`)

Declare the storage columns on your model and add `has_two_factor`:

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  column email : String
  column otp_secret : String
  column two_factor_enabled : Bool, default: false

  has_two_factor issuer: "Acme"
end
```

| Option | Default | Description |
| --- | --- | --- |
| `secret_column` | `:otp_secret` | Column storing the base32 secret. |
| `enabled_column` | `:two_factor_enabled` | Boolean column indicating whether 2FA is active. |
| `issuer` | `nil` | Default issuer label for provisioning URIs. |
| `digits` | `6` | Code length (`6..10`). |
| `period` | `30` | Time step in seconds. |
| `drift` | `1` | Adjacent periods accepted in each direction. |

Generated methods on the model:

- `generate_two_factor_secret!` — generates and saves a secret without enabling 2FA yet (verify one code from the user's app before enabling).
- `enable_two_factor!` — generates a secret if missing, sets `two_factor_enabled = true`, saves, and returns the secret.
- `disable_two_factor!` — sets `two_factor_enabled = false`, clears the secret, and saves.
- `two_factor_enabled?` — `true` when the secret is present and `two_factor_enabled` is `true`.
- `two_factor_secret` — returns the stored secret `String?`.
- `two_factor_provisioning_uri(account, issuer: ...)` — returns the `otpauth://totp/...` URI.
- `verify_two_factor_code(code, drift: ...)` — constant-time verification against the stored secret.

## Authorization (`Saci::Policy`)

Define policies by subclassing `Saci::Policy` and binding each policy to a model class with `resource`:

```crystal
class PostPolicy < Saci::Policy
  resource Post

  allow :read

  role :editor do
    can :create, Post
    can :update, Post
  end

  role :admin do
    can :manage, :all
  end

  scope do
    if role?(:admin) || role?(:editor)
      scope
    else
      scope.where(status: "published")
    end
  end
end
```

Inside `role`, `can :manage, ...` matches any action and `can :..., :all` matches any resource.

### Setting the authorization context

Policies read `user` and `roles` from the fiber-local `Saci::Authorization` context. Set them in a `before_action` (or wrap service calls with `Saci::Authorization.with_context`):

```crystal
class ApplicationController < Saci::Controller
  before_action :set_authorization_context

  private def set_authorization_context
    Saci::Authorization.current_user = current_user
    Saci::Authorization.current_roles = current_user ? [current_user.role] : [] of String
  end
end

# Or scoped around a block (restores previous context in ensure):
Saci::Authorization.with_context(user: current_user, roles: [:editor]) do
  PostPolicy.new.authorize!(:update, post)
end
```

### Controller helpers

Controllers include `Saci::AuthorizationControllerHelpers`:

```crystal
class PostsController < ApplicationController
  def index
    @posts = policy_scope(Post).order(created_at: :desc).to_a
    render_template :index
  end

  def update
    @post = Post.find(params["id"])
    authorize!(:update, @post) # raises Saci::Authorization::NotAuthorizedError if denied
    @post.update!(title: params["title"])
    render json: @post
  end
end
```

- `authorize!(action, resource, policy: nil)` raises `Saci::Authorization::NotAuthorizedError` when denied (pass `policy:` to use a policy not registered with `resource`).
- `can?(action, resource, policy: nil)` returns `Bool`.
- `policy_scope(Post)` or `policy_scope(Post.where(archived: false))` invokes the policy's `resolve(scope)` block.
- Missing policy registrations raise `Saci::Authorization::PolicyNotFoundError`.

## JSON serializers (`Saci::Serializer`)

`Saci::Serializer(T)` shapes JSON responses at compile time without runtime reflection:

```crystal
class CommentSerializer < Saci::Serializer(Comment)
  attributes :id, :body
end

class PostSerializer < Saci::Serializer(Post)
  attributes :id, :title, :created_at
  attribute(:headline) { object.title.upcase }
  has_many :comments, serializer: CommentSerializer
  has_one :author, serializer: UserSerializer
end

# Single record
render json: PostSerializer.new(post, root: "post", key_transform: :camel)
PostSerializer.new(post, only: [:id, :title], include: [:author]).to_json

# Collections
render json: PostSerializer.collection(posts, root: true, except: [:created_at])
```

Class-level defaults `root "post"` and `key_transform :camel` (supports `:snake`, `:camel`, `:camel_upper` / `:pascal`) can be overridden per render via `only:`, `except:`, `include:`, `root:` (`String`, `Symbol`, `true`, or `false`), and `key_transform:`.

## Audit trails (`Saci::Audit`)

`Saci::Record::Base` includes `Saci::Auditable`. Call `audited` on a model to record `create`, `update`, and `destroy` snapshots into `saci_audits`:

```crystal
# Migration
class CreateSaciAudits < Saci::Record::Migration
  def change
    Saci::Audit.create_table(self)
  end
end

# Model
class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column status : String

  audited only: [:title, :status] # or `audited except: [:internal_notes]`
end
```

By default `id`, `created_at`, and `updated_at` are excluded when `only:` is omitted. For quick boot-time setup in development or tests, call `Saci::Audit.ensure_schema!`.

Attach the actor, tenant, and extra metadata through the fiber-local context:

```crystal
Saci::Audit.with_context(user: current_user, tenant: current_tenant, metadata: {"ip" => JSON::Any.new(ip)}) do
  post = Post.create!(title: "Draft", status: "draft")
  post.update!(title: "Published", status: "published")
end

entries = post.audits          # => Array(Saci::Audit::Entry)
latest = post.latest_audit     # => Saci::Audit::Entry?
post.audit_changes             # => Hash(String, JSON::Any) from the last save

# Roll back an update entry
post.restore_from!(latest) if latest && latest.update?

# Record a custom domain event
Saci::Audit.record(post, "approve", {"status" => JSON::Any.new({"before" => JSON::Any.new("draft"), "after" => JSON::Any.new("approved")})})
```

For attribute filtering and query-parameter search (`searchable_attributes` and `Model.search(params)`), see [Queries](queries.md) and [Models](models.md).
