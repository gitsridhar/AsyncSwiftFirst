import Dispatch
import Foundation

struct BenchmarkConfig {
    let jobs: Int
    let rounds: Int
    let maxThreadWorkers: Int
    let waitMicrosecondsPerJob: UInt32
    let cpuIterationsPerJob: Int

    static let `default` = BenchmarkConfig(
        jobs: 2_000,
        rounds: 5,
        maxThreadWorkers: max(2, ProcessInfo.processInfo.activeProcessorCount),
        waitMicrosecondsPerJob: 2_000,
        cpuIterationsPerJob: 500
    )

    func withOverrides(jobs: Int?, rounds: Int?, waitMicrosecondsPerJob: UInt32?) -> BenchmarkConfig {
        BenchmarkConfig(
            jobs: jobs ?? self.jobs,
            rounds: rounds ?? self.rounds,
            maxThreadWorkers: self.maxThreadWorkers,
            waitMicrosecondsPerJob: waitMicrosecondsPerJob ?? self.waitMicrosecondsPerJob,
            cpuIterationsPerJob: self.cpuIterationsPerJob
        )
    }
}

struct CLIOptions {
    let jobs: Int?
    let rounds: Int?
    let waitMicrosecondsPerJob: UInt32?

    enum ParseResult {
        case success(CLIOptions)
        case failure(String)
    }

    static func parse(arguments: [String]) -> ParseResult {
        var jobs: Int?
        var rounds: Int?
        var waitMicrosecondsPerJob: UInt32?

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                return .failure(usage)
            case "--jobs":
                guard let value = readValue(arguments: arguments, flag: arg, index: &index) else {
                    return .failure("Missing value for \(arg).\n\n\(usage)")
                }
                guard let parsed = Int(value), parsed > 0 else {
                    return .failure("Invalid --jobs value '\(value)'. Must be a positive integer.")
                }
                jobs = parsed
            case "--rounds":
                guard let value = readValue(arguments: arguments, flag: arg, index: &index) else {
                    return .failure("Missing value for \(arg).\n\n\(usage)")
                }
                guard let parsed = Int(value), parsed > 0 else {
                    return .failure("Invalid --rounds value '\(value)'. Must be a positive integer.")
                }
                rounds = parsed
            case "--wait-us":
                guard let value = readValue(arguments: arguments, flag: arg, index: &index) else {
                    return .failure("Missing value for \(arg).\n\n\(usage)")
                }
                guard let parsed = UInt32(value), parsed > 0 else {
                    return .failure("Invalid --wait-us value '\(value)'. Must be a positive integer (microseconds).")
                }
                waitMicrosecondsPerJob = parsed
            default:
                return .failure("Unknown argument: \(arg).\n\n\(usage)")
            }
            index += 1
        }

        return .success(CLIOptions(jobs: jobs, rounds: rounds, waitMicrosecondsPerJob: waitMicrosecondsPerJob))
    }

    private static func readValue(arguments: [String], flag: String, index: inout Int) -> String? {
        let next = index + 1
        guard next < arguments.count else { return nil }
        let value = arguments[next]
        guard !value.hasPrefix("--") else { return nil }
        index = next
        return value
    }

    static var usage: String {
        """
        Usage:
          swift run AsyncSwiftFirst [--jobs <int>] [--rounds <int>] [--wait-us <int>]

        Flags:
          --jobs <int>      Number of work items per round (default: 2000)
          --rounds <int>    Number of benchmark rounds (default: 5)
          --wait-us <int>   Per-job wait duration in microseconds (default: 2000)
          -h, --help        Show this help text
        """
    }
}

struct BenchmarkResult {
    let modelName: String
    let roundTimesMs: [Double]
    let checksum: Int
    let jobs: Int
    let waitMicrosecondsPerJob: UInt32
    let maxThreadWorkers: Int?
    let parksThreadsWhileWaiting: Bool

    var averageMs: Double {
        roundTimesMs.reduce(0, +) / Double(roundTimesMs.count)
    }

    var bestMs: Double {
        roundTimesMs.min() ?? 0
    }

    var worstMs: Double {
        roundTimesMs.max() ?? 0
    }

    var throughputJobsPerSecond: Double {
        guard averageMs > 0 else { return 0 }
        return Double(jobs) / (averageMs / 1_000)
    }

    var estimatedBlockedThreadSeconds: Double {
        guard parksThreadsWhileWaiting else { return 0 }
        // Blocking model approximation: each job parks one thread during waiting.
        let totalWaitMicros = UInt64(jobs) * UInt64(waitMicrosecondsPerJob)
        return Double(totalWaitMicros) / 1_000_000
    }

    var estimatedThreadBlockingRatio: Double {
        guard let workers = maxThreadWorkers, averageMs > 0 else { return 0 }
        let availableThreadSeconds = (averageMs / 1_000) * Double(workers)
        guard availableThreadSeconds > 0 else { return 0 }
        return min(1, estimatedBlockedThreadSeconds / availableThreadSeconds)
    }
}

enum Workload {
    static func doCpuWork(jobIndex: Int, iterations: Int) -> Int {
        var value = jobIndex &+ 1
        for _ in 0..<iterations {
            value = (value &* 1_664_525 &+ 1_013_904_223) & 0x7fffffff
        }
        return value
    }
}

final class LockedAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func add(_ amount: Int) {
        lock.lock()
        value &+= amount
        lock.unlock()
    }

    func get() -> Int {
        lock.lock()
        let snapshot = value
        lock.unlock()
        return snapshot
    }
}

@main
struct AsyncSwiftFirst {
    static func main() async {
        let parseResult = CLIOptions.parse(arguments: Array(CommandLine.arguments.dropFirst()))
        let options: CLIOptions

        switch parseResult {
        case .success(let parsed):
            options = parsed
        case .failure(let message):
            print(message)
            return
        }

        let config = BenchmarkConfig.default.withOverrides(
            jobs: options.jobs,
            rounds: options.rounds,
            waitMicrosecondsPerJob: options.waitMicrosecondsPerJob
        )

        print("Multithreading vs Async/Await Benchmark (Swift)")
        print("Jobs: \(config.jobs), rounds: \(config.rounds), wait/job: \(config.waitMicrosecondsPerJob)us, cpu iterations/job: \(config.cpuIterationsPerJob)")
        print("Thread worker cap: \(config.maxThreadWorkers)")
        print("")

        // Warm-up to reduce first-run noise.
        _ = threadedImplementation(config: config)
        _ = await asyncImplementation(config: config)

        let threadedResult = runThreadedBenchmark(config: config)
        let asyncResult = await runAsyncBenchmark(config: config)

        printResultTable(threaded: threadedResult, asyncResult: asyncResult)
        printDisadvantagesAndConclusion(threaded: threadedResult, asyncResult: asyncResult)
    }

    static func runThreadedBenchmark(config: BenchmarkConfig) -> BenchmarkResult {
        var timesMs: [Double] = []
        var checksum = 0

        for _ in 0..<config.rounds {
            let start = DispatchTime.now().uptimeNanoseconds
            checksum = threadedImplementation(config: config)
            let end = DispatchTime.now().uptimeNanoseconds
            let elapsedMs = Double(end - start) / 1_000_000
            timesMs.append(elapsedMs)
        }

        return BenchmarkResult(
            modelName: "Threads (GCD + blocking)",
            roundTimesMs: timesMs,
            checksum: checksum,
            jobs: config.jobs,
            waitMicrosecondsPerJob: config.waitMicrosecondsPerJob,
            maxThreadWorkers: config.maxThreadWorkers,
            parksThreadsWhileWaiting: true
        )
    }

    static func runAsyncBenchmark(config: BenchmarkConfig) async -> BenchmarkResult {
        var timesMs: [Double] = []
        var checksum = 0

        for _ in 0..<config.rounds {
            let start = DispatchTime.now().uptimeNanoseconds
            checksum = await asyncImplementation(config: config)
            let end = DispatchTime.now().uptimeNanoseconds
            let elapsedMs = Double(end - start) / 1_000_000
            timesMs.append(elapsedMs)
        }

        return BenchmarkResult(
            modelName: "Async/Await (TaskGroup + suspension)",
            roundTimesMs: timesMs,
            checksum: checksum,
            jobs: config.jobs,
            waitMicrosecondsPerJob: config.waitMicrosecondsPerJob,
            maxThreadWorkers: nil,
            parksThreadsWhileWaiting: false
        )
    }

    static func threadedImplementation(config: BenchmarkConfig) -> Int {
        let queue = DispatchQueue.global(qos: .userInitiated)
        let group = DispatchGroup()
        let semaphore = DispatchSemaphore(value: config.maxThreadWorkers)
        let accumulator = LockedAccumulator()

        for i in 0..<config.jobs {
            semaphore.wait()
            group.enter()
            queue.async {
                let partial = Workload.doCpuWork(jobIndex: i, iterations: config.cpuIterationsPerJob)
                usleep(config.waitMicrosecondsPerJob)
                accumulator.add(partial)

                semaphore.signal()
                group.leave()
            }
        }

        group.wait()
        return accumulator.get()
    }

    static func asyncImplementation(config: BenchmarkConfig) async -> Int {
        await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for i in 0..<config.jobs {
                group.addTask {
                    let partial = Workload.doCpuWork(jobIndex: i, iterations: config.cpuIterationsPerJob)
                    try? await Task.sleep(nanoseconds: UInt64(config.waitMicrosecondsPerJob) * 1_000)
                    return partial
                }
            }

            var checksum = 0
            for await partial in group {
                checksum &+= partial
            }
            return checksum
        }
    }

    static func printResultTable(threaded: BenchmarkResult, asyncResult: BenchmarkResult) {
        print("== Benchmark Results ==")
        print("\(threaded.modelName)")
        print("  avg: \(formatMs(threaded.averageMs)) ms | best: \(formatMs(threaded.bestMs)) ms | worst: \(formatMs(threaded.worstMs)) ms")
        print("  throughput: \(formatFloat(threaded.throughputJobsPerSecond)) jobs/s")
        print("  estimated blocked-thread time: \(formatFloat(threaded.estimatedBlockedThreadSeconds)) s")
        print("  estimated thread blocking ratio: \(formatPercent(threaded.estimatedThreadBlockingRatio))")
        print("\(asyncResult.modelName)")
        print("  avg: \(formatMs(asyncResult.averageMs)) ms | best: \(formatMs(asyncResult.bestMs)) ms | worst: \(formatMs(asyncResult.worstMs)) ms")
        print("  throughput: \(formatFloat(asyncResult.throughputJobsPerSecond)) jobs/s")
        print("  estimated blocked-thread time: \(formatFloat(asyncResult.estimatedBlockedThreadSeconds)) s (suspends tasks instead of parking worker threads)")
        print("  estimated thread blocking ratio: \(formatPercent(asyncResult.estimatedThreadBlockingRatio))")

        let speedup = threaded.averageMs / max(asyncResult.averageMs, 0.0001)
        let throughputGain = asyncResult.throughputJobsPerSecond / max(threaded.throughputJobsPerSecond, 0.0001)

        print("")
        print("Speedup (threaded/async): \(formatFloat(speedup))x")
        print("Throughput gain (async/threaded): \(formatFloat(throughputGain))x")
        print("Checksums equal: \(threaded.checksum == asyncResult.checksum ? "yes" : "no")")
        print("")
    }

    static func printDisadvantagesAndConclusion(threaded: BenchmarkResult, asyncResult: BenchmarkResult) {
        print("== Threaded Model Disadvantages ==")
        print("1. Threads are parked during waits (blocking sleep), reducing useful parallelism.")
        print("2. Requires explicit synchronization primitives (locks/semaphores), increasing complexity and contention risk.")
        print("3. Efficiency drops under high concurrency because blocked threads consume scheduler budget.")
        print("")

        print("== Async Enhancement Benefits ==")
        print("1. Suspends tasks during waits instead of blocking worker threads.")
        print("2. Structured concurrency (TaskGroup) avoids manual thread bookkeeping.")
        print("3. Higher throughput and lower wall-clock time for mixed CPU+wait workloads.")
        print("")

        if asyncResult.averageMs < threaded.averageMs {
            print("Conclusion: Async is faster and more efficient for this workload (lower average runtime and better throughput).")
        } else {
            print("Conclusion: This run did not show async faster. Increase jobs/wait duration to amplify blocking overhead.")
        }
    }

    static func formatMs(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    static func formatFloat(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    static func formatPercent(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100)
    }
}
