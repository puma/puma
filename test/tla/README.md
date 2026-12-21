# TLA+ model checks

```sh
ruby test/tla/check_drift.rb
ruby test/tla/check_models.rb    # tla-rs on PATH
ruby test/tla/check_mutations.rb # verify properties kill injected bugs
TLA_CHECKER=tlc TLA2TOOLS_JAR=/path/to/tla2tools.jar ruby test/tla/check_models.rb
```

Specifications:
- `ThreadPool.tla`: thread pool scheduling, capacity accounting, elasticity, trim, reap, OOB hooks, and forced shutdown.
- `ClientLifecycle.tla`: `Puma::Client` ownership, handoff, buffer/socket lifecycle, keep-alive requeue, reactor queuing, and `Server -> Reactor -> ThreadPool` shutdown ordering.

`models/*.cfg` defines bounded configuration families (defaulting to `ThreadPool.tla`, or targeting another spec via a `\* SPEC: <file>.tla` header). An `XFAIL` must match the property and issue/note entry in `known_violations.json`; an unexpected pass fails CI. To see the counterexample for one check:

```sh
tla-rs --deadlock --config test/tla/models/client_keepalive_buffer.cfg test/tla/ClientLifecycle.tla
```

`modeled_code.json` is the coverage and drift manifest, mapping each modeled Ruby method to its TLA+ spec, operators, properties, exercising configs, abstractions, and source fingerprint. After syncing a changed Ruby method with its TLA+ operator, run `ruby test/tla/check_drift.rb --update`.
