require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/audit"
require "../src/saci/testing"
require "./support/spec_tmp"

{% if env("PG_URL") %}
  require "pg"
{% end %}

{% if env("MYSQL_URL") %}
  require "mysql"
{% end %}

record TypesMoney, cents : Int64 do
  def to_s(io : IO) : Nil
    io << cents
  end
end

class TypesMoneyType < Saci::Record::Type(TypesMoney)
  def db_type(adapter : Saci::Record::Adapter) : String
    adapter == :postgres ? "BIGINT" : "INTEGER"
  end

  def to_db(value : TypesMoney, adapter : Saci::Record::Adapter) : Saci::Record::Value
    value.cents
  end

  def from_db(raw : Saci::Record::Value) : TypesMoney?
    Saci::Record.to_i64(raw).try { |cents| TypesMoney.new(cents) }
  end

  def as_json(value : TypesMoney) : JSON::Any
    JSON::Any.new(value.cents)
  end
end

Saci::Record.register_type(TypesMoney, TypesMoneyType.new, migration_type: :money_cents)

record TypesUnregistered, x : Int32

class TypesUnregisteredType < Saci::Record::Type(TypesUnregistered)
  def db_type(adapter : Saci::Record::Adapter) : String
    "INTEGER"
  end

  def to_db(value : TypesUnregistered, adapter : Saci::Record::Adapter) : Saci::Record::Value
    value.x.to_i64
  end

  def from_db(raw : Saci::Record::Value) : TypesUnregistered?
    Saci::Record.to_i64(raw).try { |x| TypesUnregistered.new(x.to_i32) }
  end
end

abstract class TypesShape
  abstract def sides : Int32

  def ==(other : TypesShape) : Bool
    sides == other.sides
  end

  def to_s(io : IO) : Nil
    io << sides
  end
end

class TypesTriangle < TypesShape
  def sides : Int32
    3
  end
end

class TypesSquare < TypesShape
  def sides : Int32
    4
  end
end

class TypesPentagon < TypesShape
  def sides : Int32
    5
  end
end

class TypesShapeType < Saci::Record::Type(TypesShape)
  def db_type(adapter : Saci::Record::Adapter) : String
    "INTEGER"
  end

  def to_db(value : TypesShape, adapter : Saci::Record::Adapter) : Saci::Record::Value
    value.sides
  end

  def from_db(raw : Saci::Record::Value) : TypesShape?
    case Saci::Record.to_i64(raw)
    when 3 then TypesTriangle.new
    when 4 then TypesSquare.new
    when 5 then TypesPentagon.new
    end
  end
end

class TypesSquareType < Saci::Record::Type(TypesSquare)
  def db_type(adapter : Saci::Record::Adapter) : String
    "INTEGER"
  end

  def to_db(value : TypesSquare, adapter : Saci::Record::Adapter) : Saci::Record::Value
    4
  end

  def from_db(raw : Saci::Record::Value) : TypesSquare?
    Saci::Record.to_i64(raw) == 4 ? TypesSquare.new : nil
  end
end

Saci::Record.register_type(TypesShape, TypesShapeType.new)
Saci::Record.register_type(TypesSquare, TypesSquareType.new)

class TypesDrawing < Saci::Record::Base
  table "types_drawings"
  column id : Int64, primary: true
  column shape : TypesShape
  column square : TypesSquare
  column pentagon : TypesPentagon
end

class TypesCreate < Saci::Record::Migration
  def change
    create_table :types_authors, id: :uuid do |t|
      t.string :name
      t.timestamps
    end
    create_table :types_posts, id: :uuid do |t|
      t.references :types_author, type: :uuid
      t.string :title
    end
    create_table :types_samples do |t|
      t.uuid :token
      t.smallint :rank
      t.real :ratio
      t.integer_array :small_ids
      t.bigint_array :big_ids
      t.float_array :scores
      t.hstore :meta
      t.column :price, :money_cents
    end
  end
end

class TypesAuthor < Saci::Record::Base
  table "types_authors"
  column id : UUID, primary: true
  column name : String
  timestamps

  has_many :types_posts, class_name: TypesPost, foreign_key: :types_author_id
end

class TypesPost < Saci::Record::Base
  table "types_posts"
  column id : UUID, primary: true
  column types_author_id : UUID
  column title : String

  belongs_to :types_author, class_name: TypesAuthor
end

class TypesSample < Saci::Record::Base
  table "types_samples"
  column id : Int64, primary: true
  column token : UUID
  column rank : Int16
  column ratio : Float32
  column small_ids : Array(Int32)
  column big_ids : Array(Int64)
  column scores : Array(Float64)
  column meta : Hash(String, String)
  column price : TypesMoney
end

class TypesBroken < Saci::Record::Base
  table "types_samples"
  column id : Int64, primary: true
  column thing : TypesUnregistered
end

class TypesLedger < Saci::Record::Base
  table "types_ledgers"
  column id : Int64, primary: true
  column name : String
  column price : TypesMoney
end

class TypesLedgerSerializer < Saci::Serializer(TypesLedger)
  attributes :id, :name, :price
end

factory :types_ledger, TypesLedger do
  name "factory"
  price TypesMoney.new(77)
end

class TypesLedgerCreate < Saci::Record::Migration
  def change
    create_table :types_ledgers do |t|
      t.string :name
      t.column :price, :money_cents
    end
  end
end

class TypesAuditedLedger < Saci::Record::Base
  table "types_ledgers"
  column id : Int64, primary: true
  column name : String
  column price : TypesMoney

  audited
end

class TypesCart < Saci::Record::Base
  table "types_carts"
  column id : Int64, primary: true
  column name : String

  has_many :types_cart_items, class_name: TypesCartItem, foreign_key: :types_cart_id
  accepts_nested_attributes_for :types_cart_items, allow_destroy: true
end

class TypesCartItem < Saci::Record::Base
  table "types_cart_items"
  column id : Int64, primary: true
  column types_cart_id : Int64
  column label : String
  column price : TypesMoney

  belongs_to :types_cart, class_name: TypesCart, foreign_key: :types_cart_id
end

class TypesCartCreate < Saci::Record::Migration
  def change
    create_table :types_carts do |t|
      t.string :name
    end
    create_table :types_cart_items do |t|
      t.bigint :types_cart_id
      t.string :label
      t.column :price, :money_cents
    end
  end
end

TYPES_DB_PATH = "#{SPEC_TMP}/saci_record_types_test.db"

def types_db : DB::Database
  Saci::Record::Base.connection.as(DB::Database)
end

def types_ledger_round_trip
  empty = TypesLedger.new
  TypesLedgerSerializer.new(empty).as_json["price"].raw.should be_nil
  JSON.parse(TypesLedgerSerializer.new(empty).to_json)["price"].raw.should be_nil
  JSON.parse(empty.to_json)["price"].raw.should be_nil

  ledger = TypesLedger.create!(name: "one", price: TypesMoney.new(1200))
  loaded = TypesLedger.find(ledger.id)
  loaded.price.should eq(TypesMoney.new(1200))
  loaded.changed?.should be_false
  loaded.price_was.should eq(TypesMoney.new(1200))
  TypesLedger.where(price: TypesMoney.new(1200)).count.should eq(1)
  TypesLedger.where(price: TypesMoney.new(1)).count.should eq(0)
  TypesLedger.where(price: [TypesMoney.new(1), TypesMoney.new(1200)]).count.should eq(1)

  loaded.price = TypesMoney.new(2500)
  loaded.price_changed?.should be_true
  loaded.price_was.should eq(TypesMoney.new(1200))
  loaded.price_change.should eq([1200_i64, 2500_i64] of Saci::Record::Value)
  loaded.changes["price"].should eq([1200_i64, 2500_i64] of Saci::Record::Value)
  loaded.save!
  loaded.saved_change_to_price?.should be_true
  loaded.price_previously_was.should eq(TypesMoney.new(1200))
  loaded.saved_changes["price"].should eq([1200_i64, 2500_i64] of Saci::Record::Value)
  loaded.price = TypesMoney.new(2500)
  loaded.price_changed?.should be_false

  found = TypesLedger.find(ledger.id)
  JSON.parse(found.to_json)["price"].as_i64.should eq(2500_i64)
  found.as_json["price"].should eq(JSON::Any.new(2500_i64))
  found.as_json(only: ["price"])["price"].should eq(JSON::Any.new(2500_i64))
  JSON.parse(TypesLedgerSerializer.new(found).to_json)["price"].as_i64.should eq(2500_i64)

  TypesLedger.insert_all([{name: "bulk", price: TypesMoney.new(42)}])
  TypesLedger.where(price: TypesMoney.new(42)).count.should eq(1)
  bulk = TypesLedger.find_by!(name: "bulk")
  TypesLedger.upsert_all([{id: bulk.id, name: "bulk", price: TypesMoney.new(43)}])
  TypesLedger.find(bulk.id).price.should eq(TypesMoney.new(43))
  TypesLedger.upsert(name: "up", price: TypesMoney.new(44))
  TypesLedger.find_by!(name: "up").price.should eq(TypesMoney.new(44))
  TypesLedger.copy_from([{name: "copied", price: TypesMoney.new(55)}])
  TypesLedger.find_by!(name: "copied").price.should eq(TypesMoney.new(55))
  copied = TypesLedger.find_by!(name: "copied")
  copied.update_columns(price: TypesMoney.new(56)).should be_true
  TypesLedger.find(copied.id).price.should eq(TypesMoney.new(56))
end

def types_sample_round_trip
  token = UUID.v4
  s = TypesSample.create!(token: token, rank: 7_i16, ratio: 1.5_f32, small_ids: [1, 2, 3],
    big_ids: [9_000_000_000_i64], scores: [0.5, 2.25], meta: {"a" => "1", "quote\"d" => "x=>y"},
    price: TypesMoney.new(1999))
  got = TypesSample.find(s.id)
  got.token.should eq(token)
  got.rank.should eq(7_i16)
  got.ratio.should eq(1.5_f32)
  got.small_ids.should eq([1, 2, 3])
  got.big_ids.should eq([9_000_000_000_i64])
  got.scores.should eq([0.5, 2.25])
  got.meta.should eq({"a" => "1", "quote\"d" => "x=>y"})
  got.price.should eq(TypesMoney.new(1999))
  got.changed?.should be_false

  TypesSample.where(token: token).count.should eq(1)
  TypesSample.where(token: token.to_s.upcase).count.should eq(1)
  TypesSample.where(price: TypesMoney.new(1999)).count.should eq(1)
  TypesSample.where(price: TypesMoney.new(1)).count.should eq(0)
  TypesSample.where(price: [TypesMoney.new(1), TypesMoney.new(1999)]).count.should eq(1)
  TypesSample.find_by(rank: 7_i16).try(&.id).should eq(s.id)

  got.price = TypesMoney.new(2500)
  got.price_changed?.should be_true
  got.price_was.should eq(TypesMoney.new(1999))
  got.save!
  got.saved_change_to_price?.should be_true
  got.price_previously_was.should eq(TypesMoney.new(1999))
  TypesSample.find(s.id).price.should eq(TypesMoney.new(2500))

  got.price = TypesMoney.new(2500)
  got.price_changed?.should be_false

  empty = TypesSample.create!(small_ids: [] of Int32, meta: {} of String => String)
  TypesSample.find(empty.id).small_ids.should eq([] of Int32)
  TypesSample.find(empty.id).meta.should eq({} of String => String)
  TypesSample.find(empty.id).price.should be_nil
end

def types_uuid_end_to_end
  author = TypesAuthor.create!(name: "Ana")
  author.id.should be_a(UUID)
  id = author.id.not_nil!

  TypesAuthor.find(id).name.should eq("Ana")
  TypesAuthor.find(id.to_s).name.should eq("Ana")
  TypesAuthor.find(id.to_s.upcase).name.should eq("Ana")
  TypesAuthor.find?("not-a-uuid").should be_nil
  expect_raises(Saci::Record::RecordNotFound) { TypesAuthor.find(UUID.v4) }
  TypesAuthor.where(id: id).count.should eq(1)
  TypesAuthor.where(id: [id, UUID.v4]).count.should eq(1)
  TypesAuthor.all.not(id: id).count.should eq(TypesAuthor.count - 1)

  explicit = UUID.v4
  TypesAuthor.create!(id: explicit, name: "Bia").id.should eq(explicit)
  from_string = TypesAuthor.create!(id: "6F9619FF-8B86-D011-B42D-00CF4FC964FF", name: "Cid")
  from_string.id.should eq(UUID.new("6f9619ff-8b86-d011-b42d-00cf4fc964ff"))
  TypesAuthor.find("6f9619ff-8b86-d011-b42d-00cf4fc964ff").name.should eq("Cid")

  post = TypesPost.new(title: "Hello")
  post.types_author = author
  post.save!
  post.types_author_id.should eq(id)
  TypesPost.find(post.id).types_author.try(&.name).should eq("Ana")
  TypesAuthor.find(id).types_posts.map(&.title).should eq(["Hello"])
  TypesPost.includes(:types_author).to_a.first.types_author.try(&.id).should eq(id)
  TypesAuthor.includes(:types_posts).where(id: id).to_a.first.types_posts.size.should eq(1)
  TypesPost.where(types_author_id: id.to_s).count.should eq(1)

  json = JSON.parse(author.to_json)
  json["id"].as_s.should eq(id.to_s)
  author.as_json(only: ["id"])["id"].should eq(JSON::Any.new(id.to_s))

  a = TypesAuthor.find(id)
  a.name = "Ana Maria"
  a.changed.should eq(["name"])
  a.id = UUID.v4
  a.id_changed?.should be_true
  a.id_was.should eq(id)
  a.id_change.should eq([id, a.id] of Saci::Record::Value)

  ids = [UUID.v4, UUID.v4]
  TypesAuthor.insert_all([{id: ids[0], name: "X"}, {id: ids[1].to_s, name: "Y"}]).should eq(2)
  TypesAuthor.find(ids[1]).name.should eq("Y")
  TypesAuthor.insert_all([{name: "Generated"}])
  TypesAuthor.find_by(name: "Generated").try(&.id).should be_a(UUID)
  returned = TypesAuthor.upsert_all([{id: ids[0], name: "X2"}], returning: [:id, :name])
  returned = returned.as(Array(Hash(String, Saci::Record::Value)))
  Saci::Record.to_uuid(returned.first["id"]).should eq(ids[0])
  TypesAuthor.find(ids[0]).name.should eq("X2")

  TypesSample.insert_all([{price: TypesMoney.new(42), token: UUID.v4}])
  TypesSample.where(price: TypesMoney.new(42)).count.should eq(1)
end

describe "model column types" do
  before_all do
    FileUtils.mkdir_p(File.dirname(TYPES_DB_PATH))
    File.delete(TYPES_DB_PATH) if File.exists?(TYPES_DB_PATH)
    Saci::Record::Base.connection = DB.open("sqlite3://#{TYPES_DB_PATH}")
    Saci::Record::Migrator.migrate(types_db, [TypesCreate, TypesLedgerCreate, TypesCartCreate] of Saci::Record::Migration.class)
  end

  after_all do
    types_db.close
  end

  before_each do
    Saci::Record.clean_database!
  end

  it "stores UUIDs as canonical text on SQLite" do
    types_db.scalar("SELECT type FROM pragma_table_info('types_authors') WHERE name = 'id'").should eq("TEXT")
    a = TypesAuthor.create!(name: "Text")
    types_db.scalar(%(SELECT "id" FROM "types_authors" WHERE "name" = 'Text')).should eq(a.id.to_s)
  end

  it "round-trips UUID primary and foreign keys end to end" do
    types_uuid_end_to_end
  end

  it "round-trips Int16, Float32, numeric arrays, string hashes and custom types" do
    types_sample_round_trip
  end

  it "round-trips a registered custom type with dirty tracking, JSON and bulk writes" do
    types_ledger_round_trip
    ledger = Saci::Testing::Factory.create(:types_ledger).as(TypesLedger)
    ledger.name.should eq("factory")
    ledger.price.should eq(TypesMoney.new(77))
    overridden = Saci::Testing::Factory.create(:types_ledger, price: TypesMoney.new(88)).as(TypesLedger)
    overridden.price.should eq(TypesMoney.new(88))
  end

  it "audits and restores a registered custom type" do
    Saci::Audit.ensure_schema!
    ledger = TypesAuditedLedger.create!(name: "audited", price: TypesMoney.new(100))
    created = ledger.latest_audit.not_nil!
    created.after_changes["price"].as_i64.should eq(100_i64)
    ledger.update!(price: TypesMoney.new(200))
    updated = ledger.latest_audit.not_nil!
    updated.before_changes["price"].as_i64.should eq(100_i64)
    updated.after_changes["price"].as_i64.should eq(200_i64)
    ledger.restore_from!(updated).should be_true
    ledger.reload.price.should eq(TypesMoney.new(100))
  end

  it "assigns registered custom types through nested attributes" do
    cart = TypesCart.create!(name: "cart", types_cart_items_attributes: [
      {label: "one", price: TypesMoney.new(10)},
      {"label" => "two", "price" => "25"},
    ])
    items = TypesCartItem.where(types_cart_id: cart.id).order(:id).to_a
    items.map(&.price).should eq([TypesMoney.new(10), TypesMoney.new(25)])
    items.first.price_was.should eq(TypesMoney.new(10))
    cart.types_cart_items_attributes = [{"id" => items.first.id.to_s, "label" => "one", "price" => "30"}]
    cart.save.should be_true
    TypesCartItem.find(items.first.id).price.should eq(TypesMoney.new(30))
  end

  it "stores arrays and hashes as JSON text on SQLite" do
    s = TypesSample.create!(small_ids: [4, 5], meta: {"k" => "v"})
    types_db.scalar(%(SELECT "small_ids" FROM "types_samples" WHERE "id" = #{s.id})).should eq("[4,5]")
    types_db.scalar(%(SELECT "meta" FROM "types_samples" WHERE "id" = #{s.id})).should eq(%({"k":"v"}))
  end

  it "serializes the new types to JSON" do
    s = TypesSample.create!(token: UUID.new("6f9619ff-8b86-d011-b42d-00cf4fc964ff"), rank: 3_i16,
      small_ids: [1], scores: [0.5], meta: {"a" => "b"}, price: TypesMoney.new(10))
    json = JSON.parse(TypesSample.find(s.id).to_json)
    json["token"].should eq(JSON::Any.new("6f9619ff-8b86-d011-b42d-00cf4fc964ff"))
    json["rank"].should eq(JSON::Any.new(3_i64))
    json["small_ids"].should eq(JSON.parse("[1]"))
    json["scores"].should eq(JSON.parse("[0.5]"))
    json["meta"].should eq(JSON.parse(%({"a":"b"})))
    json["price"].should eq(JSON::Any.new(10_i64))
    TypesSample.find(s.id).as_json["price"].should eq(JSON::Any.new(10_i64))
  end

  it "serves registered types and built-in coercion without blocking fibers" do
    Saci::Record.types_registered?.should be_true
    Saci::Record.registered_type?("String").should be_nil
    TypesSample.__saci_coerce_typed("Int64", 7_i64).should eq(7_i64)
    TypesSample.__saci_coerce_typed("UUID", "garbage", keep_invalid: true).should eq("garbage")
    TypesSample.__saci_coerce_typed("UUID", "6F9619FF-8B86-D011-B42D-00CF4FC964FF").should eq(UUID.new("6f9619ff-8b86-d011-b42d-00cf4fc964ff"))
    coerced = TypesSample.__saci_coerce_typed("TypesMoney", 42)
    coerced.should eq(42_i64)

    done = Channel(Exception?).new(8)
    8.times do
      spawn do
        begin
          200.times do
            Saci::Record.registered_type?(TypesMoney.name).should_not be_nil
            Saci::Record.registered_migration_type?(:money_cents).should_not be_nil
            TypesSample.__saci_coerce_typed("TypesMoney", 5).should eq(5_i64)
          end
          done.send(nil)
        rescue ex
          done.send(ex)
        end
      end
    end
    8.times do
      if ex = done.receive
        raise ex
      end
    end
  end

  it "casts form strings into the declared types" do
    s = TypesSample.new
    s.__saci_set_attr("rank", "12")
    s.__saci_set_attr("token", "6f9619ff-8b86-d011-b42d-00cf4fc964ff")
    s.__saci_set_attr("price", "300")
    s.__saci_set_attr("small_ids", "[1, 2]")
    s.rank.should eq(12_i16)
    s.token.should eq(UUID.new("6f9619ff-8b86-d011-b42d-00cf4fc964ff"))
    s.price.should eq(TypesMoney.new(300))
    s.small_ids.should eq([1, 2])
    s.token = "garbage"
    s.token.should be_nil
  end

  it "renders registered migration types and new logical types" do
    Saci::Record.db_type(:money_cents, :sqlite).should eq("INTEGER")
    Saci::Record.db_type(:money_cents, :postgres).should eq("BIGINT")
    Saci::Record.db_type(:smallint, :postgres).should eq("SMALLINT")
    Saci::Record.db_type(:smallint, :sqlite).should eq("INTEGER")
    Saci::Record.db_type(:real, :postgres).should eq("REAL")
    Saci::Record.db_type(:real, :mysql).should eq("FLOAT")
    Saci::Record.db_type(:integer_array, :postgres).should eq("INTEGER[]")
    Saci::Record.db_type(:bigint_array, :postgres).should eq("BIGINT[]")
    Saci::Record.db_type(:float_array, :postgres).should eq("DOUBLE PRECISION[]")
    Saci::Record.db_type(:float_array, :sqlite).should eq("TEXT")
    expect_raises(ArgumentError, /built-in/) do
      Saci::Record.register_type(TypesMoney, TypesMoneyType.new, migration_type: :uuid)
    end
  end

  it "accepts types registered on an abstract base class and on its subclasses" do
    drawing = TypesDrawing.new
    drawing.shape = TypesTriangle.new
    drawing.shape_changed?.should be_true
    drawing.shape = TypesSquare.new
    drawing.shape_was.should be_nil
    drawing.__saci_get_attr("shape").should eq(4)
    drawing.__saci_set_attr("shape", "3")
    drawing.shape.should be_a(TypesTriangle)
    drawing.square = TypesSquare.new
    drawing.__saci_set_attr("square", "4")
    drawing.square.should be_a(TypesSquare)
    JSON.parse(drawing.to_json)["square"].as_s.should eq("4")

    drawing.pentagon = TypesPentagon.new
    drawing.__saci_get_attr("pentagon").should eq(5)
    drawing.__saci_set_attr("pentagon", "5")
    drawing.pentagon.should be_a(TypesPentagon)
    JSON.parse(drawing.to_json)["pentagon"].as_s.should eq("5")

    assigned = TypesDrawing.new(shape: TypesTriangle.new, pentagon: TypesPentagon.new)
    assigned.shape.should be_a(TypesTriangle)
    assigned.pentagon.should be_a(TypesPentagon)
    JSON.parse(assigned.to_json)["shape"].as_s.should eq("3")
    JSON.parse(assigned.to_json)["pentagon"].as_s.should eq("5")
  end

  it "fails to compile a column whose type has no converter" do
    root = File.expand_path("..", __DIR__)
    dir = File.join(root, "tmp", "types_compile_#{Random::Secure.hex(4)}")
    Dir.mkdir_p(dir)
    begin
      source = File.join(dir, "bad.cr")
      File.write(source, <<-CR)
        require "../../src/saci"

        record Widget, size : Int32

        class Gadget < Saci::Record::Base
          column id : Int64, primary: true
          column widget : Widget
        end
        CR
      output = IO::Memory.new
      status = Process.run("crystal", ["build", "--no-codegen", source], output: output, error: output, chdir: root)
      status.success?.should be_false
      output.to_s.should contain("Saci::Record.column widget in Gadget: Widget is not a built-in column type")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "raises a clear error for a converter that was never registered" do
    expect_raises(ArgumentError, /No column type registered for TypesUnregistered/) do
      TypesBroken.new
    end
  end

  it "loads fixtures into UUID tables with stable label ids" do
    dir = File.join(Dir.tempdir, "saci_types_fixtures_#{Random::Secure.hex(4)}")
    Dir.mkdir_p(dir)
    begin
      File.write(File.join(dir, "types_authors.yml"), <<-YAML)
        ana:
          name: Ana
        fixed:
          id: 0f8fad5b-d9cb-469f-a165-70867728950e
          name: Fixed
        YAML
      File.write(File.join(dir, "types_posts.yml"), <<-YAML)
        hello:
          title: Hello
          types_author_id: types_authors.ana
        pinned:
          title: Pinned
          types_author_id: 0f8fad5b-d9cb-469f-a165-70867728950e
        YAML
      File.write(File.join(dir, "types_samples.yml"), <<-YAML)
        one:
          small_ids: [1, 2]
          scores: [1.5, 2]
          meta:
            color: blue
          price: 500
        YAML
      Saci::Testing::Fixtures.load(dir)
      ana_id = Saci::Testing::Fixtures.id_for("types_authors", "ana")
      ana_id.should eq(UUID.v5_oid("ana"))
      Saci::Testing::Fixtures.fetch(TypesAuthor, "types_authors", "ana").name.should eq("Ana")
      Saci::Testing::Fixtures.fetch(TypesPost, "types_posts", "hello").types_author.try(&.name).should eq("Ana")
      Saci::Testing::Fixtures.fetch(TypesPost, "types_posts", "pinned").types_author.try(&.name).should eq("Fixed")
      sample = Saci::Testing::Fixtures.fetch(TypesSample, "types_samples", "one")
      sample.small_ids.should eq([1, 2])
      sample.scores.should eq([1.5, 2.0])
      sample.meta.should eq({"color" => "blue"})
      sample.price.should eq(TypesMoney.new(500))
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "dumps and reloads a UUID-keyed schema" do
    dump = Saci::Record::Schema.dump(types_db)
    dump.should contain(%(ColumnDef.new("id", :uuid, false, nil, true)))
    tables = Saci::Record::Schema.introspect(types_db).select { |t| t.name.in?("types_authors", "types_posts") }
    path = "#{TYPES_DB_PATH}.reload"
    File.delete(path) if File.exists?(path)
    db = DB.open("sqlite3://#{path}")
    begin
      Saci::Record::Schema.load(db, tables)
      Saci::Record::Schema.introspect(db).map { |t| t.columns.map { |c| {c.name, c.logical_type} } }
        .should eq(tables.map { |t| t.columns.map { |c| {c.name, c.logical_type} } })
      db.scalar("SELECT type FROM pragma_table_info('types_authors') WHERE name = 'id'").should eq("TEXT")
    ensure
      db.close
      File.delete(path) if File.exists?(path)
    end
  end
end

describe "hstore codec" do
  it "builds hstore literals with escaping" do
    Saci::Record.hstore_literal({"a" => "1", %(q"\\) => "v"}).should eq(%("a"=>"1", "q\\"\\\\"=>"v"))
  end

  it "decodes the binary hstore wire format" do
    io = IO::Memory.new
    io.write_bytes(2_i32, IO::ByteFormat::NetworkEndian)
    io.write_bytes(1_i32, IO::ByteFormat::NetworkEndian)
    io << "a"
    io.write_bytes(1_i32, IO::ByteFormat::NetworkEndian)
    io << "b"
    io.write_bytes(1_i32, IO::ByteFormat::NetworkEndian)
    io << "n"
    io.write_bytes(-1_i32, IO::ByteFormat::NetworkEndian)
    Saci::Record.decode_hstore_binary(io.to_slice).should eq({"a" => "b"})
  end
end

{% if env("PG_URL") %}
  describe "model column types on PostgreSQL" do
    it "uses native uuid, smallint, real, arrays and hstore" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection("types_pg", url)
      begin
        ad = :postgres
        Saci::Record.exec_compat(db, "CREATE EXTENSION IF NOT EXISTS hstore")
        {"types_posts", "types_authors", "types_samples"}.each do |t|
          Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS #{Saci::Record.quote(t, ad)} CASCADE")
        end
        Saci::Record.exec_compat(db, %(DELETE FROM "schema_migrations" WHERE "name" = 'TypesCreate')) rescue nil
        Saci::Record::Migrator.migrate(db, [TypesCreate] of Saci::Record::Migration.class)
        types = {} of String => String
        Saci::Record.query_compat(db, "SELECT column_name, udt_name FROM information_schema.columns WHERE table_name IN ('types_authors', 'types_samples')") do |rs|
          rs.each { types[rs.read(String)] = rs.read(String) }
        end
        types["id"]?.should_not be_nil
        types["token"].should eq("uuid")
        types["rank"].should eq("int2")
        types["ratio"].should eq("float4")
        types["small_ids"].should eq("_int4")
        types["big_ids"].should eq("_int8")
        types["scores"].should eq("_float8")
        types["meta"].should eq("hstore")
        types["price"].should eq("int8")
        Saci::Record.scalar_compat(db, "SELECT data_type FROM information_schema.columns WHERE table_name = 'types_authors' AND column_name = 'id'").should eq("uuid")

        Saci::Record.connected_to("types_pg") do
          types_uuid_end_to_end
          types_sample_round_trip
          s = TypesSample.create!(meta: {"k" => "v"})
          Saci::Record.scalar_compat(db, "SELECT meta -> 'k' FROM types_samples WHERE id = ?", [s.id] of Saci::Record::Value).should eq("v")
        end

        dump = Saci::Record::Schema.dump(db)
        dump.should contain(%(ColumnDef.new("id", :uuid, false, nil, true)))
        dump.should contain("ColumnDef.new(\"types_author_id\", :uuid")
      ensure
        {"types_posts", "types_authors", "types_samples"}.each do |t|
          Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS #{Saci::Record.quote(t, :postgres)} CASCADE") rescue nil
        end
        db.close
        Saci::Record.remove_connection("types_pg")
      end
    end

    it "round-trips a registered custom type with dirty tracking, JSON and bulk writes" do
      url = ENV["PG_URL"]
      db = Saci::Record.establish_connection("types_pg_ledger", url)
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS \"types_ledgers\" CASCADE")
        Saci::Record.exec_compat(db, "DELETE FROM \"schema_migrations\" WHERE \"name\" = 'TypesLedgerCreate'") rescue nil
        Saci::Record::Migrator.migrate(db, [TypesLedgerCreate] of Saci::Record::Migration.class)
        Saci::Record.connected_to("types_pg_ledger") { types_ledger_round_trip }
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS \"types_ledgers\" CASCADE") rescue nil
        db.close
        Saci::Record.remove_connection("types_pg_ledger")
      end
    end
  end
{% else %}
  pending "model column types on PostgreSQL (set PG_URL at compile time)" do
    raise "needs PG_URL"
  end
{% end %}

{% if env("MYSQL_URL") %}
  describe "model column types on MySQL" do
    it "round-trips a registered custom type with dirty tracking, JSON and bulk writes" do
      url = ENV["MYSQL_URL"]
      db = Saci::Record.establish_connection("types_mysql_ledger", url)
      begin
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `types_ledgers`")
        Saci::Record.exec_compat(db, "DELETE FROM `schema_migrations` WHERE `name` = 'TypesLedgerCreate'") rescue nil
        Saci::Record::Migrator.migrate(db, [TypesLedgerCreate] of Saci::Record::Migration.class)
        Saci::Record.connected_to("types_mysql_ledger") { types_ledger_round_trip }
      ensure
        Saci::Record.exec_compat(db, "DROP TABLE IF EXISTS `types_ledgers`") rescue nil
        db.close
        Saci::Record.remove_connection("types_mysql_ledger")
      end
    end
  end
{% else %}
  pending "model column types on MySQL (set MYSQL_URL at compile time)" do
    raise "needs MYSQL_URL"
  end
{% end %}
