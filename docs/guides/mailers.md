# Mailers and inbound email

`Saci::Mailer` builds and sends multipart text/HTML emails with layouts, attachments, callbacks, DKIM signing, development previews, and multiple delivery adapters (file, test, sendmail, SMTP, SendGrid, Mailgun, Postmark, and Amazon SES). `Saci::Mailbox` receives, parses, persists, and routes inbound MIME emails from HTTP webhooks or raw email sources.

Feature availability:

- `Saci::Mailer` is included in Saci core (`require "saci"`).
- `Mail#deliver_later` requires the background jobs feature (`require "saci/job"`). Calling `deliver_later` without it raises a compile-time error.
- `Saci::Mailbox` (inbound email) is opt-in: add `require "saci/mailbox"` (which also loads `saci/job`).

## Defining mailers

Subclass `Saci::Mailer::Base` (or `ApplicationMailer` in a generated application) and define actions as **class methods** returning `Saci::Mailer::Mail`:

```crystal
class UserMailer < Saci::Mailer::Base
  default_from "noreply@example.com"
  default_reply_to "support@example.com"
  layout "mailer"

  def self.welcome(email : String, name : String) : Saci::Mailer::Mail
    mail(to: email, subject: "Welcome, #{name}!") do |format|
      format.text { "Hello #{name},\n\nWelcome aboard." }
      format.html { "<h1>Welcome, #{HTML.escape(name)}!</h1>" }
    end
  end
end
```

To generate a mailer and its spec, run `saci g mailer User` (see [the CLI reference](../reference/cli.md)).

### The `mail` macro

`mail` accepts these options:

| Option | Type | Description |
|---|---|---|
| `to` | `String \| Array(String)` | Required recipient address or list of addresses. |
| `subject` | `String` | Required subject line. Non-ASCII subjects are RFC 2047-encoded on the wire. |
| `from` | `String?` | Sender address (defaults to `default_from`). |
| `cc` | `String \| Array(String) \| Nil` | Carbon-copy recipients. |
| `bcc` | `String \| Array(String) \| Nil` | Blind carbon-copy recipients (sent via SMTP/provider envelope, omitted from MIME headers). |
| `reply_to` | `String?` | `Reply-To` address (defaults to `default_reply_to`). |
| `headers` | `Hash(String, String)?` | Additional MIME headers (merged with `headers[...]` set before `mail`). CR/LF characters are stripped to prevent header injection. |
| `attachments` | `Array(Saci::Mailer::Attachment)?` | Additional attachments (merged with `attachments[...]` staged before `mail`). |

Inside the `mail` block, call `format.text { ... }` and optionally `format.html { ... }` to produce a `multipart/alternative` message. If only `format.text` is supplied (or no block is given), the message is `text/plain; charset=UTF-8`.

### Parameterized mailers

Pass parameters with `.with(...)` and read them through `params` inside zero-argument class methods:

```crystal
class DigestMailer < Saci::Mailer::Base
  default_from "noreply@example.com"

  def self.weekly : Saci::Mailer::Mail
    email = params.as_s(:email)
    count = params.as_i(:count)
    mail(to: email, subject: "Your weekly digest (#{count} updates)") do |format|
      format.text { "You have #{count} new updates." }
    end
  end
end

DigestMailer.with(email: "a@b.c", count: 5).weekly.deliver_now
```

`Saci::Mailer::Params` converts values to JSON (`String`, `Int`, `Float`, `Bool`, `Nil`, `Time`, `Symbol`, `Array(String)`, `Hash(String, String)`, `JSON::Any`; other objects fall back to `to_s`). Read values with `params[:key]`, `params[:key]?`, `params.as_s`, `params.as_s?`, `params.as_i`, `params.as_i?`, `params.as_bool`, and `params.as_bool?`.

### Layouts

Register named layouts once at boot, using `<%= content %>` as the body placeholder (if omitted, the body is appended):

```crystal
Saci::Mailer.register_layout(
  "mailer",
  text: "== MyApp ==\n\n<%= content %>\n\n-- MyApp",
  html: "<html><body><div class=\"mail\"><%= content %></div></body></html>",
)
```

Or load layouts from files:

```crystal
Saci::Mailer.register_layout_file(
  "mailer",
  text_path: "app/views/layouts/mailer.text",
  html_path: "app/views/layouts/mailer.html",
)
```

In a mailer class, select a layout with `layout "mailer"`, or load `<directory>/<name>.text` and `<directory>/<name>.html` directly with `layout_file "mailer", directory: "app/views/layouts/mailer"`.

### Attachments and inline attachments

Stage attachments on the fiber-local draft before calling `mail`. Regular attachments use `attachments[...]`; inline images use `attachments.inline[...]`:

```crystal
class InvoiceMailer < Saci::Mailer::Base
  default_from "billing@example.com"

  def self.receipt(email : String, pdf_path : String, logo_bytes : Bytes) : Saci::Mailer::Mail
    attachments["invoice.pdf"] = {mime_type: "application/pdf", path: pdf_path}
    attachments["notes.txt"] = "Thank you for your payment."
    attachments.inline["logo.png"] = {mime_type: "image/png", content: logo_bytes}

    mail(to: email, subject: "Your receipt") do |format|
      format.text { "Your invoice is attached." }
      format.html { %(<img src="cid:logo.png"><p>Your invoice is attached.</p>) }
    end
  end
end
```

- Inline attachments default their `Content-ID` to the filename (or an ASCII fallback for non-ASCII filenames) so HTML bodies can reference `cid:<filename>`. Pass `content_id:` in the tuple or hash to override it.
- MIME types are inferred from common extensions via `Saci::Mailer.mime_type_for` when `mime_type:` is omitted (falling back to `application/octet-stream`).
- Attachment sizes are bounded by `Saci::Mailer.max_attachment_size` (default 25 MiB) and `Saci::Mailer.max_total_attachment_size` (default 50 MiB). Exceeding either raises `Saci::Mailer::AttachmentTooLarge`.

### Headers, helpers, and callbacks

Set custom headers before calling `mail` (or in `before_action`), or pass `headers:` directly to `mail`:

```crystal
headers["X-Campaign"] = "onboarding"
```

`Saci::Mailer::Base` extends `Saci::Mailer::ViewHelpers`:

- `mail_to(address, name = nil, *, subject: nil, cc: nil, bcc: nil, body: nil, class_: nil)` builds an escaped `<a href="mailto:...">` tag.
- `mailer_url(path = "/", *, host: nil, protocol: nil)` builds an absolute URL using `Saci::Mailer.configure_url_options(host: "example.com", protocol: "https")` (or `Saci::Mailer.default_host` / `default_protocol`).
- `mailer_path(path = "/")` normalizes a relative path.

Callbacks (`before_action`, `after_action`, `around_action`, and `rescue_from ... with: :handler`) run around the `mail` build on class methods and support `only:` and `except:` filters:

```crystal
class AccountMailer < Saci::Mailer::Base
  default_from "noreply@example.com"
  before_action :add_tracking_header, only: :welcome

  def self.add_tracking_header : Nil
    headers["X-Action"] = action_name || "unknown"
  end

  def self.welcome(email : String) : Saci::Mailer::Mail
    mail(to: email, subject: "Welcome") do |format|
      format.text { "Hello!" }
    end
  end
end
```

## Delivery adapters

Set the active delivery adapter with `Saci::Mailer.delivery_adapter =` (aliased as `Saci::Mailer.delivery_method =`):

| Adapter | Description | Configuration |
|---|---|---|
| `:file` (default) | Writes `.eml` MIME files to disk for development inspection. | `Saci::Mailer.file_path = "tmp/mails"` |
| `:test` | Appends `Mail` objects to `Saci::Mailer.deliveries` in memory. | Clear with `Saci::Mailer.clear_deliveries!` |
| `:sendmail` | Pipes MIME output to the local `sendmail` binary (`-t -oi -f <from>`). | `Saci::Mailer.sendmail_path = "/usr/sbin/sendmail"` |
| `:smtp` | Built-in pure-Crystal SMTP client with STARTTLS and `AUTH LOGIN`. | `Saci::Mailer.smtp_settings = Saci::Mailer::SmtpSettings.new(...)` |
| `:sendgrid` | SendGrid v3 JSON API (`https://api.sendgrid.com/v3/mail/send`). | `SENDGRID_API_KEY` or `Saci::Mailer.sendgrid_settings` |
| `:mailgun` | Mailgun v3 multipart API (`https://api.mailgun.net/v3/<domain>/messages`). | `MAILGUN_API_KEY` + `MAILGUN_DOMAIN` or `Saci::Mailer.mailgun_settings` |
| `:postmark` | Postmark JSON API (`https://api.postmarkapp.com/email`). | `POSTMARK_API_KEY` or `Saci::Mailer.postmark_settings` |
| `:ses` | Amazon SES v2 API signed with built-in AWS SigV4 (sends raw MIME). | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION` or `Saci::Mailer.ses_settings` |

HTTP provider failures raise `Saci::Mailer::DeliveryError` with `provider`, `status`, and `body`. SMTP failures raise `Saci::Mailer::SmtpError` with `code` and message.

### SMTP configuration

```crystal
Saci::Mailer.delivery_adapter = :smtp
Saci::Mailer.smtp_settings = Saci::Mailer::SmtpSettings.new(
  host: "smtp.example.com",
  port: 587,
  username: ENV["SMTP_USER"]?,
  password: ENV["SMTP_PASSWORD"]?,
  helo_domain: "example.com",
  tls: :auto,
)
```

| Option (`SmtpSettings`) | Default | Description |
|---|---|---|
| `host` | `"localhost"` | SMTP server hostname. |
| `port` | `25` | SMTP server port (typically `587` for STARTTLS submission). |
| `username` | `nil` | Username for `AUTH LOGIN`. When set, plaintext auth is refused unless `tls: :never`. |
| `password` | `nil` | Password for `AUTH LOGIN`. |
| `helo_domain` | `"localhost"` | Domain sent in the `EHLO` command. |
| `tls` | `:auto` | `:auto` upgrades with `STARTTLS` when advertised; `:always` raises `SmtpError` if `STARTTLS` is unavailable; `:never` sends plaintext. |

Set `SMTP_DEBUG=1` in the environment to print the SMTP command/response trace to `STDERR`.

### HTTP provider settings

Each HTTP provider struct accepts `connect_timeout` (default `10.seconds`) and `read_timeout` (default `30.seconds`) in addition to provider-specific options:

- `SendgridSettings.new(api_key: nil, endpoint: "https://api.sendgrid.com/v3/mail/send", ...)`
- `MailgunSettings.new(api_key: nil, domain: nil, api_base: "https://api.mailgun.net", ...)`
- `PostmarkSettings.new(api_key: nil, endpoint: "https://api.postmarkapp.com/email", message_stream: nil, ...)`
- `SesSettings.new(access_key_id: nil, secret_access_key: nil, session_token: nil, region: nil, endpoint: nil, sign_requests: true, ...)` (region falls back to `AWS_REGION`, `AWS_DEFAULT_REGION`, or `"us-east-1"`).

### DKIM signing

To sign outgoing MIME messages (`:file`, `:sendmail`, `:smtp`, and `:ses` raw MIME) with `rsa-sha256` (`relaxed/relaxed` canonicalization):

```crystal
Saci::Mailer.dkim_settings = Saci::Mailer::DkimSettings.from_file(
  domain: "example.com",
  selector: "mail",
  path: "config/dkim/example.com.pem",
)
```

`DkimSettings` signs `["from", "to", "subject", "date", "message-id", "mime-version", "content-type"]` by default (override via `headers:`).

## Synchronous and asynchronous delivery

- `deliver_now` delivers immediately using the configured `Saci::Mailer.delivery_adapter`.
- `deliver_later` (requires `require "saci/job"`) renders the `Mail` immediately into a JSON payload and enqueues `Saci::Mailer::DeliveryJob` (default queue `:mailers`):

```crystal
require "saci"
require "saci/job"

UserMailer.welcome("a@b.c", "Alice").deliver_now
UserMailer.welcome("a@b.c", "Alice").deliver_later
UserMailer.welcome("a@b.c", "Alice").deliver_later(wait: 5.minutes)
UserMailer.welcome("a@b.c", "Alice").deliver_later(wait_until: 1.hour.from_now, queue: "high_priority")
```

See [Background jobs](jobs.md) for queue adapters and worker setup.

## Previews in development

Register previews with `Saci::Mailer::Preview.register` and mount `Saci::Mailer::PreviewController`:

```crystal
Saci::Mailer::Preview.register("welcome") do
  UserMailer.welcome("demo@example.com", "Demo User")
end

router = Saci::Router.new.draw do |r|
  r.get "/saci/mailers", Saci::Mailer::PreviewController, :index
  r.get "/saci/mailers/:name", Saci::Mailer::PreviewController, :show
end
```

`Saci::Mailer::Preview.enabled` defaults to `Saci.env != "production"` and returns `404` when disabled. `PreviewController` has no built-in authentication; guard it with a `before_action` if you enable it outside development.

## Testing mailers

Use the `:test` delivery adapter with `Saci::Mailer::TestHelpers` (loaded by core; `assert_enqueued_emails` and `assert_enqueued_email_with` are added when `require "saci/job"` is loaded):

```crystal
include Saci::Mailer::TestHelpers

Saci::Mailer.delivery_adapter = :test
Saci::Mailer.clear_deliveries!

assert_emails(1) do
  UserMailer.welcome("a@b.c", "Alice").deliver_now
end

Saci::Mailer.deliveries.last.subject.should eq("Welcome, Alice!")
```

See [Testing](testing.md) for test suite configuration.

## Inbound email (`Saci::Mailbox`)

`Saci::Mailbox` receives raw MIME emails (via HTTP webhooks or programmatically), parses them with a built-in RFC 822/MIME parser, persists deduplicated `InboundEmail` rows, and routes each message to a mailbox class.

Add the opt-in require:

```crystal
require "saci"
require "saci/mailbox"
```

### Schema setup

`Saci::Mailbox::InboundEmail` stores records in `saci_inbound_emails` (deduplicated by a unique index on `message_id`). Create the table either at boot or in a migration:

```crystal
# At boot or in specs (idempotent):
Saci::Mailbox.ensure_schema!

# Or in a migration:
class CreateInboundEmails < Saci::Record::Migration
  def change
    Saci::Mailbox::InboundEmail.create_table(self)
  end
end
```

### Defining mailboxes

Subclass `Saci::Mailbox::Base` and implement `process`. Each subclass registers itself automatically for symbol/string routing (`SupportMailbox` resolves from `:support`, `"support"`, or `"SupportMailbox"`):

```crystal
class SupportMailbox < Saci::Mailbox::Base
  before_processing :ensure_sender

  def process
    if mail.subject.downcase.includes?("spam")
      bounce_with "Re: #{mail.subject}", "Message rejected."
    else
      Ticket.create!(
        sender: mail.from,
        subject: mail.subject,
        body: mail.text_body,
      )
    end
  end

  private def ensure_sender
    bounce_with "Rejected", "Missing From address." if mail.from.empty?
  end
end
```

Inside a mailbox subclass:

- `mail` returns the parsed `Saci::Mailbox::Message`.
- `inbound_email` returns the `Saci::Mailbox::InboundEmail` record.
- `deliver(mail)` sends a `Saci::Mailer::Mail` via `deliver_now`.
- `bounce_with(mail)` or `bounce_with(subject, body, to: nil, from: nil)` sends a bounce message, marks the inbound email `bounced`, and aborts `process`.
- `relay_to(address, subject_prefix: "Fwd: ")` forwards the text/HTML body to another address via `Saci::Mailer`.
- `incinerate` (alias `forget`) clears `raw_email` from the database while keeping parsed JSON metadata and status; `incinerate_later` enqueues `Saci::Mailbox::IncinerationJob` (queue `:mailbox`).
- Lifecycle hooks: `before_processing`, `around_processing`, `after_processing`, and `rescue_from`.

### Routing inbound emails

Configure `Saci::Mailbox.router` (or use `Saci::Mailbox.draw`). Routes are evaluated in order; the first match wins:

```crystal
Saci::Mailbox.router = Saci::Mailbox::Router.new.draw do |r|
  r.route SpamMailbox, subject: /spam/i
  r.route SupportMailbox, to: "support@example.com"
  r.route BillingMailbox, to: ["billing@example.com", "invoices@example.com"]
  r.route ->(inbound : Saci::Mailbox::InboundEmail) {
    inbound.mail.has_attachments?
  }, mailbox: FilesMailbox
  r.route all: :backup # resolves BackupMailbox
end
```

Conditions (`to:`, `from:`, `subject:`) combine with AND when specified together. If no route matches, `Saci::Mailbox::NoRouteError` is raised.

### Mounting HTTP ingress

Mount the webhook endpoint with `Saci::Mailbox.mount(router)`:

```crystal
Saci::Mailbox.ingress_password = ENV["SACI_MAILBOX_INGRESS_PASSWORD"]?

router = Saci::Router.new.draw do |r|
  r.root HomeController, :index
end
Saci::Mailbox.mount(router) # POST /rails/action_mailbox/:provider/inbound_emails
# Or custom path: Saci::Mailbox.mount(router, path: "/inbound/email")
```

Ingress behavior and authentication:

- Set `SACI_MAILBOX_INGRESS_PASSWORD` (or `Saci::Mailbox.ingress_password=`). Requests authenticate via `Authorization: Bearer <password>`, HTTP Basic auth (password checked, username ignored), `X-Saci-Mailbox-Token: <password>`, or `X-Action-Mailbox-Token: <password>`. If no password is set, ingress accepts unauthenticated requests—always configure a password in deployed environments.
- Accepts raw MIME bodies (`message/rfc822`, `text/plain`) or JSON/form/multipart provider payloads containing one of: `email`, `raw_email`, `raw-email`, `message`, `raw`, `body-mime`, `RawEmail`, or `Content`.
- Returns `204 No Content` on success, `401 Unauthorized` on invalid credentials, and `422 Unprocessable Entity` on missing/oversized/malformed email or routing failure.

Configuration options on `Saci::Mailbox`:

| Option | Default | Description |
|---|---|---|
| `ingress_password` | `ENV["SACI_MAILBOX_INGRESS_PASSWORD"]?` | Shared secret checked by `IngressController`. |
| `max_ingress_size` | `10 MiB` (`10_485_760`) | Maximum accepted inbound email byte size. |
| `incinerate_after_processing` | `false` | When `true`, automatically clears `raw_email` after processing or bouncing. |
| `relay_from` | `"mailbox@localhost"` | Fallback `From` address used by `relay_to` if the inbound message has none. |
| `bounce_from` | `"mailbox@localhost"` | Default `From` address used by `bounce_with(subject, body)`. |
| `fixture_path` | `"spec/fixtures/action_mailbox"` | Base directory searched by `create_inbound_email_from_fixture`. |

### `InboundEmail` and `Message.parse`

Parse raw MIME directly without touching the database using `Saci::Mailbox::Message.parse`:

```crystal
msg = Saci::Mailbox::Message.parse(raw_mime)
msg.from             # => "alice@example.com"
msg.from_name        # => "Alice" (String?)
msg.to               # => ["support@example.com"]
msg.cc               # => Array(String)
msg.subject          # => RFC 2047-decoded String
msg.message_id       # => "<abc@example.com>"
msg.in_reply_to      # => String?
msg.references       # => Array(String)
msg.date             # => Time?
msg.text_body        # => String (alias: `body`)
msg.html_body        # => String?
msg.attachments      # => Array(Saci::Mailbox::Attachment)
msg.header("X-Foo")  # => String?
```

`Message.parse` handles folded headers, RFC 2047 encoded words (`B` and `Q`), RFC 2231 attachment filenames, `multipart/*` trees, base64 and quoted-printable transfer encodings, and UTF-8/ISO-8859-1/Windows-1252 charsets.

Persist and process programmatically with `InboundEmail`:

```crystal
inbound = Saci::Mailbox::InboundEmail.receive(raw_mime) # deduplicates on Message-ID
inbound.process
inbound.status      # => "processed" (pending, processing, processed, bounced, failed)
inbound.processed?  # => true
inbound.incinerate
```

For specs, include `Saci::Mailbox::TestHelpers` for `create_inbound_email_from_mail`, `create_inbound_email_from_source`, `create_inbound_email_from_fixture`, `perform_processing`, `assert_emails_received`, `assert_no_emails`, and `clear_inbound_emails!`.
