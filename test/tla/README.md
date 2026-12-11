# Thread pool model checks

```sh
ruby test/tla/check_drift.rb
ruby test/tla/check_models.rb # tla-rs on PATH
TLA_CHECKER=tlc TLA2TOOLS_JAR=/path/to/tla2tools.jar ruby test/tla/check_models.rb
```

`models/*.cfg` defines the bounded checks. An `XFAIL` must match the property and issue entry in `known_violations.json`; an unexpected pass fails CI. To see the counterexample for one check:

```sh
tla-rs --deadlock --config test/tla/models/accept_loop_wakes.cfg test/tla/ThreadPool.tla
```

`modeled_code.json` records coverage and fingerprints. After syncing a changed Ruby method with its TLA+ operator, run `ruby test/tla/check_drift.rb --update`.
