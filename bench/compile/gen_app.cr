require "../../src/saci"
require "../../src/saci/cli/util"
require "../../src/saci/cli/new_command"
require "../../src/saci/cli/generate_command"

# Generates the representative compile-time benchmark app. Usage:
#   gen_app DIR [NAME]
GENERATORS = [
  ["model", "Account", "name:string", "bio:text", "age:integer", "score:float",
   "active:boolean", "born_at:datetime", "views:bigint"],
  ["controller", "Admin", "index", "show"],
  ["migration", "AddNicknameToAccounts", "nickname:string"],
  ["migration", "AddIndexToAccounts", "name", "--unique"],
  ["job", "Archive"],
  ["mailer", "Account"],
  ["channel", "Chat"],
  ["scaffold", "Product", "title:string", "price:integer"],
  ["model", "Order", "total:integer", "paid:boolean"],
  ["admin", "Order", "total:integer", "paid:boolean"],
  ["task", "reports:daily"],
  ["helper", "Format"],
  ["test", "Account"],
  ["integration_test", "Checkout"],
  ["system_test", "Checkout"],
  ["resource", "Comment", "body:text"],
  ["model", "Invoice", "number:string"],
  ["scaffold_controller", "Invoice", "number:string"],
  ["benchmark", "Search"],
  ["otp"],
]

dir = ARGV[0]? || raise "Usage: gen_app DIR [NAME]"
name = ARGV[1]? || "bench_app"
root = File.expand_path("../..", __DIR__)

raise "Directory #{dir} already exists" if Dir.exists?(dir)
Saci::CLI::New.create(name, dir: dir, saci_path: root, skip_shards: true, skip_git: true)
Dir.mkdir_p(File.join(dir, "lib"))
File.symlink(root, File.join(dir, "lib", "saci"))
%w(db sqlite3).each { |shard| File.symlink(File.join(root, "lib", shard), File.join(dir, "lib", shard)) }
Dir.cd(dir) do
  GENERATORS.each do |args|
    status = Saci::CLI::Generate.run(args + ["--force"])
    raise "generator #{args.join(" ")} failed" unless status == 0
  end
end
puts "generated #{dir}"
