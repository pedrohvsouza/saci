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
    Saci::Record::Base.connection = db
    begin
      Saci::Record::Migrator.migrate(db, [CreateBidxCitizens, AddBidxPassport] of Saci::Record::Migration.class)
      columns = [] of String
      db.query("PRAGMA table_info(bidx_citizens)") { |rs| rs.each { rs.read(Int64); columns << rs.read(String); rs.read; rs.read; rs.read; rs.read } }
      columns.should eq(["id", "name", "national_id_bidx", "phone_bidx", "passport_bidx"])
      db.exec("ALTER TABLE bidx_citizens ADD COLUMN passport_digest VARCHAR(255)")
      bidx_scenario
    ensure
      db.close rescue nil
      Saci::Record::Base.connection = previous if previous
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
  {% else %}
    pending "blind_index on PostgreSQL (set PG_URL at compile time)" do
    end
  {% end %}
end
