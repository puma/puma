# TLA+ model of the thread pool

`ThreadPool.tla` models `Puma::ThreadPool` and, with queue requests off, the accept loop in `Puma::Server#handle_servers`. A model checker explores every interleaving of threads for small pool sizes and checks the properties below.

## What it checks

| Model (`models/*.cfg`) | Property |
|---|---|
| `safety` | `@spawned` and `@waiting` match the threads, an idle thread is never an IO thread, and threads and requests stay within `max_threads + max_io_threads`. Auto-trim, `update_min_max` and spurious wakeups are on. |
| `safety_min_threads` | The same, with `min_threads 1` and two IO threads. |
| `queued_request_starts` | Every accepted request starts, while threads mark themselves as IO threads. |
| `accept_loop_wakes` | With queue requests off, the accept loop does not sleep while the pool has room. |
| `trim_keeps_queue_moving` | Every accepted request starts while auto-trim runs. |
| `accept_loop_admits_io_threads` | With queue requests off, the accept loop admits requests up to `max_threads` plus the IO thread allowance. |
| `resize_io_wakeup` | Raising `max` signals a sleeping accept loop when the new IO-aware limit has room. |
| `resize_zero_drain` | The last worker does not retire with a backlog when `max` is lowered to zero. |

A model with a line like `\* expect: AcceptLoopWakesWithRoom violated by #4304` records a known bug. The check passes while that property fails, and fails when it starts to hold, so the fix must also remove the line. The reference can also point to a counterexample below.

### Resize IO wakeup

Start at `max_threads = 1`, `max_io_threads = 1`, with one IO-marked worker and one normal worker both inside the app. The accept loop goes to sleep: two workers are busy and the admission limit is two. Raise `max_threads` to two. The new limit is three, but `update_min_max` tests `busy_threads < @max` (`2 < 2`) before broadcasting. A fresh `wait_until_not_full` returns immediately; the existing waiter needs some other wakeup. Neither worker is still in the middle of marking itself IO.

### Resize zero drain

Start at `max_threads = 1`, `max_io_threads = 1`. With one IO-marked worker, enqueue another item. This spawns a normal worker. Shrink to `(min, max) = (0, 0)` before the normal worker takes the item. At loop top, the normal worker is over the new limit and exits. The IO worker then finds that the normal count (zero) is not less than `@max` (also zero), so it exits **before** the last-worker guard in `trim_thread_if_requested`. The result is `spawned = 0, todo = 1`. The action constraint requires a backlog at the time of the shrink; this isn't a request arriving after the pool was disabled.

## What it does not check

Pool sizes above the ones in `models/*.cfg`, out-of-band hooks, reaping dead threads, shutdown, and queue requests on (the accept loop never waits on the pool then). `modeled_code.json` lists each method of `lib/puma/thread_pool.rb` as modeled or not, with a reason.

## Keeping it in sync

`check_drift.rb` fingerprints the Ruby that the model copies. CI fails when:

- a fingerprinted method changes (comments and blank lines are ignored), or
- `lib/puma/thread_pool.rb` gains a method that `modeled_code.json` does not list.

When you change one of those methods:

1. Update the TLA+ operators that the failure lists.
2. Run the models.
3. Refresh the fingerprints with `ruby test/tla/check_drift.rb --update`.

## Running it

```sh
ruby test/tla/check_drift.rb
ruby test/tla/check_models.rb                                     # needs tla-rs on PATH
TLA_CHECKER=tlc TLA2TOOLS_JAR=tla2tools.jar ruby test/tla/check_models.rb
```

[tla-rs](https://github.com/bbcvc/tla-rs/releases) is one native binary. [TLC](https://github.com/tlaplus/tlaplus/releases) needs Java. CI runs both and pins the versions in `.github/workflows/tla.yml`. To run one model by hand:

```sh
tla-rs --deadlock --config test/tla/models/safety.cfg test/tla/ThreadPool.tla
```
