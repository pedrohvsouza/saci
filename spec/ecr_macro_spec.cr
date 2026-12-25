require "spec"
require "../src/saci/ecr_macro"

describe "Saci pure-macro ECR compiler" do
  it "handles text, expressions, control flow, whitespace trimming, escapes, comments, and case/when" do
    fixture = File.join("/tmp", "saci-ecr-macro-spec-#{Process.pid}.ecr")
    # Compile-time fixture lives alongside this spec in spec/fixtures.
    result = String.build do |io|
      title = "Saci & <Fast>"
      items = [1, 2, 3]
      kind = :two
      ::ECR.embed "spec/fixtures/ecr_macro_sample.ecr", io
    end

    result.should contain("<h1>Saci & <Fast></h1>")
    result.should contain("<p>1,2,3</p>")
    result.should contain("<%= literal %>")
    result.should contain("matched-two")
    result.should contain("a > b %> text")
    result.should_not contain("secret-comment")
    # `<%-` trims leading indentation on its line; `-%>` trims trailing newline.
    result.should contain("TRIMMED:\nOK\n")
  end
end
