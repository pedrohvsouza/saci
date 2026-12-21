require "spec"
require "../src/saci"

class AuthGuardUser
  getter id : Int64
  getter role : String

  @@store = {} of Int64 => AuthGuardUser

  def initialize(@id : Int64, @role : String)
  end

  def admin? : Bool
    @role == "admin"
  end

  def self.create(id : Int64, role : String) : AuthGuardUser
    user = new(id, role)
    @@store[id] = user
    user
  end

  def self.find?(id : Int64) : AuthGuardUser?
    @@store[id]?
  end

  def self.reset! : Nil
    @@store.clear
  end
end

class AuthGuardBaseController < Saci::Controller
  memoize_current_user AuthGuardUser, scope: :staff

  private def find_current_staff(id : Int64) : AuthGuardUser?
    AuthGuardUser.find?(id)
  end
end

class AuthGuardRolesController < AuthGuardBaseController
  require_login :staff, roles: %w[admin triage]

  def show
    render json: {ok: true, role: current_staff.try(&.role)}
  end
end

class AuthGuardPredicateController < AuthGuardBaseController
  require_login :staff, if: ->(user) { user.admin? }

  def show
    render json: {admin: true}
  end
end

class AuthGuardSessionsController < AuthGuardBaseController
  def new
    render json: {return_to: params["return_to"]?}
  end

  def create
    user = AuthGuardUser.find?(1_i64)
    if user
      login(user, :staff)
      redirect_to after_authentication_url(:staff)
    else
      render json: {error: "nope"}, status: :unauthorized
    end
  end
end

def auth_guard_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/staff/x", AuthGuardRolesController, :show
    r.get "/api/staff/x", AuthGuardRolesController, :show
    r.get "/staff/admin", AuthGuardPredicateController, :show
    r.get "/staff/login", AuthGuardSessionsController, :new
    r.post "/staff/login", AuthGuardSessionsController, :create
  end
end

describe "require_login role guard and return_to parameter" do
  before_each do
    Saci::Auth.reset!
    Saci::Auth.scope(:staff) do |c|
      c.return_to_param = true
      c.after_authentication_path = "/staff"
    end
    AuthGuardUser.reset!
    AuthGuardUser.create(1_i64, "viewer")
    AuthGuardUser.create(2_i64, "admin")
    AuthGuardUser.create(3_i64, "triage")
  end

  after_each do
    Saci::Auth.reset!
  end

  it "redirects anonymous visitors, forbids wrong roles with format-aware 403s and lets the right role pass" do
    Saci::TestSession.serve(auth_guard_router) do |app|
      anonymous = app.get("/staff/x")
      anonymous.status_code.should eq(302)
      anonymous.headers["Location"].should eq("/staff/login?return_to=%2Fstaff%2Fx")

      app.sign_in_as(AuthGuardUser.find?(1_i64).not_nil!, :staff)
      denied = app.get("/staff/x")
      denied.status_code.should eq(403)
      denied.headers["Content-Type"].should contain("text/plain")

      api = app.get("/api/staff/x")
      api.status_code.should eq(403)
      api.headers["Content-Type"].should contain("application/json")
      JSON.parse(api.body)["error"].as_s.should eq("Forbidden")

      json_accept = app.get("/staff/x", HTTP::Headers{"Accept" => "application/json"})
      json_accept.status_code.should eq(403)
      json_accept.headers["Content-Type"].should contain("application/json")

      app.get("/staff/admin").status_code.should eq(403)

      app.sign_out(:staff)
      app.sign_in_as(AuthGuardUser.find?(3_i64).not_nil!, :staff)
      triage = app.get("/staff/x")
      triage.status_code.should eq(200)
      JSON.parse(triage.body)["role"].as_s.should eq("triage")
      app.get("/staff/admin").status_code.should eq(403)

      app.sign_out(:staff)
      app.sign_in_as(AuthGuardUser.find?(2_i64).not_nil!, :staff)
      app.get("/staff/x").status_code.should eq(200)
      app.get("/staff/admin").status_code.should eq(200)
    end
  end

  it "puts return_to on the login redirect and ignores absolute or protocol-relative targets after login" do
    Saci::TestSession.serve(auth_guard_router) do |app|
      gate = app.get("/staff/x?y=1")
      gate.status_code.should eq(302)
      gate.headers["Location"].should eq("/staff/login?return_to=%2Fstaff%2Fx%3Fy%3D1")

      done = app.post("/staff/login?return_to=%2Fstaff%2Fx%3Fy%3D1")
      done.status_code.should eq(302)
      done.headers["Location"].should eq("/staff/x?y=1")
    end

    Saci::TestSession.serve(auth_guard_router) do |app|
      done = app.post("/staff/login?return_to=https%3A%2F%2Fevil.example%2Fx")
      done.status_code.should eq(302)
      done.headers["Location"].should eq("/staff")

      app.sign_out(:staff)
      relative = app.post("/staff/login?return_to=%2F%2Fevil.example%2Fx")
      relative.status_code.should eq(302)
      relative.headers["Location"].should eq("/staff")
    end
  end
end
