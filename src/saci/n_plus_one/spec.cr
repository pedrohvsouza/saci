require "spec"
require "../n_plus_one"

module Saci::NPlusOne
  @@spec_mode = false

  # Fails every example that triggers a detection, with the warnings as
  # the failure message. Call once from `spec_helper.cr`:
  #
  # ```
  # require "saci/n_plus_one/spec"
  # Saci::NPlusOne.fail_examples!
  # ```
  def self.fail_examples!(enabled : Bool = true) : Nil
    enable!(raise_errors: false, log: false) if enabled
    @@spec_mode = enabled
  end

  def self.fail_examples? : Bool
    @@spec_mode
  end

  # :nodoc:
  def self.check_example(description : String, file : String, line : Int32, & : -> _) : Nil
    warnings = track("spec #{description}", raise_errors: false) { yield }
    return if warnings.empty?
    raise Spec::AssertionFailed.new(Detected.new(warnings).message.not_nil!, file, line)
  end
end

module Spec
  class Example
    private def internal_run(start, block)
      if Saci::NPlusOne.fail_examples?
        wrapped = -> { Saci::NPlusOne.check_example(description, file, line) { block.call }; nil }
        previous_def(start, wrapped)
      else
        previous_def
      end
    end
  end
end
