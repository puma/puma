# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/tmp_path"

require 'psych'
require 'puma/state_file'

class TestStateFile < PumaTest
  include TmpPath

  def test_load_legacy_unquoted_strings
    path = tmp_path('.state')
    %w[0123 1234 1.50].each do |token|
      File.write path, "control_auth_token: #{token}\ncontrol_url: 1234\nrunning_from: 1.50\n"
      state = Puma::StateFile.new
      state.load(path)
      assert_equal token, state.control_auth_token
      assert_equal '1234', state.control_url
      assert_equal '1.50', state.running_from
    end
  end

  def test_round_trip_with_puma_and_psych
    path = tmp_path('.state')
    state = Puma::StateFile.new
    state.pid = 123
    state.control_data_only = 1
    state.running_from = '/app/"quoted" path'
    state.control_url = 'unix:///tmp/puma.sock'

    (%w[0123 1234 1.50 a1b2 true null 1e10] + ["a\\b\"c\nd"]).each do |token|
      state.control_auth_token = token
      state.save(path)

      loaded = Puma::StateFile.new
      loaded.load(path)
      yaml = Psych.load_file(path)
      Puma::StateFile::ALLOWED_FIELDS.each do |key|
        assert_equal state.public_send(key), loaded.public_send(key)
        assert_equal state.public_send(key), yaml[key]
      end
    end
  end

  def test_load_empty_value_as_nil
    state_path = tmp_path('.state')
    File.write state_path, <<-STATE
---
pid: 123456
control_url:
control_auth_token:
running_from: "/path/to/app"
    STATE

    sf = Puma::StateFile.new
    sf.load(state_path)
    assert_equal 123456, sf.pid
    assert_equal '/path/to/app', sf.running_from
    assert_nil sf.control_url
    assert_nil sf.control_auth_token

  end
end
