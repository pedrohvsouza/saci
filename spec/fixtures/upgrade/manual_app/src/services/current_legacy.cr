module CurrentLegacy
  def self.install
    Saci::CurrentAttributes.register_capture { nil }
    Saci::CurrentAttributes.register("Current") { nil }
    Saci::CurrentAttributes.reset_for("Current")
    Saci::CurrentAttributes.reset_everything!
  end
end
