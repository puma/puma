# frozen_string_literal: true

require_relative "../../test/categories"

index = Integer(ENV.fetch("BUILDKITE_PARALLEL_JOB"))
count = Integer(ENV.fetch("BUILDKITE_PARALLEL_JOB_COUNT"))

# Deal out the slow suites first so adding a file can't put them all on one shard.
all = PumaTestCategories.all_test_basenames
slow = %w[
  test_integration_cluster.rb
  test_worker_gem_independence.rb
  test_puma_server_ssl_key_update.rb
  test_puma_server.rb
]
ordered = (slow & all) + (all - slow)
files = ordered.each_slice(count).filter_map { |slice| slice[index] }
abort "Empty shard #{index + 1}/#{count}" if files.empty?

warn "Running shard #{index + 1}/#{count} (#{files.size} files)"
exec RbConfig.ruby, "test/runner", "--verbose", files.join(File::PATH_SEPARATOR)
