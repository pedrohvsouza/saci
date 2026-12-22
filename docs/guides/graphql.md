# GraphQL

Saci includes a compile-time GraphQL server layer (`Saci::GraphQL`) built for Crystal's static type system. You define object types, input objects, enums, and schemas as Crystal classes with typed resolver blocks; queries are parsed and executed at runtime with support for variables, aliases, fragments, `@skip`/`@include` directives, mutations, introspection, Apollo-style batched requests, and GraphiQL.

`Saci::GraphQL` is part of the core framework (`require "saci"` loads it automatically). You can also require it standalone with `require "saci/graphql"`.

## Defining a schema

A minimal GraphQL API consists of one or more `Saci::GraphQL::ObjectType` subclasses, a root query type, and a `Saci::GraphQL::Schema` subclass:

```crystal
require "saci"

class PostType < Saci::GraphQL::ObjectType
  source Post
  graphql_name "Post"
  description "A published or draft article"

  field :id, Saci::GraphQL::ID, null: false
  field :title, String, null: false
  field :body, String
  field :published, Boolean, null: false
end

class QueryType < Saci::GraphQL::ObjectType
  graphql_name "Query"

  field :posts, [PostType], null: false do |_source, _args, _ctx|
    Post.order(id: :asc).to_a
  end

  field :post, PostType do
    argument :id, Saci::GraphQL::ID, required: true
    resolve do |_source, args, _ctx|
      Post.find?(args["id"].as_s.to_i64)
    end
  end
end

class AppSchema < Saci::GraphQL::Schema
  query QueryType
end
```

You can also define a schema with `Saci::GraphQL::Schema.define`:

```crystal
Saci::GraphQL::Schema.define(AppSchema) do
  query QueryType
  mutation MutationType
end
```

If your schema includes types that are not reachable by traversing fields from `query` or `mutation`, register them explicitly with `types ExtraType, OtherType` inside the schema class.

## Object types and fields

Subclass `Saci::GraphQL::ObjectType` to define GraphQL object types.

- `source Type`: declares the Crystal type backing the GraphQL object. When a field has no resolver block, Saci generates static access code:
  - For `Hash` or `JSON::Any` sources, it reads `source[name.to_s]?`.
  - For `NamedTuple` sources, it reads `source[name]?`.
  - For any other class or struct (including `Saci::Record::Base` models), it calls `source.<field_name>`.
- `graphql_name "Name"`: sets the GraphQL type name exposed in introspection and `__typename`. Without it, the unqualified Crystal class name is used (for example `"PostType"`).
- `description "..."`: attaches a description visible to introspection and GraphiQL.

Forward and cyclic references between object types (such as `UserType` referencing `[PostType]` and `PostType` referencing `UserType`) work regardless of class definition order because type names are resolved lazily through `Saci::GraphQL::Registry`.

### Built-in scalar and type syntax

| GraphQL type | Crystal DSL spellings accepted |
| --- | --- |
| `String` | `String` |
| `Int` | `Int`, `Int8`, `Int16`, `Int32`, `Int64`, `UInt8`, `UInt16`, `UInt32`, `UInt64` |
| `Float` | `Float`, `Float32`, `Float64` |
| `Boolean` | `Boolean`, `Bool` |
| `ID` | `Saci::GraphQL::ID`, `GraphQL::ID`, `ID`, `GraphQLID`, `UUID` |
| `JSON` | `JSON`, `JSON::Any` |
| List | `[PostType]`, `Array(PostType)` |

### `field` options

| Option | Default | Description |
| --- | --- | --- |
| `null` | `true` | Set `null: false` to mark the field non-nullable (`Type!`). |
| `items_nullable` | `true` | Set `items_nullable: false` on a list field to mark list items non-nullable (`[Type!]`). |
| `description` | `nil` | Field description exposed in introspection. |
| `deprecation_reason` | `nil` | Marks the field deprecated in introspection with the given reason string. |
| `resolver` | `nil` | Alternative to a block: pass a `Proc` (`->(args, ctx) { ... }` or `->(source, args, ctx) { ... }`). |

### Field resolvers and arguments

There are three ways to resolve a field:

1. **Direct source lookup** (no block): reads the matching method or key from `source`.
2. **Short resolver block** (with 1 to 3 block parameters `|source, args, ctx|`): computes the value directly. When the `ObjectType` has no `source` declaration (such as `QueryType`), `source` is `nil`.
3. **Definition block** (no block parameters): declares `argument` entries, an optional `description`, and a `resolve do |source, args, ctx|` block.

```crystal
class UserType < Saci::GraphQL::ObjectType
  source User
  graphql_name "User"

  field :id, Saci::GraphQL::ID, null: false
  field :name, String, null: false
  field :posts, [PostType], null: false

  field :postCount, Int, null: false do |user, _args, _ctx|
    user.posts.count
  end

  field :recentPosts, [PostType], null: false do
    description "Most recent posts by this user"
    argument :limit, Int, default: 5, description: "Maximum number of posts"
    resolve do |user, args, _ctx|
      limit = args["limit"].as_i64
      user.posts.order(id: :desc).limit(limit).to_a
    end
  end
end
```

Each `argument` declaration accepts:

| Option | Default | Description |
| --- | --- | --- |
| `required` | `false` | Set `required: true` to make the argument non-null (`Type!`). |
| `default` | `nil` | Default literal value used when the client omits the argument. |
| `description` | `nil` | Argument description exposed in introspection. |

Inside resolvers, `args` is a `Saci::GraphQL::Arguments` (`Hash(String, JSON::Any)`) whose values have already had variables substituted, defaults applied, enums mapped to their internal values, and input objects coerced.

## Enums and input objects

### Enums (`Saci::GraphQL::EnumType`)

Subclass `Saci::GraphQL::EnumType` and list allowed values with `value`. Pass `value:` to map a GraphQL enum symbol to a different internal representation (such as a lowercase database string):

```crystal
class StatusEnum < Saci::GraphQL::EnumType
  graphql_name "Status"
  description "Publication state of a post"

  value "DRAFT", value: "draft", description: "Not yet published"
  value "PUBLISHED", value: "published"
end
```

When a client passes `status: PUBLISHED` as an argument or variable, `args["status"].as_s` receives `"published"`. When an output field returns `"published"`, Saci serializes it as `"PUBLISHED"`.

### Input objects (`Saci::GraphQL::InputObject`)

Subclass `Saci::GraphQL::InputObject` (an alias for `Saci::GraphQL::InputObjectType`) and declare fields with `argument`:

```crystal
class PostFilterInput < Saci::GraphQL::InputObject
  graphql_name "PostFilter"

  argument :published, Boolean
  argument :status, StatusEnum
  argument :titleContains, String
end
```

Use the input object as a field argument type and read its coerced hash from `args`:

```crystal
field :filteredPosts, [PostType], null: false do
  argument :filter, PostFilterInput, required: true
  resolve do |_source, args, _ctx|
    filter = args["filter"].as_h
    query = Post.order(id: :asc)
    if (published = filter["published"]?.try(&.as_bool?)) != nil
      query = query.where(published: published)
    end
    if title = filter["titleContains"]?.try(&.as_s?)
      query = query.where("title LIKE ?", "%#{title}%")
    end
    query.to_a
  end
end
```

Interfaces, unions, custom scalar classes, and GraphQL subscriptions are not implemented in `Saci::GraphQL`. Executing a `subscription` operation returns an execution error.

## Mutations

Define a mutation root `ObjectType` and register it with `mutation MutationType` on your schema. Top-level mutation fields execute serially in document order.

```crystal
class MutationType < Saci::GraphQL::ObjectType
  graphql_name "Mutation"

  field :createPost, PostType, null: false do
    argument :title, String, required: true
    argument :body, String, default: ""
    argument :status, StatusEnum, default: "DRAFT"
    resolve do |_source, args, _ctx|
      status = args["status"].as_s
      Post.create!(
        title: args["title"].as_s,
        body: args["body"].as_s,
        published: status == "published",
        status: status,
      )
    end
  end

  field :deletePost, Boolean, null: false do
    argument :id, Saci::GraphQL::ID, required: true
    resolve do |_source, args, _ctx|
      Post.find(args["id"].as_s.to_i64).destroy
      true
    end
  end
end

class AppSchema < Saci::GraphQL::Schema
  query QueryType
  mutation MutationType
end
```

## Context and authentication

Every resolver receives a `Saci::GraphQL::Context` as its third argument (`ctx`).

| Accessor | Type | Description |
| --- | --- | --- |
| `ctx.schema` | `Saci::GraphQL::Schema` | Active schema instance. |
| `ctx.query` | `String` | Original GraphQL document string. |
| `ctx.operation_name` | `String?` | Selected operation name, if provided. |
| `ctx.variables` | `Saci::GraphQL::Arguments` | Raw variable map supplied to the execution. |
| `ctx.request` | `HTTP::Request?` | Incoming HTTP request when executed via HTTP. |
| `ctx.controller` | `Saci::Controller?` | Controller handling the HTTP request. |
| `ctx.state` / `ctx[key]` | `Hash(String, JSON::Any)` | Arbitrary per-execution state dictionary. |

When mounted with `Saci::GraphQL.mount`, Saci passes `request` and `controller` into the context automatically. You can read headers (such as a Bearer token) or cookies from `ctx.request` and `ctx.controller`:

```crystal
module CurrentUserLookup
  def self.from(ctx : Saci::GraphQL::Context) : User?
    auth = ctx.request.try(&.headers["Authorization"]?)
    return nil unless auth && auth.starts_with?("Bearer ")
    token = auth.lchop("Bearer ").strip
    User.find_by(api_token: token)
  end

  def self.require!(ctx : Saci::GraphQL::Context) : User
    from(ctx) || raise Saci::GraphQL::ExecutionErrorRaised.new("Authentication required")
  end
end
```

If you need your own `ApplicationController` `before_action` hooks (for example session-based authentication or CSRF protection) or custom `ctx.state`, mount a regular controller action that calls `AppSchema.execute` directly instead of `Saci::GraphQL.mount`. See [Authentication](authentication.md) and [Controllers](controllers.md).

## Mounting on a router and GraphiQL

Call `Saci::GraphQL.mount` inside your router configuration:

```crystal
router = Saci::Router.new.draw do |r|
  Saci::GraphQL.mount(
    r,
    path: "/graphql",
    schema: AppSchema,
    graphiql: !Saci.env.production?,
  )
end
```

`Saci::GraphQL.mount` registers:

- `POST /graphql`: accepts:
  - `Content-Type: application/json` with a JSON object `{"query": "...", "variables": {...}, "operationName": "..."}`.
  - `Content-Type: application/json` with a JSON array of operation objects (Apollo-style batched requests), returning a JSON array of results.
  - `Content-Type: application/graphql` with the raw GraphQL document as the request body.
  - Other `Content-Type` values receive `415 Unsupported Media Type`.
- `GET /graphql?query=...&variables=...&operationName=...`: executes queries passed as URL parameters.
- `GET /graphiql` (or `<path>/graphiql` when `path` is not `"/graphql"`): serves an interactive GraphiQL IDE when `graphiql: true` (the default).

HTTP responses include `Content-Type: application/json` and `Cache-Control: no-store`. Syntax/parse errors, missing queries, and invalid JSON return HTTP `400`; executed operations return HTTP `200` with `"data"` and optional `"errors"`.

GraphiQL loads React 18 and GraphiQL assets from `https://unpkg.com`. Disable it in production (`graphiql: false`) or allow those origins in your Content Security Policy during development (see [Security](security.md)).

## Executing queries programmatically and variables

Call `AppSchema.execute` (or `Saci::GraphQL.execute(AppSchema, ...)`) directly from Crystal code, background jobs, or specs:

```crystal
result = AppSchema.execute(
  "query GetPost($id: ID!) { post(id: $id) { id title } }",
  variables: %({"id": "1"}),
  operation_name: "GetPost",
)

result.success? # => true
result.data     # => JSON::Any?
result.errors   # => Array(Saci::GraphQL::ExecutionError)
result.to_json  # => "{\"data\":{\"post\":{\"id\":\"1\",\"title\":\"...\"}}}"
```

`variables:` accepts a `Hash(String, JSON::Any)`, a `JSON::Any`, a JSON `String`, or `nil`.

## Error handling

To return a clean GraphQL error from a resolver, raise `Saci::GraphQL::ExecutionErrorRaised`:

```crystal
field :secretNote, String do |post, _args, ctx|
  user = CurrentUserLookup.require!(ctx)
  unless post.user_id == user.id
    raise Saci::GraphQL::ExecutionErrorRaised.new("Forbidden")
  end
  post.secret_note
end
```

Any other unhandled exception raised in a resolver is also caught and converted into a `Saci::GraphQL::ExecutionError` containing `message`, `locations`, and `path`.

GraphQL null propagation is enforced:

- If a nullable field fails or returns `nil`, that field is serialized as `null` and sibling fields continue to resolve.
- If a non-nullable field (`null: false`) fails or returns `nil`, `null` propagates up to the nearest nullable ancestor field (or sets `"data": null`).

## Introspection and query safety

`Saci::GraphQL` implements `__typename`, `__schema`, and `__type`, including the full GraphiQL introspection query. You can also run introspection from Crystal:

```crystal
introspection = Saci::GraphQL.introspect(AppSchema)
```

`Saci::GraphQL` does not enforce built-in query depth or complexity limits, and introspection is enabled by default on mounted endpoints. For public endpoints, combine rate limiting (see [Security](security.md)) with pagination limits (`limit` arguments capped in your resolvers).

## Avoiding N+1 queries

Because nested GraphQL fields execute per parent object, reading an association such as `user.posts` or `post.author` inside a child resolver can trigger one SQL query per parent row. `Saci::GraphQL` does not include a built-in DataLoader; prevent N+1 queries by eager-loading associations in root resolvers with `includes`:

```crystal
field :users, [UserType], null: false do |_source, _args, _ctx|
  User.includes(:posts).order(id: :asc).to_a
end
```

You can also enable Saci's N+1 detector in development and test environments to catch unpreloaded associations in GraphQL resolvers. See [Detecting N+1 queries](n-plus-one.md) and [Associations](associations.md).

## Testing GraphQL queries

You can test schemas directly with `AppSchema.execute` or end-to-end over HTTP with `Saci::TestSession.serve`:

```crystal
require "spec"

describe AppSchema do
  it "resolves posts with variables" do
    post = Post.create!(title: "Hello", body: "World", published: true)

    result = AppSchema.execute(
      "query($id: ID!) { post(id: $id) { id title } }",
      variables: JSON.parse(%({"id": "#{post.id}"})),
    )

    result.errors.should be_empty
    data = JSON.parse(result.to_json)["data"]
    data["post"]["title"].should eq("Hello")
  end

  it "serves POST /graphql over HTTP" do
    Saci::GraphQL.reset_mounts!
    router = Saci::Router.new.draw do |r|
      Saci::GraphQL.mount(r, path: "/graphql", schema: AppSchema)
    end

    Saci::TestSession.serve(router) do |app|
      response = app.post(
        "/graphql",
        HTTP::Headers{"Content-Type" => "application/json"},
        %({"query":"{ posts { id title } }"}),
      )
      response.status_code.should eq(200)
      JSON.parse(response.body)["data"]["posts"].as_a.size.should eq(1)
    end
  end
end
```

See [Testing](testing.md) for database setup and transactional test helpers.
