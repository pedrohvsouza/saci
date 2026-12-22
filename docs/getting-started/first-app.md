# Your first app

This tutorial builds a small blog: a `Post` model stored in SQLite,
pages to list, create, edit and delete posts, validations, and specs.
It takes about fifteen minutes and introduces the pieces you use in
every Saci app: the CLI, models and migrations, controllers, routes,
ECR views and the test kit.

You need Crystal and the `saci` CLI installed. See
[Installation](installation.md).

## Create the app

```sh
saci new blog
cd blog
```

`saci new` writes the project, runs `shards install` and initializes a
Git repository. The app uses SQLite by default; pass `--db=postgres` or
`--db=mysql` to start with another database (see
[Databases](../guides/databases.md)).

Start the development server:

```sh
saci serve --watch
```

The first build takes a little while. When it finishes, the server
prints a boot summary and the address it listens on:

```text
Saci listening on:
  Local:   http://localhost:3000/
```

Open it and you see the generated home page. With `--watch`, Saci
rebuilds and restarts the app every time you save a file under `src/`,
`config/` or `db/`. If port 3000 is taken, the next free port is used.
Leave the server running in its own terminal.

[Project structure](project-structure.md) describes every generated
file. For now, the ones that matter are:

| Path | Contents |
|---|---|
| `src/blog.cr` | The entrypoint: requires, database connection, routes, and the call that starts the server. |
| `src/models/` | Models. `ApplicationRecord` is their base class. |
| `src/controllers/` | Controllers. `ApplicationController` is their base class. |
| `src/views/` | ECR templates, one directory per controller, plus layouts. |
| `db/migrate/` | Migrations. |
| `spec/` | Specs, run with `saci test`. |

## Generate the model

A model maps a database table to a Crystal class. Generate one with its
columns:

```sh
saci generate model Post title:string body:text published:boolean
```

This creates three files:

- `src/models/post.cr`, the model;
- `db/migrate/<timestamp>_create_posts.cr`, the migration that creates
  the table;
- `spec/models/post_spec.cr`, a spec for the model.

The migration describes the table:

```crystal
class CreatePosts < Record::Migration
  def change
    create_table :posts do |t|
      t.string :title
      t.text :body
      t.boolean :published
      t.timestamps
    end
  end
end
```

Run it:

```sh
saci db:migrate
```

The model declares the same columns with Crystal types:

```crystal
class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column body : String
  column published : Bool
  timestamps
end
```

Columns are declared explicitly because Crystal is compiled: the
compiler needs to know each attribute's type. Every attribute is
nilable, since a new record has no values yet. `timestamps` adds
`created_at` and `updated_at`, which Saci fills in on save.

## Try the model

`saci runner` runs Crystal code with your models loaded and the database
connected, without starting the server:

```sh
saci runner -e 'Post.create!(title: "Hello, Saci", body: "My first post.", published: true)'
saci runner -e 'puts Post.count'
```

Crystal has no interpreter, so the runner compiles a small program each
time; the first run takes a few seconds and later ones reuse the
compiler cache. `saci console` gives you an interactive prompt that
works the same way.

## Add validations and a scope

Edit `src/models/post.cr`:

```crystal
class Post < ApplicationRecord
  column id : Int64, primary: true
  column title : String
  column body : String
  column published : Bool
  timestamps

  validates :title, presence: true, length: {maximum: 120}
  validates :body, presence: true

  scope :published, -> { where(published: true).order(created_at: :desc) }
end
```

`save` now returns `false` and fills `errors` when the title or body is
missing; `create!` and `save!` raise `Record::RecordInvalid` instead.
The scope defines `Post.published`, a query you can chain with other
query methods. See [Validations](../guides/validations.md) and
[Queries](../guides/queries.md).

## Generate the controller and views

```sh
saci generate scaffold_controller Post title:string body:text published:boolean
```

This writes `src/controllers/posts_controller.cr`, four templates in
`src/views/posts/` (`index`, `show`, `new` and `edit`), a request spec,
and adds a route to the router in `src/blog.cr`:

```crystal
router = Router.new.draw do |r|
  r.get "/up", HealthController, :show
  r.root HomeController, :index
  r.resources "posts", PostsController
end
```

`resources` maps the seven conventional actions to URLs. List them with
`saci routes`:

```text
GET    /posts          PostsController#index
GET    /posts/new      PostsController#new
GET    /posts/:id      PostsController#show
POST   /posts          PostsController#create
PUT    /posts/:id      PostsController#update
PATCH  /posts/:id      PostsController#update
DELETE /posts/:id      PostsController#destroy
GET    /posts/:id/edit PostsController#edit
```

Open <http://localhost:3000/posts>. You can create, edit and delete
posts, and the form shows validation errors.

## How the controller works

Each public method of a controller is an action. Here are `index` and
`create` from the generated controller:

```crystal
class PostsController < ApplicationController
  assigns posts: [] of Post, post: Post.new

  def index
    @posts = Post.all.to_a
    render_template :index
  end

  def create
    @post = Post.new
    @post.title = params["title"]? if params.has_key?("title")
    @post.body = params["body"]? if params.has_key?("body")
    @post.published = params["published"]? == "true" if params.has_key?("published")
    if @post.save
      redirect_to "/posts/#{@post.id}"
    else
      render_template :new, status: 422
    end
  end
end
```

- `assigns` declares the instance variables the views read, with their
  types and default values. Templates are compiled into the controller,
  so the compiler checks every variable they use.
- `params` holds route, query string and form parameters as strings.
  `params["title"]?` returns `nil` when the parameter is missing.
- `render_template :index` renders `src/views/posts/index.ecr` inside
  the application layout.
- `redirect_to` answers with a redirect; `render_template :new,
  status: 422` re-renders the form with the errors.

Change `index` to show published posts only:

```crystal
def index
  @posts = Post.published.to_a
  render_template :index
end
```

See [Controllers](../guides/controllers.md) for filters, strong
parameters, JSON responses and error handling.

## How the views work

Views are ECR templates. `<% %>` runs Crystal code and `<%= %>` writes
its result:

```erb
<% @posts.each do |record| %>
  <tr>
    <td><%= h(record.title.to_s) %></td>
    <td><a href="/posts/<%= record.id %>">Show</a></td>
  </tr>
<% end %>
```

Unlike Rails, `<%= %>` does not escape HTML. Wrap values that come from
users in `h(...)`, as the generated templates do. Form builders such as
`form_with` escape the values they render. See
[Views](../guides/views.md).

## CSRF protection

Forms that change data are protected against cross-site request forgery
from the start: the generated `ApplicationController` calls
`protect_from_forgery`.

```crystal
class ApplicationController < Saci::Controller
  protect_from_forgery
end
```

`form_with` includes the token in every form it renders, so the generated
pages work without changes. `config/environments/test.cr` turns the check
off with `Saci::CSRF.allow_forgery_protection = false`, so specs can post
directly. See [Security](../guides/security.md).

## Run the specs

```sh
saci test
```

`saci test` compiles the suite once, runs it against the test database
(`db/blog_test.db`) and reuses the binary until a file changes. Add a
spec for the new validation and scope to `spec/models/post_spec.cr`:

```crystal
describe "Post validations" do
  before_each { Record.clean_database! }

  it "requires a title" do
    post = Post.new(body: "Some text")
    post.valid?.should be_false
    post.errors["title"].should_not be_empty
  end

  it "lists only published posts" do
    Post.create!(title: "Draft", body: "...", published: false)
    Post.create!(title: "Live", body: "...", published: true)
    Post.published.pluck(:title).should eq(["Live"])
  end
end
```

Request specs start the app on a random port and send real HTTP
requests:

```crystal
describe "PostsController" do
  before_each { Record.clean_database! }

  router = Router.new.draw do |r|
    r.resources "posts", PostsController
  end

  it "lists posts" do
    Post.create!(title: "Hello", body: "...", published: true)
    TestSession.serve(router) do |app|
      response = app.get("/posts")
      response.status_code.should eq(200)
      response.body.should contain("Hello")
    end
  end

  it "creates a post" do
    TestSession.serve(router) do |app|
      response = app.post("/posts", form: {"title" => "New", "body" => "..."})
      response.status_code.should eq(302)
      Post.count.should eq(1)
    end
  end
end
```

Run one file or one example by line:

```sh
saci test spec/models/post_spec.cr
saci test spec/models/post_spec.cr:12
```

See [Testing](../guides/testing.md) for fixtures, factories and system
tests.

## Where to go next

- [Project structure](project-structure.md): what each generated file
  does.
- [Routing](../guides/routing.md), [Controllers](../guides/controllers.md)
  and [Views](../guides/views.md): the request cycle in depth.
- [Models](../guides/models.md), [Associations](../guides/associations.md)
  and [Migrations](../guides/migrations.md): the data layer.
- [Deployment](../guides/deployment.md): building a Docker image and
  deploying with Kamal.
