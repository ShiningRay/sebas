path = "src/admin/commitment_admin.cr"
src = File.read(path)
src.gsub!("live = current.not_nil!", "live = current || raise ::Sebas::Platform::Store::StoreError.new(\"unknown commitment #{id}\")")
src.gsub!("{ |tr| transition_json(tr) }}.to_json}", "{ |transition| transition_json(transition) }}.to_json}")
File.write(path, src)

path2 = "src/admin/http/commitment_http.cr"
src2 = File.read(path2)
src2.sub!(<<-'OLD', <<-'NEW')
                    else
                      nil
                    end
          !handled.nil?
OLD
                    else
                      JSON::Any.new(false)
                    end
          handled == JSON::Any.new(true)
OLD
) if false
src2.gsub!("          handled = case {ctx.request.method, ctx.request.path}", "          handled : ::JSON::Any? = case {ctx.request.method, ctx.request.path}")
src2.gsub!("                    else\n                      nil\n                    end\n          !handled.nil?", "                    else\n                      nil\n                    end\n          handled = handled\n          !handled.nil?")
File.write(path2, src2)

path3 = "src/admin/http/commitment_http.cr"
src3 = File.read(path3)
src3.sub!(<<-'OLD', <<-'NEW')
          parsed.try(&.as_h?) ? parsed.not_nil! : ::JSON::Any.new(Hash(String, ::JSON::Any).new)
OLD
          parsed = parsed.try(&.as_h?) ? parsed : nil
          parsed || ::JSON::Any.new(Hash(String, ::JSON::Any).new)
OLD
File.write(path3, src3)
puts "ok"
