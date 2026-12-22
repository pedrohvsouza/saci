require "spec"
require "file"
require "../src/saci"
require "./support/spec_tmp"

class CreateCoreProducts < Saci::Record::Migration
  def change
    create_table :core_products do |t|
      t.string :name
      t.decimal :price, precision: 15, scale: 2
      t.decimal :fee, default: 1.25
      t.integer :stock, default: 0
      t.boolean :active, default: false
      t.integer :status, default: 0
      t.json :meta
      t.string_array :tags
      t.date :released_on
      t.timestamps
    end
  end
end

# Alias/qualified-type coverage: `Decimal`, `Saci::Record::Decimal` and
# `BigDecimal` all map to the exact BigDecimal-backed column.
class CoreLedger < Saci::Record::Base
  column id : Int64, primary: true
  column amount : Saci::Record::Decimal
  column other : BigDecimal
end

class CoreProduct < Saci::Record::Base
  column id : Int64, primary: true
  column name : String
  column price : Decimal
  column fee : Decimal
  column stock : Int32, default: 0
  column active : Bool, default: false
  column status : Int32, default: 0
  column meta : JSON
  column tags : Array(String)
  column released_on : Date
  timestamps

  validates :name, presence: true

  model_enum status: {draft: 0, live: 1}

  @__saci_callback_count : Int32 = 0

  def save_callback_count : Int32
    @__saci_callback_count
  end

  before_save { @__saci_callback_count += 1 }
end

# String-backed enum over the same table (labels differ from stored values).
class CoreProductKind < Saci::Record::Base
  table "core_products"
  column id : Int64, primary: true
  column name : String
  column status : Int32, default: 0
  timestamps

  model_enum name: {widget: "W", gadget: "G"}
  validates :name, uniqueness: true
end

class CorePartialProduct < Saci::Record::Base
  table "core_products"
  column id : Int64, primary: true
  column name : String
  column stock : Int32, default: 0
  column status : Int32, default: 0
  timestamps

  before_save { self.stock = 9 if name == "auto-stock" }
end

class CorePartialPlain < Saci::Record::Base
  table "core_products"
  column id : Int64, primary: true
  column name : String
  column stock : Int32, default: 0
end

private def orm_core_capture_sqls(&)
  sqls = [] of String
  sub = Saci::Notifications.subscribe("sql.saci") do |event|
    sqls << event["sql"].to_s
  end
  begin
    yield
  ensure
    Saci::Notifications.unsubscribe(sub)
  end
  sqls
end

ORM_CORE_DB_PATH = "#{SPEC_TMP}/saci_orm_core_test.db"

def core_db : DB::Database
  Saci::Record::Base.connection.as(DB::Database)
end

describe "Saci::Record ORM core gaps" do
  before_all do
    File.delete(ORM_CORE_DB_PATH) if File.exists?(ORM_CORE_DB_PATH)
    Saci::Record::Base.connection = DB.open("sqlite3://#{ORM_CORE_DB_PATH}")
    Saci::Record::Migrator.migrate(core_db, [CreateCoreProducts] of Saci::Record::Migration.class)
  end

  after_all do
    core_db.close
  end

  describe "dirty tracking (G10)" do
    it "tracks mass-assignment changes until save" do
      p = CoreProduct.new(name: "Widget")
      p.changed?.should be_true
      p.changed.should eq(["name"])
      p.changed_attributes["name"].should be_nil
      p.name_changed?.should be_true
      p.name_was.should be_nil
      p.will_save_change_to_name?.should be_true
      p.name_change.should eq([nil, "Widget"])
      p.changes_to_save.should eq(p.changes)
      p.has_changes_to_save?.should be_true
      p.previous_changes.should be_empty
      p.saved_changes?.should be_false
      p.saved_change_to_name?.should be_false
      # No prior save: `previously_was` falls back to the current value.
      p.name_previously_was.should eq("Widget")
    end

    it "snapshots after create and keeps previous_changes until the next save" do
      p = CoreProduct.create!(name: "Created", price: BigDecimal.new("10.25"))
      p.changed?.should be_false
      p.changes.should be_empty
      p.saved_changes?.should be_true
      p.previous_changes["name"][0].should be_nil
      p.previous_changes["name"][1].should eq("Created")
      p.saved_changes["name"][1].should eq("Created")
      p.saved_change_to_name?.should be_true
      p.saved_change_to_name.should eq([nil, "Created"])
      p.name_previously_was.should be_nil
      p.attribute_before_last_save("name").should be_nil
      p.previously_new_record?.should be_true
      p.previously_persisted?.should be_false

      p.name = "Updated"
      p.changed?.should be_true
      # previous_changes still describes the create until the next save.
      p.saved_change_to_name.should eq([nil, "Created"])
      p.previous_changes["name"][1].should eq("Created")
      p.save.should be_true

      p.changed?.should be_false
      p.previous_changes["name"].should eq(["Created", "Updated"])
      p.name_was.should eq("Updated")
      p.name_previously_was.should eq("Created")
      p.name_previously_was.should eq("Created")
      p.attribute_before_last_save("name").should eq("Created")
      p.previously_new_record?.should be_false
      p.previously_persisted?.should be_true
    end

    it "commits database-generated id and timestamps into previous_changes" do
      p = CoreProduct.create!(name: "Generated", price: BigDecimal.new("1.00"))
      prev = p.previous_changes
      prev["id"][0].should be_nil
      prev["id"][1].should eq(p.id)
      prev["created_at"].should eq([nil, p.created_at])
      prev["updated_at"].should eq([nil, p.updated_at])
      p.changes.should be_empty
    end

    it "returns isolated change snapshots" do
      p = CoreProduct.new(name: "Snapshot")
      snap = p.changes
      snap["name"][1] = "Mutated"
      p.name.should eq("Snapshot")
      p.changes["name"].should eq([nil, "Snapshot"])
      p.previous_changes.should be_empty
    end

    it "assigning an equal value stays clean, including explicit attribute=" do
      p = CoreProduct.create!(name: "Stable")
      p.name = p.name
      p.name_changed?.should be_false
      p.changed?.should be_false

      p.assign({name: "Stable"})
      p.name_changed?.should be_false

      p.name = "Different"
      p.name_changed?.should be_true
      p.name = "Stable"
      p.name_changed?.should be_false
      p.changed?.should be_false
      p.changes.should be_empty
    end

    it "does not commit changes on failed validation and keeps previous_changes" do
      p = CoreProduct.create!(name: "Original")
      p.name = ""
      p.save.should be_false
      p.changed?.should be_true
      p.name_changed?.should be_true
      p.name_change.should eq(["Original", ""])
      p.previous_changes["name"].should eq([nil, "Original"])
      p.saved_change_to_name?.should be_true
      p.name_previously_was.should be_nil

      p.save.should be_false
      p.changed?.should be_true
      p.previous_changes["name"].should eq([nil, "Original"])

      p.name = "Fixed"
      p.save.should be_true
      p.previous_changes["name"].should eq(["Original", "Fixed"])
      p.changed?.should be_false
    end

    it "clears changes and previous_changes on reload" do
      p = CoreProduct.create!(name: "Reloadable")
      p.name = "Unsaved"
      p.changed?.should be_true
      p.saved_changes?.should be_true

      p.reload
      p.changed?.should be_false
      p.previous_changes.should be_empty
      p.saved_changes?.should be_false
      p.name.should eq("Reloadable")
      p.previously_new_record?.should be_false
      p.previously_persisted?.should be_true
    end

    it "tracks Decimal, Date, JSON and array attributes" do
      p = CoreProduct.create!(name: "Types")
      p.price = BigDecimal.new("0.1") + BigDecimal.new("0.2")
      p.released_on = Time.utc(2024, 6, 1)
      p.meta_json = JSON.parse(%({"a":[1,2]}))
      p.tags = ["one", "two"]

      p.price_changed?.should be_true
      p.price_was.should be_nil
      p.released_on_changed?.should be_true
      p.meta_changed?.should be_true
      p.tags_changed?.should be_true
      p.tags_change.should eq([nil, ["one", "two"]])

      p.save.should be_true
      p.reload
      p.price.not_nil!.to_s.should eq("0.3")
      p.released_on.not_nil!.year.should eq(2024)
      p.meta_json.not_nil!["a"][1].should eq(2)
      p.tags.should eq(["one", "two"])
      # A string-array column compares the whole array (no IN expansion).
      CoreProduct.where(tags: ["one", "two"]).count.should eq(1_i64)
      CoreProduct.where(tags: ["one"]).count.should eq(0_i64)
    end
  end

  describe "partial updates" do
    it "writes only changed columns plus touched updated_at and keys SQL by subset" do
      p = CoreProduct.create!(name: "Partial-A", price: BigDecimal.new("3.50"), meta: %({"keep":true}))
      p.name = "Partial-B"
      sqls = orm_core_capture_sqls { p.save.should be_true }
      update_sql = sqls.find { |s| s.starts_with?("UPDATE ") }.not_nil!
      update_sql.should contain(%("name" = ?))
      update_sql.should contain(%("updated_at" = ?))
      update_sql.should_not contain(%("meta"))
      update_sql.should_not contain(%("price"))
      p.reload.name.should eq("Partial-B")
      p.reload.meta.should eq(%({"keep":true}))

      p.stock = 5
      sqls2 = orm_core_capture_sqls { p.save.should be_true }
      update_sql2 = sqls2.find { |s| s.starts_with?("UPDATE ") }.not_nil!
      update_sql2.should contain(%("stock" = ?))
      update_sql2.should_not contain(%("name" = ?))
      p.reload.stock.should eq(5)
    end

    it "includes before_save mutations in the partial update" do
      p = CorePartialProduct.create!(name: "normal")
      p.name = "auto-stock"
      sqls = orm_core_capture_sqls { p.save.should be_true }
      update_sql = sqls.find { |s| s.starts_with?("UPDATE ") }.not_nil!
      update_sql.should contain(%("name" = ?))
      update_sql.should contain(%("stock" = ?))
      update_sql.should contain(%("updated_at" = ?))
      p.reload.stock.should eq(9)
      p.reload.name.should eq("auto-stock")
    end

    it "skips SQL when a model without timestamps has no changes" do
      created = CoreProduct.create!(name: "Plain-NoChange")
      p = CorePartialPlain.find(created.id.not_nil!)
      sqls = orm_core_capture_sqls { p.save.should be_true }
      sqls.should be_empty
      p.reload.name.should eq("Plain-NoChange")
    end
  end

  describe "exact decimal (G297)" do
    it "uses TEXT_DECIMAL on SQLite and native NUMERIC/DECIMAL elsewhere" do
      type = core_db.scalar(
        "SELECT type FROM pragma_table_info('core_products') WHERE name = 'price'"
      ).as(String)
      type.should eq("TEXT_DECIMAL")

      Saci::Record.db_type(:decimal, :sqlite).should eq("TEXT_DECIMAL")
      Saci::Record.db_type(:decimal, :postgres).should eq("NUMERIC(38,18)")
      Saci::Record.db_type(:decimal, :mysql).should eq("DECIMAL(38,18)")
      Saci::Record.db_type(:decimal, :postgres, precision: 15, scale: 2).should eq("NUMERIC(15,2)")
      Saci::Record.db_type(:decimal, :mysql, precision: 15, scale: 2).should eq("DECIMAL(15,2)")
    end

    it "round-trips 0.1 + 0.2 and large money values exactly" do
      p = CoreProduct.create!(name: "Money")
      p.price = BigDecimal.new("0.1") + BigDecimal.new("0.2")
      p.save.should be_true

      raw = core_db.scalar(
        "SELECT price FROM core_products WHERE id = ?", p.id.not_nil!
      ).as(String)
      raw.should eq("0.3")
      CoreProduct.find(p.id.not_nil!).price.not_nil!.to_s.should eq("0.3")

      big = BigDecimal.new("123456789012345.67")
      p.price = big
      p.save.should be_true
      raw = core_db.scalar(
        "SELECT price FROM core_products WHERE id = ?", p.id.not_nil!
      ).as(String)
      raw.should eq("123456789012345.67")

      loaded = CoreProduct.find(p.id.not_nil!)
      loaded.price.should eq(big)
      loaded.price.not_nil!.to_s.should eq("123456789012345.67")
    end

    it "accepts Float/Int input and DB decimal defaults" do
      p = CoreProduct.create!(name: "Float input", price: 12.5)
      p.price.should be_a(BigDecimal)
      p.price.should eq(12.5)
      p.fee.should be_nil # not loaded yet: insert skipped the nil column

      p.reload
      p.price.not_nil!.to_s.should eq("12.5")
      p.fee.not_nil!.to_s.should eq("1.25")

      p.price = 7
      p.price.not_nil!.to_s.should eq("7.0")
    end

    it "supports Decimal alias, qualified Decimal and BigDecimal column types" do
      l = CoreLedger.new(amount: BigDecimal.new("1.50"), other: 2.25)
      l.amount.should be_a(BigDecimal)
      l.other.should be_a(BigDecimal)
      l.amount.not_nil!.to_s.should eq("1.5")
      l.other.not_nil!.to_s.should eq("2.25")
      l.amount = 4
      l.amount.not_nil!.to_s.should eq("4.0")
      CoreLedger.__saci_column_names.map(&.[1]).should eq(["Int64", "Decimal", "Decimal"])
    end

    it "introspects TEXT_DECIMAL as :decimal in schema dumps" do
      tables = Saci::Record::Schema.introspect(core_db)
      products = tables.find! { |t| t.name == "core_products" }
      price = products.columns.find! { |c| c.name == "price" }
      price.logical_type.should eq(:decimal)
      fee = products.columns.find! { |c| c.name == "fee" }
      fee.logical_type.should eq(:decimal)
      fee.default_value.should eq(BigDecimal.new("1.25"))

      dump = Saci::Record::Schema.dump(core_db, "sqlite3://#{ORM_CORE_DB_PATH}")
      dump.should contain(":decimal")
      dump.should contain("BigDecimal.new(\"1.25\")")

      fresh_path = "#{SPEC_TMP}/saci_orm_core_schema.db"
      File.delete(fresh_path) if File.exists?(fresh_path)
      fresh = DB.open("sqlite3://#{fresh_path}")
      begin
        Saci::Record::Schema.load(fresh, tables)
        reloaded = Saci::Record::Schema.introspect(fresh)
        reloaded_products = reloaded.find! { |t| t.name == "core_products" }
        reloaded_products.columns.find! { |c| c.name == "price" }.logical_type.should eq(:decimal)
        reloaded_products.columns.find! { |c| c.name == "fee" }.default_value.should eq(BigDecimal.new("1.25"))
        dump_body = dump.lines.reject(&.starts_with?("# db/schema.cr")).join
        redump_body = Saci::Record::Schema.dump(fresh, "sqlite3://#{ORM_CORE_DB_PATH}")
          .lines.reject(&.starts_with?("# db/schema.cr")).join
        redump_body.should eq(dump_body)
      ensure
        fresh.close
        File.delete(fresh_path) if File.exists?(fresh_path)
      end
    end
  end

  describe "assigned timestamps (G299)" do
    it "preserves explicit created_at/updated_at on create" do
      created = Time.utc(2020, 1, 2, 3, 4, 5)
      updated = Time.utc(2021, 2, 3, 4, 5, 6)

      p = CoreProduct.create!(name: "Assigned", created_at: created, updated_at: updated)
      p.reload.created_at.should eq(created)
      p.reload.updated_at.should eq(updated)
    end

    it "fills only the missing timestamp on create" do
      created = Time.utc(2020, 5, 6, 7, 8, 9)
      p = CoreProduct.create!(name: "Half", created_at: created)
      p.reload.created_at.should eq(created)
      p.reload.updated_at.not_nil!.year.should eq(Time.utc.year)

      updated = Time.utc(2022, 7, 8, 9, 10, 11)
      q = CoreProduct.create!(name: "Other half", updated_at: updated)
      q.reload.updated_at.should eq(updated)
      q.reload.created_at.not_nil!.year.should eq(Time.utc.year)
    end

    it "does not overwrite explicitly assigned updated_at on update" do
      p = CoreProduct.create!(name: "Updatable")
      original_created = p.created_at

      explicit = Time.utc(2019, 9, 9, 9, 9, 9)
      p.name = "Changed"
      p.updated_at = explicit
      p.save.should be_true
      p.reload.updated_at.should eq(explicit)
      p.created_at.not_nil!.to_unix.should eq(original_created.not_nil!.to_unix)

      p.update!(name: "Bumped")
      p.reload.updated_at.not_nil!.year.should eq(Time.utc.year)
      p.reload.updated_at.not_nil!.should be > explicit
    end
  end

  describe "persistence helpers (G294)" do
    it "update_attribute skips validations but runs callbacks" do
      p = CoreProduct.create!(name: "Valid")
      before = p.save_callback_count

      p.update_attribute(:name, "").should be_true
      p.name.should eq("")
      p.save_callback_count.should eq(before + 1)
      p.reload.name.should eq("")

      expect_raises(Saci::Record::UnknownAttributeError) do
        p.update_attribute(:bogus, "x")
      end
    end

    it "update_column skips validations/callbacks and cleans dirty state" do
      p = CoreProduct.create!(name: "Column")
      before = p.save_callback_count

      p.update_column(:name, "Direct").should be_true
      p.name.should eq("Direct")
      p.name_changed?.should be_false
      p.changed?.should be_false
      p.save_callback_count.should eq(before)
      p.reload.name.should eq("Direct")

      expect_raises(Saci::Record::RecordNotSaved) do
        CoreProduct.new(name: "New").update_column(:name, "x")
      end
      expect_raises(ArgumentError) { p.update_column(:id, 99_i64) }
    end

    it "keeps update_columns working and clean" do
      p = CoreProduct.create!(name: "Columns")
      p.update_columns({name: "Bulk", stock: 4}).should be_true
      p.name.should eq("Bulk")
      p.stock.should eq(4)
      p.changed?.should be_false
      p.reload.name.should eq("Bulk")
    end

    it "increments, decrements and toggles" do
      p = CoreProduct.create!(name: "Counters", stock: 2, active: false)
      p.increment!(:stock, 3).should be(p)
      p.stock.should eq(5)
      p.reload.stock.should eq(5)

      p.decrement!(:stock, 2)
      p.reload.stock.should eq(3)

      p.increment!(:price, 5)
      p.reload.price.not_nil!.to_s.should eq("5.0")

      p.toggle!(:active)
      p.reload.active.should be_true
      p.toggle!(:active)
      p.reload.active.should be_false
    end

    it "destroy! returns self or raises" do
      p = CoreProduct.create!(name: "Doomed")
      p.destroy!.should be(p)
      p.destroyed?.should be_true
      expect_raises(Saci::Record::RecordNotDestroyed) { p.destroy! }
      expect_raises(Saci::Record::RecordNotDestroyed) do
        CoreProduct.new(name: "Never saved").destroy!
      end
    end

    it "tracks previously_new_record? / previously_persisted?" do
      p = CoreProduct.create!(name: "Lifecycle")
      p.previously_new_record?.should be_true
      p.previously_persisted?.should be_false

      p.update!(name: "Lifecycle 2")
      p.previously_new_record?.should be_false
      p.previously_persisted?.should be_true

      p.reload
      p.previously_new_record?.should be_false
      p.previously_persisted?.should be_true
    end
  end

  describe "model enum (G13)" do
    it "generates predicates, bang methods, status_value and a class hash" do
      p = CoreProduct.new(name: "Enum")
      p.status.should eq(0)
      p.draft?.should be_true
      p.live?.should be_false
      p.status_value.should eq(0)

      CoreProduct.statuses.should eq(
        {"draft" => 0, "live" => 1} of String => Saci::Record::Value
      )

      p.live!.should be(p)
      p.persisted?.should be_true
      p.live?.should be_true
      p.draft?.should be_false
      p.status_value.should eq(1)
      p.reload.status.should eq(1)
    end

    it "generates scopes and an inclusion validation" do
      live = CoreProduct.create!(name: "Live", status: 1)
      draft = CoreProduct.create!(name: "Draft", status: 0)

      CoreProduct.live.to_a.map(&.id).should contain(live.id)
      CoreProduct.live.to_a.map(&.id).should_not contain(draft.id)
      CoreProduct.draft.to_a.map(&.id).should contain(draft.id)

      live.status = 99
      live.valid?.should be_false
      live.errors["status"].should contain("is not included in the list")
      live.status = 1
      live.valid?.should be_true
    end

    it "maps labels to stored values in hash conditions" do
      CoreProduct.where(name: ["EnumQ live", "EnumQ draft"]).delete_all
      live = CoreProduct.create!(name: "EnumQ live", status: 1)
      draft = CoreProduct.create!(name: "EnumQ draft", status: 0)
      scope = CoreProduct.where(name: ["EnumQ live", "EnumQ draft"])

      # Scalar: Symbol and String labels, raw values unchanged.
      scope.where(status: :live).to_a.map(&.id).should eq([live.id])
      scope.where(status: "live").to_a.map(&.id).should eq([live.id])
      scope.where(status: 1).to_a.map(&.id).should eq([live.id])
      scope.where(status: :draft).to_a.map(&.id).should eq([draft.id])

      # Arrays build IN with mapped labels, mixed with raw values and nil.
      scope.where(status: [:draft, :live]).count.should eq(2)
      scope.where(status: ["live"]).to_a.map(&.id).should eq([live.id])
      scope.where(status: [:live, 0]).count.should eq(2)
      scope.where(status: [nil, :live]).to_a.map(&.id).should eq([live.id])

      # Negation.
      scope.not(status: :live).to_a.map(&.id).should eq([draft.id])
      scope.not(status: [:draft]).to_a.map(&.id).should eq([live.id])
      scope.not(status: [:draft, :live]).count.should eq(0)

      # Finders, exists?, count, rewhere.
      scope.find_by(status: :live).try(&.id).should eq(live.id)
      scope.find_by!(status: "draft").id.should eq(draft.id)
      CoreProduct.find_by(name: "EnumQ live", status: :live).try(&.id).should eq(live.id)
      CoreProduct.find_by!(name: "EnumQ draft", status: :draft).id.should eq(draft.id)
      CoreProduct.exists?(name: "EnumQ live", status: :live).should be_true
      CoreProduct.exists?(name: "EnumQ live", status: :draft).should be_false
      scope.exists?(status: [:live]).should be_true
      scope.where(status: :live).count.should eq(1)
      CoreProduct.where(status: :draft).rewhere(status: :live).where(name: "EnumQ live").to_a.map(&.id).should eq([live.id])
    end

    it "raises ArgumentError for unknown labels" do
      expect_raises(ArgumentError, /:archived is not a valid status for CoreProduct \(valid: draft, live\)/) do
        CoreProduct.where(status: :archived)
      end
      expect_raises(ArgumentError, /"archived" is not a valid status/) do
        CoreProduct.where(status: "archived")
      end
      expect_raises(ArgumentError, /:archived is not a valid status/) do
        CoreProduct.where(status: [:live, :archived])
      end
      expect_raises(ArgumentError, /:archived is not a valid status/) do
        CoreProduct.all.not(status: :archived)
      end
      expect_raises(ArgumentError, /:archived is not a valid status/) do
        CoreProduct.find_by(status: :archived)
      end
      expect_raises(ArgumentError, /:archived is not a valid status/) do
        CoreProduct.exists?(status: [:archived])
      end
    end

    it "maps labels of string-backed enums and accepts stored strings" do
      CoreProductKind.where(name: ["W", "G"]).delete_all
      widget = CoreProductKind.create!(name: "W")
      gadget = CoreProductKind.create!(name: "G")

      CoreProductKind.where(name: :widget).to_a.map(&.id).should eq([widget.id])
      CoreProductKind.where(name: "gadget").to_a.map(&.id).should eq([gadget.id])
      CoreProductKind.where(name: "W").to_a.map(&.id).should eq([widget.id])
      CoreProductKind.where(name: [:widget, "G"]).count.should eq(2)
      CoreProductKind.where(name: [:widget, :gadget]).not(name: :gadget).to_a.map(&.id).should eq([widget.id])
      expect_raises(ArgumentError, /"X" is not a valid name for CoreProductKind/) do
        CoreProductKind.where(name: "X")
      end

      # The uniqueness check compares stored values (no label mapping), so
      # an invalid stored value is a validation error, not an ArgumentError.
      bad = CoreProductKind.new(name: "X")
      bad.valid?.should be_false
      bad.errors["name"].should contain("is not included in the list")
    end

    it "leaves non-enum attributes untouched" do
      CoreProduct.where(name: "no-such-product").count.should eq(0)
      CoreProduct.__saci_enums.should eq({"status" => CoreProduct.statuses})
      CoreLedger.__saci_enums?.should be_false
    end
  end
end
