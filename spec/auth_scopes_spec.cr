require "spec"
require "http/client"
require "../src/saci"
require "../src/saci/cable_testing"

class ScopeLegacyUser
  getter id : Int64

  @@store = {} of Int64 => ScopeLegacyUser

  def initialize(@id : Int64)
  end

  def self.create(id : Int64) : ScopeLegacyUser
    @@store[id] = new(id)
  end

  def self.find?(id : Int64) : ScopeLegacyUser?
    @@store[id]?
  end

  def self.reset! : Nil
    @@store.clear
  end
end

class ScopeStaff
  getter id : UUID
  getter name : String
  getter session_token : String

  @@store = {} of UUID => ScopeStaff
  @@lookups = [] of UUID

  def initialize(@id : UUID, @name : String)
    @session_token = Random::Secure.hex(8)
  end

  def self.create(name : String) : ScopeStaff
    staff = new(UUID.random, name)
    @@store[staff.id] = staff
  end

  def self.find?(id : UUID) : ScopeStaff?
    @@lookups << id
    @@store[id]?
  end

  def self.lookups : Array(UUID)
    @@lookups
  end

  def self.reset! : Nil
    @@store.clear
    @@lookups.clear
  end

  def rotate! : Nil
    @session_token = Random::Secure.hex(8)
  end
end

class ScopeCitizen
  getter id : String

  @@store = {} of String => ScopeCitizen

  def initialize(@id : String)
  end

  def self.create(id : String) : ScopeCitizen
    @@store[id] = new(id)
  end

  def self.find?(id : String) : ScopeCitizen?
    @@store[id]?
  end

  def self.reset! : Nil
    @@store.clear
  end
end

class ScopeAppController < Saci::Controller
  memoize_current_user ScopeLegacyUser
  memoize_current_user ScopeStaff, scope: :staff
  memoize_current_user ScopeCitizen, scope: :citizen

  private def find_current_user(id : Int64) : ScopeLegacyUser?
    ScopeLegacyUser.find?(id)
  end

  private def find_current_staff(id : UUID) : ScopeStaff?
    ScopeStaff.find?(id)
  end

  private def find_current_citizen(id : String) : ScopeCitizen?
    ScopeCitizen.find?(id)
  end

  def whoami
    dynamic = params["scope"]?.try { |name| Saci::Auth.scopes.find { |s| s.to_s == name } }
    render json: {
      user:          current_user.try(&.id),
      staff:         current_user(:staff).try(&.name),
      citizen:       current_user(:citizen).try(&.id),
      staff_in:      logged_in?(:staff),
      citizen_in:    logged_in?(:citizen),
      dynamic:       dynamic ? current_user(dynamic).try(&.id.to_s) : nil,
      staff_type:    typeof(current_user(:staff)).to_s,
      raw_staff_id:  session["staff_id"].try(&.raw.class.to_s),
      raw_user_id:   session["user_id"].try(&.raw.class.to_s),
      raw_citizen:   session["citizen_id"].try(&.raw),
      trap:          session.string(:trap),
      staff_return:  session.string("staff_redirect_to"),
      citizen_cache: session.string("citizen_redirect_to"),
    }
  end

  def plant
    session[:trap] = "planted"
    render json: {ok: true}
  end

  def raw_ids
    session[:user_id] = 7_i64
    session["staff_id"] = params["staff"]? || "not-a-uuid"
    render json: {ok: true}
  end
end

class ScopeUserSessionsController < ScopeAppController
  def create
    login(ScopeLegacyUser.find?(params["id"].to_i64).not_nil!)
    render json: {ok: true}
  end

  def destroy
    logout
    render json: {ok: true}
  end
end

class ScopeStaffController < ScopeAppController
  require_login :staff

  def dashboard
    render json: {staff: current_staff.try(&.name)}
  end

  def report
    render json: {report: true}
  end
end

class ScopeStaffSessionsController < ScopeStaffController
  allow_unauthenticated_access :staff, only: [:new, :create]
  require_no_login :staff, only: [:new]

  def new
    render json: {login: "staff"}
  end

  def create
    staff = ScopeStaff.find?(UUID.new(params["id"])).not_nil!
    login(staff, :staff)
    redirect_to after_authentication_url(:staff)
  end

  def destroy
    logout(:staff)
    render json: {ok: true}
  end
end

class ScopeStaffPublicController < ScopeStaffController
  allow_unauthenticated_access

  def open
    render json: {open: true}
  end
end

class ScopeCitizenController < ScopeAppController
  require_login :citizen, except: [:about]

  def home
    render json: {citizen: current_citizen.try(&.id)}
  end

  def about
    render json: {about: true}
  end

  def inline
    require_login(:staff)
    render json: {inline: true} unless performed?
  end
end

class ScopeCitizenSessionsController < ScopeAppController
  def create
    login(ScopeCitizen.find?(params["id"]).not_nil!, :citizen)
    redirect_to after_authentication_url(:citizen)
  end

  def destroy
    logout(:citizen)
    render json: {ok: true}
  end
end

class ScopeCableChannel < Saci::Cable::Channel
  def subscribed
    stream_from "scope:who"
  end

  def receive(data)
    transmit({staff: connection.identifier_value("current_staff").to_s, citizen: connection.session_user_id(:citizen)})
  end
end

def scope_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/whoami", ScopeAppController, :whoami
    r.post "/plant", ScopeAppController, :plant
    r.post "/raw_ids", ScopeAppController, :raw_ids
    r.post "/user/login", ScopeUserSessionsController, :create
    r.post "/user/logout", ScopeUserSessionsController, :destroy
    r.get "/staff", ScopeStaffController, :dashboard
    r.post "/staff/report", ScopeStaffController, :report
    r.get "/staff/login", ScopeStaffSessionsController, :new
    r.post "/staff/login", ScopeStaffSessionsController, :create
    r.post "/staff/logout", ScopeStaffSessionsController, :destroy
    r.get "/staff/open", ScopeStaffPublicController, :open
    r.get "/citizen", ScopeCitizenController, :home
    r.get "/citizen/about", ScopeCitizenController, :about
    r.get "/citizen/inline", ScopeCitizenController, :inline
    r.post "/citizen/login", ScopeCitizenSessionsController, :create
    r.post "/citizen/logout", ScopeCitizenSessionsController, :destroy
    r.cable "/cable", ScopeCableChannel
  end
end

def scope_json(response : HTTP::Client::Response) : JSON::Any
  JSON.parse(response.body)
end

def scope_session(&)
  Saci::TestSession.serve(scope_router) do |app|
    app.track_cookies = true
    yield app
  end
end

describe "Saci::Auth scopes" do
  before_each do
    Saci::Auth.reset!
    Saci::Auth.scope(:staff) { |c| c.after_authentication_path = "/staff" }
    ScopeLegacyUser.reset!
    ScopeStaff.reset!
    ScopeCitizen.reset!
  end

  after_each do
    Saci::Auth.reset!
  end

  it "derives per-scope keys and login paths and keeps the default scope's" do
    Saci::Auth.session_key.should eq(:user_id)
    Saci::Auth.redirect_key.should eq(:redirect_to)
    Saci::Auth.token_key.should eq(:session_token)
    Saci::Auth.login_path.should eq("/login")
    Saci::Auth.session_key(:staff).should eq("staff_id")
    Saci::Auth.redirect_key(:staff).should eq("staff_redirect_to")
    Saci::Auth.token_key(:staff).should eq("staff_session_token")
    Saci::Auth.login_path(:staff).should eq("/staff/login")
    Saci::Auth.after_authentication_path(:staff).should eq("/staff")
    Saci::Authentication.login_path(:citizen).should eq("/citizen/login")
    Saci::Auth.scopes.should contain(:citizen)
  end

  it "rejects undeclared scopes and colliding session keys" do
    expect_raises(Saci::Auth::UnknownScopeError, /unknown scope :nope/) do
      Saci::Auth.config(:nope)
    end
    expect_raises(ArgumentError, /user_id/) do
      Saci::Auth.scope(:staff) { |c| c.session_key = "user_id" }
    end
  end

  it "sends each scope to its own login page and remembers its own return-to" do
    staff = ScopeStaff.create("Ana")
    scope_session do |app|
      gate = app.get("/staff")
      gate.status_code.should eq(302)
      gate.headers["Location"].should eq("/staff/login")

      citizen_gate = app.get("/citizen")
      citizen_gate.status_code.should eq(302)
      citizen_gate.headers["Location"].should eq("/citizen/login")

      who = scope_json(app.get("/whoami"))
      who["staff_return"].as_s.should eq("/staff")
      who["citizen_cache"].as_s.should eq("/citizen")

      done = app.post("/staff/login?id=#{staff.id}")
      done.headers["Location"].should eq("/staff")
      scope_json(app.get("/staff"))["staff"].as_s.should eq("Ana")
      scope_json(app.get("/whoami"))["citizen_cache"].as_s.should eq("/citizen")
    end
  end

  it "keeps several scopes signed in at once and signs them out independently" do
    staff = ScopeStaff.create("Ana")
    ScopeCitizen.create("cpf-hash-1")
    ScopeLegacyUser.create(3_i64)
    scope_session do |app|
      app.post("/staff/login?id=#{staff.id}")
      app.post("/citizen/login?id=cpf-hash-1").headers["Location"].should eq("/")
      app.post("/user/login?id=3")

      who = scope_json(app.get("/whoami"))
      who["staff"].as_s.should eq("Ana")
      who["citizen"].as_s.should eq("cpf-hash-1")
      who["user"].as_i.should eq(3)
      who["staff_in"].as_bool.should be_true
      who["staff_type"].as_s.should eq("(ScopeStaff | Nil)")
      who["raw_staff_id"].as_s.should eq("String")
      who["raw_user_id"].as_s.should eq("String")

      scope_json(app.get("/whoami?scope=staff"))["dynamic"].as_s.should eq(staff.id.to_s)
      scope_json(app.get("/whoami?scope=citizen"))["dynamic"].as_s.should eq("cpf-hash-1")

      app.post("/staff/logout")
      who = scope_json(app.get("/whoami"))
      who["staff_in"].as_bool.should be_false
      who["citizen"].as_s.should eq("cpf-hash-1")
      who["user"].as_i.should eq(3)
      app.get("/staff").status_code.should eq(302)
      app.get("/citizen").status_code.should eq(200)

      app.post("/user/logout")
      who = scope_json(app.get("/whoami"))
      (who["user"]?.try(&.raw)).should be_nil
      who["citizen"].as_s.should eq("cpf-hash-1")

      app.post("/plant")
      app.post("/citizen/logout")
      who = scope_json(app.get("/whoami"))
      who["citizen_in"].as_bool.should be_false
      (who["trap"]?.try(&.raw)).should be_nil
    end
  end

  it "drops pre-login data on a scoped login but keeps the other scopes" do
    staff = ScopeStaff.create("Ana")
    ScopeCitizen.create("c1")
    scope_session do |app|
      app.post("/citizen/login?id=c1")
      app.post("/plant")
      before = app.cookies[Saci::Session::COOKIE_KEY].value
      app.post("/staff/login?id=#{staff.id}")
      app.cookies[Saci::Session::COOKIE_KEY].value.should_not eq(before)
      who = scope_json(app.get("/whoami"))
      (who["trap"]?.try(&.raw)).should be_nil
      who["citizen"].as_s.should eq("c1")
      who["staff"].as_s.should eq("Ana")
    end
  end

  it "rotating one scope's session_token signs out only that scope" do
    staff = ScopeStaff.create("Ana")
    ScopeCitizen.create("c1")
    scope_session do |app|
      app.post("/staff/login?id=#{staff.id}")
      app.post("/citizen/login?id=c1")
      staff.rotate!
      who = scope_json(app.get("/whoami"))
      who["staff_in"].as_bool.should be_false
      who["citizen_in"].as_bool.should be_true
    end
  end

  it "resolves legacy Int64 session values and never passes unparsable ids to typed finders" do
    ScopeLegacyUser.create(7_i64)
    scope_session do |app|
      app.post("/raw_ids")
      who = scope_json(app.get("/whoami"))
      who["user"].as_i.should eq(7)
      who["raw_user_id"].as_s.should eq("Int64")
      who["staff_in"].as_bool.should be_false
      ScopeStaff.lookups.should be_empty
    end
  end

  it "honors require_no_login, bare and scoped allow_unauthenticated_access, and inline require_login" do
    staff = ScopeStaff.create("Ana")
    scope_session do |app|
      app.get("/staff/login").status_code.should eq(200)
      app.get("/staff/open").status_code.should eq(200)
      app.get("/citizen/about").status_code.should eq(200)
      app.post("/staff/report").headers["Location"].should eq("/staff/login")
      (scope_json(app.get("/whoami"))["staff_return"]?.try(&.raw)).should be_nil

      inline = app.get("/citizen/inline")
      inline.headers["Location"].should eq("/citizen/login")

      app.post("/staff/login?id=#{staff.id}")
      bounce = app.get("/staff/login")
      bounce.status_code.should eq(302)
      bounce.headers["Location"].should eq("/")
    end
  end

  it "signs test sessions in and out per scope" do
    staff = ScopeStaff.create("Ana")
    ScopeCitizen.create("c1")
    scope_session do |app|
      app.sign_in_as(staff, scope: :staff)
      app.sign_in_as(ScopeCitizen.new("c1"), scope: :citizen)
      who = scope_json(app.get("/whoami"))
      who["staff"].as_s.should eq("Ana")
      who["citizen"].as_s.should eq("c1")

      app.sign_out(:staff)
      who = scope_json(app.get("/whoami"))
      who["staff_in"].as_bool.should be_false
      who["citizen"].as_s.should eq("c1")

      app.sign_out
      scope_json(app.get("/whoami"))["citizen_in"].as_bool.should be_false
    end
  end

  it "identifies cable connections per scope" do
    staff = ScopeStaff.create("Ana")
    Saci::Cable.identify do |conn|
      found = conn.authenticated_user(:staff) { |id| ScopeStaff.find?(UUID.new(id)) }
      conn.reject_unauthorized_connection if found.nil?
      conn.set_identifier("current_staff", found.try(&.name))
    end
    begin
      scope_session do |app|
        expect_raises(Exception) do
          app.cable_client.subscribe("ScopeCableChannel", timeout: 300.milliseconds)
        end

        app.sign_in_as(staff, scope: :staff)
        app.sign_in_as(ScopeCitizen.new("c1"), scope: :citizen)
        client = app.cable_client
        begin
          identifier = client.subscribe("ScopeCableChannel")
          client.send_message(identifier, {ping: 1})
          reply = client.next_message
          until reply["message"]?
            reply = client.next_message
          end
          reply["message"]["staff"].as_s.should eq("Ana")
          reply["message"]["citizen"].as_s.should eq("c1")
        ensure
          client.close
        end

        staff.rotate!
        expect_raises(Exception) do
          app.cable_client.subscribe("ScopeCableChannel", timeout: 300.milliseconds)
        end
      end
    ensure
      Saci::Cable.reset_identify_hook!
    end
  end

  it "converts stored ids for user_finder lambdas of every id type" do
    uuid = UUID.random
    Saci::Auth.call_finder(->(id : UUID) { id }, uuid.to_s).should eq(uuid)
    Saci::Auth.call_finder(->(id : UUID) { id }, "42").should be_nil
    Saci::Auth.call_finder(->(id : Int64) { id }, "42").should eq(42_i64)
    Saci::Auth.call_finder(->(id : Int32) { id }, "x").should be_nil
    Saci::Auth.call_finder(->(id : String) { id }, "abc").should eq("abc")
    Saci::Auth.session_id(uuid).should eq(uuid.to_s)
    Saci::Auth.session_id(5_i64).should eq("5")
  end
end
