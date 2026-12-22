require "spec"
require "file_utils"
require "../src/saci"

{% if env("PG_URL") %}
  require "pg"
{% end %}

class CreateBidxCitizens < Saci::Record::Migration
  def change
    create_table :bidx_citizens do |t|
      t.string :name
      t.blind_index :national_id
      t.blind_index :phone, unique: false
    end
  end
end

class AddBidxPassport < Saci::Record::Migration
  def change
    add_blind_index :bidx_citizens, :passport
  end
end

class CreateBidxUniqueProfiles < Saci::Record::Migration
  def change
    create_table :bidx_unique_profiles do |t|
      t.string :name
      t.string :tenant_id
      t.string :national_id_bidx
      t.string :email_bidx
      t.string :handle_bidx
    end
  end
end

class BidxUniqueProfile < Saci::Record::Base
  table "bidx_unique_profiles"
  column id : Int64, primary: true
  column name : String
  column tenant_id : String

  blind_index :national_id, key: :national_id_index,
    normalize: ->(value : String) { value.gsub(/\D/, "") },
    unique: true
  blind_index :email, key: :phone_index, unique: true, scope: :tenant_id
  blind_index :handle, key: :phone_index, unique: true, allow_nil: false
end

class BidxCitizen < Saci::Record::Base
  table "bidx_citizens"
  column id : Int64, primary: true
  column name : String

  blind_index :national_id, key: :national_id_index,
    normalize: ->(value : String) { value.gsub(/\D/, "") }
  blind_index :phone, key: :phone_index
end

class BidxPassportHolder < Saci::Record::Base
  table "bidx_citizens"
  column id : Int64, primary: true
  column name : String
  column passport_digest : String

  blind_index :passport, key: :national_id_index, column: :passport_digest
end

BIDX_TMP = "/tmp/saci_blind_index_spec"

private def bidx_keys(&) : Nil
  Saci::Crypto.reset_hmac_keys!
  Saci::Crypto.register_hmac_key(:national_id_index, "national-secret-v1")
  Saci::Crypto.register_hmac_key(:phone_index, "phone-secret")
  begin
    yield
  ensure
    Saci::Crypto.reset_hmac_keys!
  end
end

private def bidx_raw(id : Int64?, column : String) : String?
  ad = Saci::Record.adapter_of(Saci::Record.connection)
  sql = Saci::Record.apply_placeholders("SELECT #{column} FROM bidx_citizens WHERE id = ?", ad)
  Saci::Record.connection.query_one?(sql, id, as: String?)
end

private def bidx_scenario : Nil
  bidx_keys do
    ana = BidxCitizen.create!(name: "Ana", national_id: "123.456.789-09", phone: "+55 19 99999-0000")
    bia = BidxCitizen.create!(name: "Bia", national_id: "98765432100")
    nobody = BidxCitizen.create!(name: "Nobody")

    stored = bidx_raw(ana.id, "national_id_bidx").not_nil!
    stored.should eq("v1:#{Saci::Crypto.hmac_hex(:national_id_index, "12345678909")}")
    stored.should_not contain("12345678909")
    ana.national_id.should eq("123.456.789-09")
    ana.national_id_bidx.should eq(stored)

    reloaded = BidxCitizen.find(ana.id.not_nil!)
    reloaded.national_id.should be_nil
    reloaded.national_id_bidx.should eq(stored)

    BidxCitizen.find_by(national_id: "12345678909").try(&.id).should eq(ana.id)
    BidxCitizen.find_by(national_id: "123 456 789 09").try(&.id).should eq(ana.id)
    BidxCitizen.find_by(national_id: "00000000000").should be_nil
    BidxCitizen.where(national_id: ["12345678909", "987.654.321-00"]).count.should eq(2)
    BidxCitizen.where(national_id: nil).pluck(:name).should eq(["Nobody"])
    BidxCitizen.where(national_id: "").pluck(:name).should eq(["Nobody"])
    BidxCitizen.all.not(national_id: "12345678909").pluck(:name).should eq(["Bia"])
    BidxCitizen.exists?(national_id: "98765432100").should be_true
    BidxCitizen.where(name: "Ana").find_by(phone: "+55 19 99999-0000").try(&.id).should eq(ana.id)
    BidxCitizen.find_by(phone: "+5519999990000").should be_nil
    BidxCitizen.find_or_create_by(national_id: "98765432100").id.should eq(bia.id)
    expect_raises(ArgumentError, /blind index/) { BidxCitizen.where(national_id: 1..2).to_a }

    nobody.national_id = "111.111.111-11"
    nobody.national_id_bidx_changed?.should be_true
    nobody.save!
    BidxCitizen.find_by(national_id: "11111111111").try(&.id).should eq(nobody.id)
    nobody.national_id = nil
    nobody.save!
    bidx_raw(nobody.id, "national_id_bidx").should be_nil

    built = BidxCitizen.new(national_id: "555")
    built.national_id_bidx.should eq(Saci::Crypto.blind_index(:national_id_index, "555"))
    built.assign(national_id: "666")
    built.national_id_bidx.should eq(Saci::Crypto.blind_index(:national_id_index, "666"))

    expect_raises(Exception) do
      BidxCitizen.create!(name: "Dup", national_id: "123.456.789-09")
    end

    Saci::Crypto.register_hmac_key(:national_id_index, "national-secret-v2", version: 2)
    BidxCitizen.find_by(national_id: "12345678909").try(&.id).should eq(ana.id)
    ana = BidxCitizen.find(ana.id.not_nil!)
    ana.national_id = "123.456.789-09"
    ana.save!
    bidx_raw(ana.id, "national_id_bidx").not_nil!.should start_with("v2:")
    BidxCitizen.find_by(national_id: "12345678909").try(&.id).should eq(ana.id)
    BidxCitizen.where("national_id_bidx LIKE 'v1:%'").pluck(:name).should eq(["Bia"])

    holder = BidxPassportHolder.create!(name: "Holder", passport: "AB123")
    BidxPassportHolder.find_by(passport: "AB123").try(&.id).should eq(holder.id)
    holder.passport_digest.not_nil!.should start_with("v2:")
  end
end

private def bidx_unique_scenario : Nil
  bidx_keys do
    # `allow_nil: false` checks nil and values that normalize to empty.
    BidxUniqueProfile.create!(name: "Nil1", national_id: "100", email: "n1@example.com", handle: nil)
    dup_nil = BidxUniqueProfile.new(name: "Nil2", national_id: "101", email: "n2@example.com", handle: nil)
    dup_nil.valid?.should be_false
    dup_nil.errors[:handle].should eq(["has already been taken"])
    empty_nil = BidxUniqueProfile.new(name: "Nil3", national_id: "102", email: "n3@example.com", handle: "")
    empty_nil.valid?.should be_false
    empty_nil.errors[:handle].should eq(["has already been taken"])

    # Default (allow_nil omitted) ignores nil and empty normalized values.
    ana = BidxUniqueProfile.create!(name: "Ana", national_id: "123.456.789-09", email: "ana@example.com", tenant_id: "t1", handle: "ana-h")
    BidxUniqueProfile.create!(name: "Blank1", national_id: nil, email: "b1@example.com", tenant_id: "t1", handle: "b1")
    BidxUniqueProfile.create!(name: "Blank2", national_id: "", email: "b2@example.com", tenant_id: "t1", handle: "b2")

    # Duplicate on the blind-indexed attribute, matching through normalize.
    dup = BidxUniqueProfile.new(name: "Dup", national_id: "12345678909", email: "dup@example.com", tenant_id: "t1", handle: "dup")
    dup.valid?.should be_false
    dup.errors[:national_id].should eq(["has already been taken"])
    expect_raises(Saci::Record::RecordInvalid) do
      BidxUniqueProfile.create!(name: "Dup2", national_id: "123 456 789 09", email: "dup2@example.com", tenant_id: "t1", handle: "dup2")
    end

    # Updating a record ignores itself, but still catches another record.
    loaded = BidxUniqueProfile.find(ana.id.not_nil!)
    loaded.national_id = "123.456.789-09"
    loaded.valid?.should be_true
    loaded.save!
    bia = BidxUniqueProfile.create!(name: "Bia", national_id: "987.654.321-00", email: "bia@example.com", tenant_id: "t1", handle: "bia-h")
    loaded.national_id = "98765432100"
    loaded.save.should be_false
    loaded.errors[:national_id].should eq(["has already been taken"])
    loaded.national_id = "12345678909"
    loaded.save!

    # Key rotation: a row stored under v1 still blocks a new v2 duplicate.
    Saci::Crypto.register_hmac_key(:national_id_index, "national-secret-v2", version: 2)
    rotated = BidxUniqueProfile.new(name: "Rotated", national_id: "12345678909", email: "rot@example.com", tenant_id: "t1", handle: "rot")
    rotated.valid?.should be_false
    rotated.errors[:national_id].should eq(["has already been taken"])
    fresh = BidxUniqueProfile.create!(name: "Fresh", national_id: "555.000", email: "fresh@example.com", tenant_id: "t1", handle: "fresh")
    BidxUniqueProfile.find_by(national_id: "555000").try(&.id).should eq(fresh.id)
    dup_fresh = BidxUniqueProfile.new(name: "Fresh2", national_id: "555000", email: "fresh2@example.com", tenant_id: "t1", handle: "fresh2")
    dup_fresh.valid?.should be_false
    dup_fresh.errors[:national_id].should eq(["has already been taken"])

    # scope: only rows with the same scope value collide.
    BidxUniqueProfile.create!(name: "C", national_id: "301", email: "shared@example.com", tenant_id: "t1", handle: "c")
    dup_scope = BidxUniqueProfile.new(name: "D", national_id: "302", email: "shared@example.com", tenant_id: "t1", handle: "d")
    dup_scope.valid?.should be_false
    dup_scope.errors[:email].should eq(["has already been taken"])
    other_tenant = BidxUniqueProfile.new(name: "E", national_id: "303", email: "shared@example.com", tenant_id: "t2", handle: "e")
    other_tenant.valid?.should be_true
    BidxUniqueProfile.create!(name: "N", national_id: "304", email: "solo@example.com", tenant_id: nil, handle: "n")
    dup_nils = BidxUniqueProfile.new(name: "N2", national_id: "305", email: "solo@example.com", tenant_id: nil, handle: "n2")
    dup_nils.valid?.should be_false
    dup_nils.errors[:email].should eq(["has already been taken"])
    other_nils = BidxUniqueProfile.new(name: "N3", national_id: "306", email: "solo@example.com", tenant_id: "t1", handle: "n3")
    other_nils.valid?.should be_true
  end
end

describe Saci::Crypto do
  it "computes HMAC-SHA256 hex digests with registered keys" do
    Saci::Crypto.reset_hmac_keys!
    Saci::Crypto.register_hmac_key(:fox, "key")
    Saci::Crypto.hmac_hex(:fox, "The quick brown fox jumps over the lazy dog")
      .should eq("f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8")
    Saci::Crypto.blind_index(:fox, "x").should eq("v1:#{Saci::Crypto.hmac_hex("fox", "x")}")

    Saci::Crypto.register_hmac_key(:fox, "key2", version: 3)
    Saci::Crypto.current_hmac_key_version(:fox).should eq(3)
    Saci::Crypto.hmac_key_versions(:fox).should eq([3, 1])
    Saci::Crypto.blind_index(:fox, "x").should start_with("v3:")
    Saci::Crypto.blind_index_candidates(:fox, "x").map(&.[0, 3]).should eq(["v3:", "v1:"])
    Saci::Crypto.hmac_hex(:fox, "x", version: 1).should eq(Saci::Crypto.hmac_hex(:fox, "x", version: 1))
    Saci::Crypto.hmac_hex(:fox, "x", version: 1).should_not eq(Saci::Crypto.hmac_hex(:fox, "x"))
    expect_raises(Saci::Crypto::MissingKey, /no version 2/) { Saci::Crypto.hmac_hex(:fox, "x", version: 2) }
  ensure
    Saci::Crypto.reset_hmac_keys!
  end

  it "raises MissingKey instead of falling back to secret_key_base" do
    Saci::Crypto.reset_hmac_keys!
    expect_raises(Saci::Crypto::MissingKey, /hmac_keys.nowhere/) { Saci::Crypto.hmac_hex(:nowhere, "x") }
  end

  it "reads single and versioned keys from credentials" do
    dir = File.join(BIDX_TMP, "creds-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(dir)
    old_path = Saci::Credentials.file_path
    old_key = ENV["RAILS_MASTER_KEY"]?
    ENV["RAILS_MASTER_KEY"] = Saci::Credentials.generate_key
    Saci::Credentials.file_path = File.join(dir, "credentials.yml.enc")
    begin
      data = YAML.parse(<<-YAML).as_h.transform_keys(&.to_s)
        hmac_keys:
          single: "one-secret"
          rotated:
            v1: "old-secret"
            v2: "new-secret"
        YAML
      Saci::Credentials.write(data)
      Saci::Crypto.reset_hmac_keys!
      Saci::Crypto.hmac_hex(:single, "x").should eq(OpenSSL::HMAC.hexdigest(:sha256, "one-secret", "x"))
      Saci::Crypto.hmac_key_versions(:rotated).should eq([2, 1])
      Saci::Crypto.blind_index(:rotated, "x").should eq("v2:#{OpenSSL::HMAC.hexdigest(:sha256, "new-secret", "x")}")
      Saci::Crypto.blind_index(:rotated, "x", 1).should eq("v1:#{OpenSSL::HMAC.hexdigest(:sha256, "old-secret", "x")}")
      Saci::Crypto.register_hmac_key(:single, "override")
      Saci::Crypto.hmac_hex(:single, "x").should eq(OpenSSL::HMAC.hexdigest(:sha256, "override", "x"))
    ensure
      Saci::Crypto.reset_hmac_keys!
      Saci::Credentials.file_path = old_path
      if key = old_key
        ENV["RAILS_MASTER_KEY"] = key
      else
        ENV.delete("RAILS_MASTER_KEY")
      end
      FileUtils.rm_rf(dir)
    end
  end
end

describe "Saci::Record blind_index" do
  it "stores only the index and queries through it (SQLite)" do
    Dir.mkdir_p(BIDX_TMP)
    path = File.join(BIDX_TMP, "bidx_#{Random::Secure.hex(4)}.db")
    previous = (Saci::Record.connection.as?(DB::Database) rescue nil)
    db = DB.open("sqlite3://#{path}")
    Saci::Record.assign_primary(db)
    begin
      Saci::Record::Migrator.migrate(db, [CreateBidxCitizens, AddBidxPassport] of Saci::Record::Migration.class)
      columns = [] of String
      db.query("PRAGMA table_info(bidx_citizens)") { |rs| rs.each { rs.read(Int64); columns << rs.read(String); rs.read; rs.read; rs.read; rs.read } }
      columns.should eq(["id", "name", "national_id_bidx", "phone_bidx", "passport_bidx"])
      db.exec("ALTER TABLE bidx_citizens ADD COLUMN passport_digest VARCHAR(255)")
      bidx_scenario
    ensure
      db.close rescue nil
      Saci::Record.assign_primary(previous) if previous
      FileUtils.rm_rf(path)
    end
  end

  it "validates uniqueness through the index (SQLite)" do
    Dir.mkdir_p(BIDX_TMP)
    path = File.join(BIDX_TMP, "bidx_unique_#{Random::Secure.hex(4)}.db")
    previous = (Saci::Record.connection.as?(DB::Database) rescue nil)
    db = DB.open("sqlite3://#{path}")
    Saci::Record.assign_primary(db)
    begin
      Saci::Record::Migrator.migrate(db, [CreateBidxUniqueProfiles] of Saci::Record::Migration.class)
      bidx_unique_scenario
    ensure
      db.close rescue nil
      Saci::Record.assign_primary(previous) if previous
      FileUtils.rm_rf(path)
    end
  end

  {% if env("PG_URL") %}
    it "stores only the index and queries through it (PostgreSQL)" do
      db = Saci::Record.establish_connection("bidx_spec_pg", ENV["PG_URL"])
      reset = -> do
        db.exec("DROP TABLE IF EXISTS bidx_citizens")
        db.exec("DELETE FROM schema_migrations WHERE name IN ('CreateBidxCitizens', 'AddBidxPassport')") rescue nil
      end
      begin
        reset.call
        Saci::Record::Migrator.migrate(db, [CreateBidxCitizens, AddBidxPassport] of Saci::Record::Migration.class)
        db.exec("ALTER TABLE bidx_citizens ADD COLUMN passport_digest VARCHAR(255)")
        Saci::Record.connected_to("bidx_spec_pg") { bidx_scenario }
      ensure
        reset.call
        Saci::Record.remove_connection("bidx_spec_pg")
      end
    end

    it "validates uniqueness through the index (PostgreSQL)" do
      db = Saci::Record.establish_connection("bidx_unique_pg", ENV["PG_URL"])
      reset = -> do
        db.exec("DROP TABLE IF EXISTS bidx_unique_profiles")
        db.exec("DELETE FROM schema_migrations WHERE name = 'CreateBidxUniqueProfiles'") rescue nil
      end
      begin
        reset.call
        Saci::Record::Migrator.migrate(db, [CreateBidxUniqueProfiles] of Saci::Record::Migration.class)
        Saci::Record.connected_to("bidx_unique_pg") { bidx_unique_scenario }
      ensure
        reset.call
        Saci::Record.remove_connection("bidx_unique_pg")
      end
    end
  {% else %}
    pending "blind_index on PostgreSQL (set PG_URL at compile time)" do
    end
  {% end %}
end
