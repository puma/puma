# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

class TestURLMap < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  # Verify Puma's built-in URLMap fallback works when the app bundle omits `rack`.
  def test_basic_url_mapping
    skip_if :jruby

    Dir.mktmpdir("puma_url_map_") do |dir|
      gemfile = File.join(dir, "Gemfile")
      File.write(gemfile, "gem \"puma\", path: #{PROJECT_ROOT.inspect}\n")
      File.write(File.join(dir, "config.ru"), <<~'RUBY')
        map "/ok" do
          run ->(_env) {
            if Object.const_defined?(:Rack) && ::Rack.const_defined?(:URLMap)
              [200, {}, ["::Rack::URLMap is loaded"]]
            else
              [200, {}, ["OK"]]
            end
          }
        end
      RUBY

      with_puma_server(chdir: dir, env: { "BUNDLE_GEMFILE" => gemfile }) do |server|
        # Puma 6.2.2 and below will time out here with Ruby v3.3
        # see https://github.com/puma/puma/pull/3165
        response = server.request("GET /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n", timeout: 2)
        assert_equal 200, response.status
        assert_equal "OK", response.body
      end
    end
  end
end
