#!/bin/sh
set -e

# Puma's suite opens a lot of sockets; governance/CONTRIBUTING.md recommends
# a file limit of 4000 or more.
ulimit -n 4000 || true
ulimit -n
ruby -v
ragel --version | head -1
gem install --no-document bundler
bundle install --jobs 4
bundle exec rake compile
rc=0
test/runner --verbose || rc=$?
# Integration servers are spawned with IO.popen and, with the
# default merge_err: false, inherit this session's stderr (see
# test/helpers/integration.rb). One that outlives the suite holds
# that descriptor open, the ssh command never returns, and the job
# then idles until it times out with every test already passed.
pkill -f 'bin/puma' 2>/dev/null || true
exit $rc
