# Async vs Threaded Benchmark in Swift

This app implements the same workload in two ways:

1. Threaded model using GCD + semaphore + lock + blocking `usleep`
2. Async model using `TaskGroup` + non-blocking `Task.sleep`

The benchmark runs both models over multiple rounds and reports:

- average/best/worst runtime
- throughput (jobs/sec)
- estimated blocked-thread time
- estimated thread-blocking ratio
- speedup and throughput gain

## Why the threaded model has disadvantages

- Blocking waits park worker threads, reducing useful throughput under load.
- Manual synchronization (locks/semaphores) adds complexity and contention risk.
- Higher concurrency typically increases scheduler pressure and context switching.

## Why async is usually better here

- `Task.sleep` suspends the task instead of blocking a thread.
- Swift structured concurrency (`TaskGroup`) simplifies coordination.
- For mixed CPU + waiting workloads, this often improves throughput and lowers wall-clock time.

## Run

```bash
swift run
```

Run with custom benchmark parameters:

```bash
swift run AsyncSwiftFirst --jobs 5000 --rounds 8 --wait-us 4000
```

Available flags:

- `--jobs <int>`: number of work items per round
- `--rounds <int>`: number of benchmark rounds
- `--wait-us <int>`: per-job wait time in microseconds
- `-h`, `--help`: print usage

The program prints both result sets and a conclusion.

## Notes about proving async is faster

This benchmark intentionally uses many short waits to model I/O-like behavior. In that type of workload, async should be faster and more efficient because it avoids parking threads during waits.

If your machine does not show async faster in one run (rare due to noise), increase:

- `jobs`
- `waitMicrosecondsPerJob`

in `Sources/AsyncSwiftFirst/AsyncSwiftFirst.swift`.
