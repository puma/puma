# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/tmp_path"

require 'puma/state_file'

class TestStateFile < PumaTest
  include TmpPath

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

  def test_save_and_load_control_data_only
    state_path = tmp_path('.state')
    sf = Puma::StateFile.new
    sf.pid = 123456
    sf.control_url = 'tcp://127.0.0.1:9394'
    sf.control_data_only = true
    sf.save(state_path)

    assert_includes File.read(state_path), "control_data_only: true"

    loaded = Puma::StateFile.new
    loaded.load(state_path)
    assert_equal 123456, loaded.pid
    assert_equal 'true', loaded.control_data_only
  end

  def test_save_skips_control_data_only_when_nil
    state_path = tmp_path('.state')
    sf = Puma::StateFile.new
    sf.pid = 123456
    sf.control_data_only = nil
    sf.save(state_path)

    refute_includes File.read(state_path), 'control_data_only'
  end
end
