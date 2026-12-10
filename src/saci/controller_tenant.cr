require "./tenant"

module Saci
  class Controller
    # Sets `Saci::Tenant.current` for each request from the block's value
    # (a tenant id or a record), before every other filter. A nil value
    # leaves the request without a tenant, so tenant models raise
    # `Saci::Tenant::NoTenantSet`.
    #
    # ```
    # class ApplicationController < Saci::Controller
    #   set_current_tenant_by { request.headers["X-Municipality"]? }
    # end
    #
    # set_current_tenant_by(except: [:health]) { Municipality.find_by(slug: params["city"]?) }
    # ```
    #
    # The router clears the tenant when the request ends.
    macro set_current_tenant_by(only = nil, except = nil, &block)
      {% unless block %}
        {% raise "set_current_tenant_by needs a block: set_current_tenant_by { ... }" %}
      {% end %}
      prepend_before_action(only: {{only}}, except: {{except}}) do
        %tenant = begin
          {{block.body}}
        end
        set_current_tenant(%tenant) unless %tenant.nil?
        nil
      end
    end

    def set_current_tenant(tenant) : Nil
      Saci::Tenant.current = tenant
      nil
    end

    def current_tenant : Saci::Tenant::Id?
      Saci::Tenant.current?
    end
  end
end
