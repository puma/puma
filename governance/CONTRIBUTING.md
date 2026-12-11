# Contributing to Puma

By participating in this project, you agree to follow the [code of conduct].

[code of conduct]: https://github.com/puma/puma/blob/main/governance/CODE_OF_CONDUCT.md

There are lots of ways to contribute to Puma. Some examples include:

* weighing in on [issues that need a decision]
* creating a [bug report] (with [reproduction steps]) or [feature request]
* reviewing [pull requests] and testing the changes locally on your machine
* writing or editing [documentation]
* becoming an [approved contributor]

[bug report]: https://github.com/puma/puma/issues/new?template=bug_report.md
[feature request]: https://github.com/puma/puma/issues/new?template=feature_request.md
[issues that need a decision]: https://github.com/puma/puma/issues?q=is%3Aopen+is%3Aissue+label%3Aneeds-decision
[ready]: https://github.com/puma/puma/issues?q=is%3Aopen+is%3Aissue+label%3Aready
[pull requests]: https://github.com/puma/puma/pulls
[documentation]: https://github.com/puma/puma/tree/main/docs
[reproduction steps]: https://github.com/puma/puma/blob/main/governance/CONTRIBUTING.md#reproduction-steps
[approved contributor]: https://github.com/puma/puma/blob/ec0de7a6b189a3c417d02d486d410938d7b1f6b6/.github/APPROVED_CONTRIBUTORS

Newbies welcome! We would be happy to help you make your first contribution to a F/OSS project.

## Setup

Any questions about contributing may be asked in our [Discussions](https://github.com/puma/puma/discussions).

**If you're nervous, get stuck, need help, or want to know where to start and where you can help**, please don't hesitate to [book 30 minutes with maintainer @nateberkopec here](https://savvycal.com/nateberkopec/puma). He is happy to help!

#### Compile the native extensions

You will need to install [ragel] to generate Puma's extension code.

To run Puma locally, you must compile the native extension. Running the `test` rake task does this automatically, but you may need to manually run the compile command if you want to run Puma and haven't run the tests yet:

Ubuntu, macOS, etc:
```sh
bundle exec rake compile
```

Windows:
```sh
bundle exec rake -rdevkit compile
```

#### Run your local Puma

Now, you should be able to run Puma locally:

```sh
bundle exec bin/puma test/rackup/hello.ru
# -or-
bundle exec ruby -Ilib bin/puma test/rackup/hello.ru
```

Alternatively, you can reference your local copy in a project's `Gemfile`:

```ruby
gem "puma", path: "/path/to/local/puma"
```

See the [Bundler docs](https://bundler.io/man/gemfile.5.html#PATH) for more details.

[ragel]: https://www.colm.net/open-source/ragel/

## Running tests

To run rubocop + tests:

```sh
bundle exec rake
```

To run the test suite only:
```sh
bundle exec rake test
```

Integration tests spawn a Puma process. Unit tests call Puma in-process
(including in-process servers that bind a port). Classification follows the
existing `TestIntegration` helper (see `test/categories.rb`).

To run only the in-process (unit) tests:
```sh
bundle exec rake test:unit
# or
test/runner --unit
```

To run only the process-spawn (integration) tests:
```sh
bundle exec rake test:integration
# or
test/runner --integration
```

To run a single test file:
```sh
bundle exec ruby test/test_binder.rb
```

You can also run tests with [`m`](https://github.com/qrush/m):
```sh
bundle exec m test/test_binder.rb
```

To run a single test:
```sh
bundle exec m test/test_binder.rb:37
```

To run a single test with 5 seconds as the test case timeout:
```sh
TEST_CASE_TIMEOUT=5 bundle exec m test/test_binder.rb:37
```

If you would like more information about extension building, SSL versions, your local Ruby version, and more, use the PUMA_TEST_DEBUG env variable:

```sh
PUMA_TEST_DEBUG=1 bundle exec rake test
```

Puma also has a helper file for running tests, see the comments at the top of the `test/runner` file.  Example:
```
test/runner -v test_puma_server.rb
```

#### Local CI

If you're interested in seeing if CI will pass or fail without _actually_ running CI, you can use the `local-ci` utility.

`test/local-ci` runs the Linux jobs from `.github/workflows/tests.yml` in Docker, on the same Ruby builds that CI uses. It needs Ruby, git, and Docker. Your uncommitted changes are included.

```sh
test/local-ci                       # quick set: 3.0, newest, head, jruby, truffleruby
```

#### File limits

Puma's test suite opens up a lot of sockets. This may exceed the default limit of your operating system. If your file limits are low, you may experience "too many open files" errors when running the Puma test suite.

```
# check your file limit
ulimit -S -n

# change file limit for the current session
ulimit -S -n <value>
```

We find that values of 4000 or more work well. [Learn more about your file limits and how to change them here.](https://wilsonmar.github.io/maximum-limits/)

## How to contribute

Puma could use your help in several areas!

**Your human braincells to help us decide what to do next:** In this day and age, we don't need you to open Claude, prompt "open PR for issue X" and submit that to us. We can do that ourselves, thank you! What we _do_ need is for you to help us decide what the correct behavior is, help us clarify the next action on open issues, and basically help us decide "what Puma should be". We _don't_ need your agent or your tokens.

**Report bugs with minimal reproducible examples**: One of the most valuable things you can do is to report your actual experiences with Puma. Giving us a bug report about something you encountered really, really helps. A bug report needs [reproduction steps](#reproduction-steps) to be actionable. Reports without one will be closed, and you're welcome to reopen once you have a repro.

**Weigh in on open questions**: Every open issue is in one of three states:

* [`needs-decision`][issues that need a decision]: we haven't decided what Puma should do yet. We really want your (human) input here! Read the thread and add your use case, what you'd expect Puma to do, or tradeoffs we missed. There are no wrong answers.
* [`ready`][ready]: a maintainer has decided the next step is clear enough that the right pull request is obvious. These are ready to be implemented.
* No label: a maintainer hasn't triaged it yet.

Only maintainers apply `ready`.

**First-time PR contributors:** Every pull request in Puma (except docs-only changes under `docs/`) must reference an issue labeled `ready`. If you haven't had a pull request merged into Puma before, please start by commenting on the issue (or opening a new one) to briefly explain the problem and your proposed approach. A maintainer will approve your account to open pull requests (via `/approve`), after which you can open your PR. Unapproved first-time PRs and PRs without a linked `ready` issue are automatically closed.

**New to systems programming? That's ok!** Puma deals with concepts you may not have been familiar with before, like sockets, TCP, UDP, SSL, and Threads. That's ok! You can learn by contributing. Also, see the "Bibliography" section at the end of this document.

**Code review**: Take a look at open pull requests and offer your feedback. Code review is not just for maintainers. We need your help and eyeballs!

## Reproduction steps

Reproducing a bug helps identify the root cause of that bug so it can be fixed.

To get started, create a rackup file and config file and then run your test app
with:
```sh
bundle exec puma -C <path/to/config.rb> <path/to/rackup.ru>
```

For example, using a test rack app ([`test/rackup/hello.ru`][rackup]) and a
test config file ([`test/config/settings.rb`][config]):
```sh
bundle exec puma -C test/config/settings.rb test/rackup/hello.ru
```

There is also a Dockerfile available for reproducing Linux-specific issues:
```sh
docker build -f tools/Dockerfile -t puma .
docker run -p 9292:9292 -it puma
```

[rackup]: https://github.com/puma/puma/blob/main/test/rackup/hello.ru
[config]: https://github.com/puma/puma/blob/main/test/config/settings.rb

## Pull requests

All pull requests (except from maintainers or docs-only changes under `docs/`) must reference an issue labeled [`ready`][ready] (e.g., `Fixes #123`) in the PR description. If the issue is still `needs-decision`, help settle it on the issue first. If you are a first-time PR contributor, comment on the relevant issue first so a maintainer can approve your account to open PRs (`.github/APPROVED_CONTRIBUTORS`). PRs from unapproved accounts or without a linked `ready` issue are automatically closed by CI.

If you use AI tools to assist with a pull request, you are still fully responsible for the submission: disclose any AI assistance in the PR description, verify the changes and tests yourself, and be able to explain your code and respond to review feedback in your own words.

There's no need to update a changelog; release notes are published on [GitHub Releases](https://github.com/puma/puma/releases) [when a new release is made](RELEASING.md).

If changes are suggested, and you agree with them, please use a separate commit
for them.  We can always squash commits when merging.

## Pull requests - bug fixes

If your PR is a 'bug fix', please consider having it be at least two commits.

The first commit(s) should be the tests, which should fail when run on main.
The second set of commits (maybe a single one) should be the fixes.

This allows maintainers to check out the tests commit and run them, verifying that
the bug exists.

## Backports

Puma does not have a backport "policy" - maintainers will not consistently backport bugfixes to previous minor or major versions (we do treat security differently, see [`SECURITY.md`](SECURITY.md)).

## Join the community

If you're looking to contribute to Puma, please join us in [Discussions](https://github.com/puma/puma/discussions).

We govern this project according to the process in [GOVERNANCE.md](./GOVERNANCE.md).

## Bibliography/Reading

Puma can be a bit intimidating for your first contribution because there are a lot of concepts here that you've probably never had to think about before - Rack, sockets, forking, threads etc. Here are some helpful links for learning more about things related to Puma:

* [Puma's Architecture docs](https://github.com/puma/puma/blob/main/docs/architecture.md)
* [The Rack specification](https://github.com/rack/rack/blob/main/SPEC.rdoc)
* [Working with...](https://workingwithruby.com/) "Working With" is an excellent (and now free) Ruby book series about working with Threads, TCP and Unix Sockets.
* The Ruby docs for IO.pipe, TCPServer/Socket.
* [nio4r documentation](https://github.com/socketry/nio4r/wiki/Getting-Started)
