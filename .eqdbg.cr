require "json"
require "file_utils"
require "./src/plugins/prelude"
entry = %(on_action "run" do |payload|
  payload["x"]
end)
program = ::Sebas::Plugins::Prelude.compose(entry)
FileUtils.mkdir_p("/private/tmp/sebas-25/.eq")
File.write("/private/tmp/sebas-25/.eq/prog.rb", program)
File.write("/private/tmp/sebas-25/.eq/shim.rb", %(def sebas_read\n  $stdin.gets\nend\n\ndef sebas_print(s)\n  $stdout.puts s\nend\n))
puts "ready"
