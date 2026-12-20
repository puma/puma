# Thread pool model checks

```sh
ruby test/tla/check_drift.rb
ruby test/tla/check_models.rb    # tla-rs on PATH
ruby test/tla/check_mutations.rb # verify properties kill injected bugs
TLA_CHECKER=tlc TLA2TOOLS_JAR=/path/to/tla2tools.jar ruby test/tla/check_models.rb
```

`models/*.cfg` defines bounded configuration families covering normal operation, elasticity, lifecycle, failure recovery, forced shutdown, out-of-band hook synchronization, and combined safety. An `XFAIL` must match the property and issue/note entry in `known_violations.json`; an unexpected pass fails CI. To see the counterexample for one check:

```sh
tla-rs --deadlock --config test/tla/models/shutdown_io.cfg test/tla/ThreadPool.tla
```

`modeled_code.json` is the coverage and drift manifest, mapping each modeled Ruby method to its TLA+ operators, properties, exercising configs, abstractions, and source fingerprint. After syncing a changed Ruby method with its TLA+ operator, run `ruby test/tla/check_drift.rb --update`.
