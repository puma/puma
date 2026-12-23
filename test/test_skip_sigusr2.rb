# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

class TestSkipSigusr2 < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_sigusr2_handler_not_installed
    skip_unless_signal_exist? :TERM
    skip_unless_signal_exist? :USR2

    with_puma_server(
      env: { "PUMA_SKIP_SIGUSR2" => "true" },
      rackup_source: "run ->(_env) { [200, {}, [Signal.trap('SIGUSR2', 'IGNORE').to_s]] }\n"
    ) do |server|
      response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, response.status
      assert_equal "DEFAULT", response.body
    end
  end
end
