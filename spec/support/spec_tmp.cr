require "spec"
require "file_utils"

SPEC_TMP = ENV["SACI_SPEC_TMP"]? || File.join(Dir.tempdir, "saci-spec-#{Process.pid}")
Dir.mkdir_p(SPEC_TMP)
Spec.after_suite { FileUtils.rm_rf(SPEC_TMP) unless ENV["SACI_SPEC_TMP"]? }
