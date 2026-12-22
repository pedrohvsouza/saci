# WebSockets

`Saci::Cable` provides multiplexed WebSocket channels, connection authentication, server-side broadcasting, and multi-process pub/sub fan-out over an ActionCable-compatible JSON protocol. Use it for live chat, notifications, collaborative updates, and real-time Turbo Stream pushes.

`Saci::Cable` is part of Saci core (`require "saci"`), which also loads record-derived stream helpers (`saci/cable_record`), the database-backed server (`saci/cable_solid`), and same-host UDP wakeups (`saci/cable_wake`). Two companion modules are opt-in:

- `require "saci/cable_pg"` (together with `require "pg"`) enables PostgreSQL `LISTEN`/`NOTIFY` for `Saci::Cable::PostgresServer`. Neither `require "saci"` nor `require "saci/all"` loads it because Saci does not link the `pg` driver automatically.
- `require "saci/cable_testing"` adds `cable_client` and `cable_server` helpers to `Saci::TestSession` (the broadcast and connection assertion methods in `Saci::Cable::TestHelpers` are already included in `Saci::TestSession` by core).

## Mounting Cable on the router

Define a channel by subclassing `Saci::Cable::Channel` (or `ApplicationChannel` in a generated application) and mount one or more channels on the router with `Router#cable`:

```crystal
class ChatChannel < Saci::Cable::Channel
  def subscribed
    room = params["room"]?.try(&.as_s?) || "lobby"
    stream_from "room:#{room}"
  end

  def receive(data : JSON::Any)
    room = params["room"]?.try(&.as_s?) || "lobby"
    Saci::Cable.broadcast("room:#{room}", {text: data["text"]?})
  end
end

router = Saci::Router.new.draw do |r|
  r.cable "/cable", ChatChannel
end
```

`r.cable` accepts any number of channel classes and an optional `server:` argument (defaults to `Saci::Cable.server`):

```crystal
router = Saci::Router.new.draw do |r|
  r.cable "/cable", ChatChannel, NotificationsChannel, server: custom_server
end
```

For raw WebSockets without the ActionCable framing protocol, use `r.websocket`:

```crystal
router = Saci::Router.new.draw do |r|
  r.websocket "/live" do |socket, ctx, params|
    socket.on_message { |msg| socket.send("echo: #{msg}") }
  end
end
```

To generate a channel and its spec, run `saci g channel Chat` (see [the CLI reference](../reference/cli.md)).

## Connection authentication and identifiers

Register a connection-level authentication hook with `Saci::Cable.identify` (aliased as `Saci::Cable.on_connect`). The hook runs once per WebSocket upgrade, before the `welcome` frame and before any channel subscription is processed.

The `Saci::Cable::Connection` passed to the hook exposes the HTTP upgrade state:

| Method | Return type | Description |
|---|---|---|
| `connection.params` | `Saci::Params` | Path and query parameters from the upgrade request. |
| `connection.request` | `HTTP::Request?` | Underlying upgrade request (`nil` for synthetic connections without an HTTP context). |
| `connection.headers` | `HTTP::Headers?` | Upgrade request headers, such as `Origin` and `Cookie`. |
| `connection.cookies` | `Saci::CookieJar?` | Cookie jar backed by the upgrade request (supports signed and encrypted cookie reads). |
| `connection.session` | `Saci::Session?` | Session loaded from the upgrade request cookie. |
| `connection.session_user_id(scope = :user)` | `String?` | User ID stored for the given auth scope, or `nil`. |
| `connection.authenticated_user(scope = :user, &)` | Block return type | Resolves the signed-in record and verifies its rolling `session_token` when present. |
| `connection.identifier` | `String` | Stable per-socket ID (also aliased as `connection_identifier`). |

Call `connection.reject_unauthorized_connection` to reject the connection, close the socket, and skip the `welcome` frame. Any unhandled exception raised inside `identify` is passed to `Saci::Cable.on_error` and also rejects the connection.

```crystal
Saci::Cable.identify do |connection|
  # Optional Origin check
  origin = connection.headers.try(&.["Origin"]?)
  connection.reject_unauthorized_connection if origin && origin != "https://app.example.com"

  user = connection.authenticated_user(:user) { |id| User.find?(id.to_i64) }
  connection.reject_unauthorized_connection if user.nil?
  connection.current_user = user
end
```

You can also authenticate using a query parameter or cookie directly:

```crystal
Saci::Cable.identify do |connection|
  token = connection.params["token"]? || connection.cookies.try(&.["api_token"])
  user = token.try { |t| User.find_by(api_token: t) }
  connection.reject_unauthorized_connection if user.nil?
  connection.set_identifier("current_user", user)
end
```

### Exposing identifiers on channels

`Connection#set_identifier(name, value)` stores values of type `Saci::Cable::IdentifierValue` (`String | Int32 | Int64 | Float64 | Bool | Time | JSON::Any | Saci::Record::Base | Nil`). `connection.current_user=` is a shorthand for `set_identifier("current_user", value)`.

Declare typed accessors on a base channel class with `identified_by`:

```crystal
abstract class ApplicationChannel < Saci::Cable::Channel
  identified_by :current_user, User
  identified_by :tenant_id # untyped: returns Saci::Cable::IdentifierValue
end

class ProfileChannel < ApplicationChannel
  def subscribed
    user = current_user
    reject if user.nil?
    stream_for user
  end
end
```

Once `Cable.identify` finishes, Saci releases the HTTP `context` and `response` objects from the connection so idle sockets do not retain upgrade state. `request`, `headers`, `cookies`, and `session` remain readable.

### Disconnecting remote connections

You can inspect or close live connections on the current process with `Saci::Cable.remote_connections` (or `server.remote_connections`):

```crystal
# Disconnect every socket identified by a given user
Saci::Cable.remote_connections.where(current_user: user).disconnect

# Disconnect a specific socket by connection identifier
Saci::Cable.remote_connections.where(identifier: conn_id).disconnect

# Disconnect all sockets on the server
Saci::Cable.server.disconnect_all
```

`remote_connections` is process-local; multi-process pub/sub adapters fan out broadcast messages, not disconnect commands.

## Channels

A channel class handles the lifecycle of a single subscription on a connection. Each subscription gets its own channel instance with `connection`, `identifier`, and `params` (`Hash(String, JSON::Any)` parsed from the client subscription identifier).

### Lifecycle hooks

| Hook | When it runs |
|---|---|
| `connect` | Before `subscribed` on each subscription. Use for per-channel authorization checks. |
| `subscribed` | When the client subscribes. Open streams with `stream_from` or `stream_for`, or call `reject` to refuse the subscription. |
| `receive(data : JSON::Any)` | When the client sends a `message` command for this subscription. |
| `unsubscribed` | When the client unsubscribes or the WebSocket closes. |

Control methods available inside a channel:

- `reject` aborts the subscription and sends `{"type":"reject_subscription","identifier":...}` to the client.
- `reject_unauthorized_connection` stops periodic timers, closes the entire WebSocket connection, and raises `Saci::Cable::RejectedError`.
- `disconnect` stops this channel's periodic timers and closes the WebSocket connection.
- `transmit(payload)` sends a message to this single subscription only, bypassing pub/sub streams.

### Streams

Subscribe and unsubscribe to streams from `subscribed` or `receive`:

- `stream_from(stream : String)` subscribes to a named stream.
- `stream_for(broadcastable, prefix : String? = nil)` derives a stream name from a record or collection and subscribes to it (returns the stream name).
- `stream_or_reject_for(broadcastable, prefix : String? = nil)` calls `stream_for` if `broadcastable` is non-nil, or calls `reject` if `nil`.
- `stop_stream(stream : String)` and `stop_stream_for(broadcastable, prefix : String? = nil)` remove one stream without unsubscribing the channel.
- `stop_all_streams` removes every stream for the channel instance.

A channel does not need to open any stream to receive client messages via `receive` and reply with `transmit`.

### Periodic timers

Use the `periodically` macro to run a block on an interval while a subscription is active. Multiple `periodically` blocks can be declared on a channel and are inherited by subclasses:

```crystal
class HeartbeatChannel < Saci::Cable::Channel
  periodically 5.seconds do
    transmit({type: "ping", at: Time.utc.to_unix})
  end

  def subscribed
    stream_from "heartbeat"
  end
end
```

Timers start after `subscribed` succeeds and stop automatically on `unsubscribe`, `disconnect`, or socket close. Exceptions inside a timer handler are forwarded to `Saci::Cable.on_error` and do not stop subsequent ticks.

## Broadcasting

Send a payload to every subscriber of a stream with `Saci::Cable.broadcast`:

```crystal
Saci::Cable.broadcast("room:lobby", {user: "alice", text: "Hello"})
```

Channel classes also provide `broadcast_to`:

```crystal
ChatChannel.broadcast_to("room:lobby", {text: "Hello"})
ChatChannel.broadcast_to("room:lobby", {text: "Hello"}, server: custom_server)
```

Payloads are serialized to JSON once per broadcast and shared across matching subscribers. If a channel subclass overrides `deliver(identifier : String, payload)`, Saci falls back to passing the payload object to `deliver` for that channel.

### Model and record broadcasts

Record-derived stream names live in `src/saci/cable_record.cr`, which is loaded automatically by `require "saci"` (you can also `require "saci/cable_record"` explicitly when loading `saci/cable` standalone).

By default, `Saci::Cable.broadcasting_for(record)` produces `saci:<Model>:<id>` (or `saci:<Model>:new` for an unsaved record). Declare `broadcasts_for` on a model to customize the prefix:

```crystal
class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String

  broadcasts_for :posts # stream name: "posts:<id>"
  # A bare `broadcasts_for` uses the model's table name.
end

class PostsChannel < Saci::Cable::Channel
  def subscribed
    post = Post.find?(params["id"]?.try(&.as_i64?) || 0_i64)
    stream_or_reject_for post
  end
end
```

Publish to the record's stream from anywhere in your application:

```crystal
PostsChannel.broadcast_to(post, {title: post.title})

# Or using the derived stream name directly:
Saci::Cable.broadcast(post.broadcasting_stream, {title: post.title})
Saci::Cable.broadcast(Saci::Cable.broadcasting_for(post), {title: post.title})
```

You can pass an explicit `prefix:` to `stream_for`, `broadcast_to`, or `Saci::Cable.broadcasting_for`, and you can pass an `Enumerable` of records (their derived stream names are sorted and joined with `:`).

## Pub/sub adapters

The default `Saci::Cable::Server` fans out messages within a single process. For multi-process or multi-host deployments, assign `Saci::Cable.server` during application boot.

### In-memory server (default)

`Saci::Cable::Server` requires no external services and handles single-process apps:

```crystal
Saci::Cable.server = Saci::Cable::Server.new(
  max_connections: 10_000,
  message_buffer_size: 256,
)
```

| Option | Default | Description |
|---|---|---|
| `max_connections` | `0` (unlimited) | Maximum concurrent WebSocket connections. Connections above this limit are closed and reported via `Cable.on_error`. |
| `message_buffer_size` | `256` | Maximum queued outbound frames per connection. A slow client whose queue fills is disconnected instead of blocking publishers. |

### Redis server

`Saci::Cable::RedisServer` (included in core `require "saci"`) uses a built-in pure-Crystal RESP2 client over plain TCP (`redis://`) with no external shard dependency.

```crystal
Saci::Cable.server = Saci::Cable::RedisServer.new(
  ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379"),
  redis_channel: "saci:cable",
)
```

- Each stream maps to a Redis channel (`<redis_channel>:<stream>`). A process subscribes only to streams that have at least one local subscriber.
- Broadcasts deliver locally first, then pipeline `PUBLISH` commands to Redis. Each server skips its own echo using a random server ID.
- If Redis is unreachable, broadcasts still deliver to local subscribers and log a warning to `STDERR`. The subscriber reconnects with exponential backoff (0.1s up to 5s).
- Call `server.close` on shutdown to close the publisher and subscriber connections.

### Database-backed server (`DbServer` / `SolidCable`)

`Saci::Cable::DbServer` (aliased as `Saci::Cable::SolidCable`, loaded by `require "saci"` via `saci/cable_solid`) stores broadcast envelopes in a SQL table (`saci_cable_messages` by default) and polls for rows inserted by other processes. It works with SQLite, PostgreSQL, and MySQL.

```crystal
db = Saci::Record.connection
Saci::Cable.server = Saci::Cable::DbServer.new(
  db,
  poll_interval: 250.milliseconds,
  retention: 1.day,
)
```

| Option | Default | Description |
|---|---|---|
| `adapter` | Auto-detected via `Saci::Record.adapter_of(db)` (or `:sqlite`) | SQL dialect: `:sqlite`, `:postgres`, or `:mysql`. Pass explicitly if `db` was opened outside `Saci::Record`. |
| `poll_interval` | `250.milliseconds` | Interval between `SELECT` polls for new rows. |
| `retention` | `1.day` | Age after which rows are deleted by periodic cleanup. |
| `table` | `"saci_cable_messages"` | Name of the messages table (created automatically via `ensure_schema!`). |
| `batch_size` | `500` | Maximum rows fetched per poll pass. |
| `cleanup_interval` | `100` | Run `cleanup!` once every N polls (`0` disables automatic cleanup). |
| `start_polling` | `true` | Starts the background poller fiber on initialization. Set `false` to drive `poll` manually. |
| `local_wake` | `true` | Enables same-host loopback UDP wakeups so peer processes poll immediately after an `INSERT`. |
| `wake_key` | `"<adapter>:<table>"` | Namespace used to derive the deterministic UDP wake port. Set distinct keys if multiple apps share a host and table name. |
| `wake_port` | Derived from `wake_key` (24500–26499) | Pins the loopback UDP port explicitly. |
| `**server_options` | `Server.new` defaults | Forwarded to `Server.new` (`max_connections`, `message_buffer_size`). |

Call `server.close` on shutdown to stop the poller and wake receiver; the database handle remains owned by the caller.

### Same-host local wake (`LocalWake`)

`Saci::Cable::LocalWake` (`src/saci/cable_wake.cr`, loaded automatically with `DbServer`) reduces cross-process delivery latency on a single host without Redis or PostgreSQL `LISTEN`/`NOTIFY`.

When `DbServer#broadcast` inserts a row, it sends a small UDP datagram to `127.255.255.255:<port>` (with `SO_REUSEADDR` and `SO_BROADCAST`). Every peer process bound to that port wakes its poller immediately instead of waiting for `poll_interval`. Multiple wakeups collapse into a single poll, and polling remains the fallback if a datagram is dropped or loopback broadcast is blocked.

Local wake only reaches processes on the same host. Across multiple hosts, use `RedisServer` or `PostgresServer` with `listen_notify: true`.

### PostgreSQL `LISTEN`/`NOTIFY` (`PostgresServer`)

`Saci::Cable::PostgresServer` subclasses `DbServer` and adds push-driven delivery using PostgreSQL `LISTEN`/`NOTIFY`. Because Saci does not link the `pg` shard by default, enabling `listen_notify: true` requires explicitly loading both `pg` and `saci/cable_pg`:

```crystal
require "pg"
require "saci"
require "saci/cable_pg"

db = Saci::Record.establish_connection("cable", ENV["CABLE_DATABASE_URL"])
Saci::Cable.server = Saci::Cable::PostgresServer.new(
  db,
  listen_notify: true,
  listen_url: ENV["CABLE_DATABASE_URL"],
)
```

Passing `listen_notify: true` without `require "saci/cable_pg"` raises `NotImplementedError` rather than falling back silently to polling.

| Option | Default | Description |
|---|---|---|
| `listen_notify` | `false` | Enables `LISTEN`/`NOTIFY`. When `false`, behaves like `DbServer` with `adapter: :postgres`. |
| `listen_url` | `ENV["DATABASE_URL"]?` | Direct PostgreSQL connection URL for the dedicated `LISTEN` connection. Required when `listen_notify: true` because `crystal-db` does not expose a handle's URL. Must bypass PgBouncer transaction pooling. |
| `notify_channel` | `"saci_cable"` | PostgreSQL notification channel name. |
| `listen_heartbeat` | `10.seconds` | Self-ping interval on a private channel. After 3 missed heartbeats, the listener closes and reconnects with backoff (0.1s to 5s). |
| `poll_interval` | `5.seconds` when `listen_notify: true`, `250.milliseconds` otherwise | Safety-net poll interval for rows inserted without `NOTIFY` or missed during reconnects. |
| `local_wake` | `false` when `listen_notify: true`, `true` otherwise | Loopback UDP wakeups; disabled by default when `listen_notify` is on. |
| `retention`, `table`, `batch_size`, `cleanup_interval`, `start_polling`, `wake_key`, `wake_port`, `max_connections`, `message_buffer_size` | Same as `DbServer` | Inherited database and server options. |

## Concurrency, backpressure, and error handling

`Saci::Cable` avoids holding one writer fiber and large I/O buffers per idle WebSocket:

- Outbound frames are written by a shared `WriterPool` (`Saci::Cable.writer_pool_size`, default `32`). Connections enqueue frames onto an on-demand `Deque` bounded by `message_buffer_size`; a slow client that overflows the buffer or exceeds `Saci::Cable.write_timeout` (default `10.seconds`) is disconnected.
- Per-frame channel callbacks (`identify`, `subscribed`, `receive`, `unsubscribed`) run on a shared `DetachedPool` (`Saci::Cable.detached_pool_size`, default `64`) so deep call stacks do not stay pinned on long-lived connection fibers.
- Upgraded sockets shrink their read/receive buffers to `Saci::Cable.socket_buffer_size` (default `512` bytes).

Route internal cable errors (identification failures, periodic timer exceptions, writer errors, database/listener errors) to your logger with `Saci::Cable.on_error`:

```crystal
Saci::Cable.on_error do |ex|
  Saci::Log.error(exception: ex) { "Cable error" }
end
```

## Client wire protocol and Turbo Stream broadcasts

### ActionCable JSON wire protocol

`Saci::Cable` speaks the ActionCable JSON frame format, so standard ActionCable JavaScript clients connect without a custom adapter:

- Server to client on connect: `{"type":"welcome"}`
- Client subscribe: `{"command":"subscribe","identifier":"{\"channel\":\"ChatChannel\",\"room\":\"lobby\"}"}`
- Server confirm/reject: `{"type":"confirm_subscription","identifier":"..."}` or `{"type":"reject_subscription","identifier":"..."}`
- Client message: `{"command":"message","identifier":"...","data":"{\"text\":\"hi\"}"}` (`data` may be a JSON string or a JSON object)
- Server broadcast/transmit: `{"identifier":"...","message":{"text":"hi"}}`
- Client unsubscribe: `{"command":"unsubscribe","identifier":"..."}`

Note that the `channel` value inside `identifier` must match the Crystal class name as registered in `r.cable` (for example, `"ChatChannel"` or `"Admin::ChatChannel"`).

### Turbo Stream broadcasts

`Saci::Turbo` (in core) provides helpers that broadcast `<turbo-stream>` HTML fragments over `Saci::Cable`:

- `Saci::Turbo.broadcast_append(stream, target, html, server: Saci::Cable.server)`
- `Saci::Turbo.broadcast_prepend(stream, target, html, server: Saci::Cable.server)`
- `Saci::Turbo.broadcast_replace(stream, target, html, server: Saci::Cable.server)`
- `Saci::Turbo.broadcast_update(stream, target, html, server: Saci::Cable.server)`
- `Saci::Turbo.broadcast_before(stream, target, html, server: Saci::Cable.server)`
- `Saci::Turbo.broadcast_after(stream, target, html, server: Saci::Cable.server)`
- `Saci::Turbo.broadcast_remove(stream, target, server: Saci::Cable.server)`

In views, `Saci::Views.turbo_stream_from("room:lobby", channel: "ChatChannel")` emits `<turbo-cable-stream-source channel="ChatChannel" stream="room:lobby"></turbo-cable-stream-source>`. Because `<template>` content in Turbo Streams is inserted as raw HTML, escape user-supplied strings with `h(...)` or `HTML.escape(...)` before broadcasting. See [Frontend](frontend.md) for Turbo setup details.

## Testing channels

Use `Saci::Cable::TestServer` (aliased as `Saci::Cable::TestAdapter`) to record broadcasts in memory and `Saci::Cable::TestClient` (or `TestSession#cable_client` via `require "saci/cable_testing"`) to exercise real WebSocket subscriptions in specs:

```crystal
require "spec"
require "saci"
require "saci/cable_testing"

describe ChatChannel do
  it "broadcasts messages to subscribers" do
    server = Saci::Cable::TestServer.new
    router = Saci::Router.new.draw { |r| r.cable "/cable", ChatChannel, server: server }

    Saci::TestSession.serve(router) do |app|
      client = app.cable_client
      begin
        id = client.subscribe("ChatChannel", {"room" => "lobby"})
        app.assert_has_stream("room:lobby", server: server)

        client.send_message(id, {text: "hello"})
        frame = client.next_message
        until frame["message"]?
          frame = client.next_message
        end
        frame["message"]["text"].as_s.should eq("hello")
        app.assert_broadcasts("room:lobby", 1, server: server)
      ensure
        client.close
      end
    end
  end
end
```

`Saci::Cable::TestHelpers` (included in `Saci::TestSession`) provides `broadcasts`, `assert_broadcasts`, `assert_no_broadcasts`, `assert_has_stream`, `assert_has_stream_for`, `assert_reject_connection`, `open_connections`, `open_connections_count`, and `assert_no_open_connections`. Reset any global `Cable.identify` or `Cable.on_error` hooks in an `ensure` block with `Saci::Cable.reset_identify_hook!` and `Saci::Cable.reset_error_handler!`. See [Testing](testing.md) for full test suite setup.
