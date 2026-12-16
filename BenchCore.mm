#include "BenchCore.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <arm_neon.h>
#include <fcntl.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

namespace {
using namespace std::chrono_literals;
constexpr size_t MiB = 1024 * 1024;
constexpr uint64_t Second = 1'000'000'000;
#ifdef HX_BENCH_SMOKE
// For the standalone smoke-test executable only. Never store its scores.
constexpr size_t CopySize = 4 * MiB, FileSize = 8 * MiB;
constexpr uint64_t MeasureTime = 60'000'000;
constexpr int MaxWorkers = 2;
#else
constexpr size_t CopySize = 128 * MiB, FileSize = 256 * MiB;
constexpr uint64_t MeasureTime = 2 * Second;
constexpr int MaxWorkers = 64;
#endif

uint64_t now() { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

HXBenchReply failure(int code) { return {code, 0, 0, 0}; }

// One session per application. No allocation, worker or Metal device persists
// between runs. The first stop condition wins, even with concurrent workers.
std::mutex exclusive;
struct Token {
    std::atomic<int> code{HXBenchOK};
    void stop(int reason) {
        int previous = HXBenchOK;
        code.compare_exchange_strong(previous, reason);
    }
    int check(bool largeMemory) {
        if (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious)
            stop(HXBenchThermal);
        int pressure = 0;
        size_t size = sizeof(pressure);
        if (sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nullptr, 0) == 0
            && (pressure >= 4 || (largeMemory && pressure >= 2))) stop(HXBenchPressure);
        return code.load();
    }
};

// 12 independent vectors, four FP32 lanes, multiply + add per lane. Inputs
// are dyadic fractions chosen to be exact throughout the loop. Validation is
// a closed form independent of the measured recurrence. No fast-math.
constexpr unsigned Lanes = 12, CPURounds = 262144;
constexpr uint64_t CPUWork = uint64_t(Lanes) * 4 * 2 * CPURounds;
__attribute__((noinline))
bool cpuBatch(unsigned seed) {
    const float32x4_t factor{0.5f, 1.5f, 0.75f, 0.25f};
    float32x4_t sum[Lanes], delta[Lanes];
    const float first = float(seed & 31);
    for (unsigned i = 0; i < Lanes; ++i) {
        sum[i] = vdupq_n_f32(first + i);
        delta[i] = vdupq_n_f32(float(i + 2));
    }
    for (unsigned n = 0; n < CPURounds; ++n) {
#pragma clang loop unroll(full)
        for (unsigned i = 0; i < Lanes; ++i)
            sum[i] = vfmaq_f32(sum[i], factor, delta[i]);
    }
    for (unsigned i = 0; i < Lanes; ++i) {
        const auto expected = vdupq_n_f32(first + i) + factor * float(CPURounds * (i + 2));
        if (vminvq_u32(vceqq_f32(sum[i], expected)) == 0) return false;
    }
    return true;
}

// Runtime compilation, allocation and a verified warmup precede timing. Every
// thread returns a changing tag only if *all* its FP32 lanes match the exact
// result. Shared-memory verification and submission count towards elapsed time.
constexpr unsigned GPUThreads = 131072, GPURounds = 8192;
constexpr uint64_t GPUWork = uint64_t(GPUThreads) * GPURounds * 4 * 4 * 2;
constexpr const char *program = R"metal(
#include <metal_stdlib>
using namespace metal;
kernel void measure(device uint *tags [[buffer(0)]],
                    constant uint2 &params [[buffer(1)]],
                    uint gid [[thread_position_in_grid]]) {
    uint rounds = params.x;
    uint tag = params.y + gid;
    float4 m = float4(.5f, 1.5f, .75f, 1.25f) * float((tag & 7u) + 1u);
    float4 p = float4(2,3,4,5), q = float4(6,7,8,9);
    float4 r = float4(10,11,12,13), s = float4(14,15,16,17);
    float4 a = p, b = q, c = r, d = s;
    for (uint n = 0; n < rounds; ++n) {
        a = fma(m, p, a); b = fma(m, q, b);
        c = fma(m, r, c); d = fma(m, s, d);
    }
    float4 check = 1.f + float(rounds) * m;
    bool ok = all(a == p * check) && all(b == q * check)
           && all(c == r * check) && all(d == s * check);
    tags[gid] = ok ? tag : ~tag;
}
)metal";

struct GPU {
    id<MTLCommandQueue> queue = nil;
    id<MTLComputePipelineState> pipeline = nil;
    id<MTLBuffer> tags = nil;
    uint32_t sequence = 0;

    int prepare() {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return HXBenchNoGPU;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.mathMode = MTLMathModeSafe;
        id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:program]
                                                    options:opts error:nil];
        id<MTLFunction> kernel = [library newFunctionWithName:@"measure"];
        if (!kernel) return HXBenchMetalError;
        queue = [device newCommandQueue];
        pipeline = [device newComputePipelineStateWithFunction:kernel error:nil];
        tags = [device newBufferWithLength:GPUThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        return queue && pipeline && tags ? HXBenchOK : HXBenchMetalError;
    }

    int batch() {
        @autoreleasepool {
            id<MTLCommandBuffer> command = [queue commandBuffer];
            id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
            if (!encoder) return HXBenchMetalError;
            const uint32_t params[] = {GPURounds, ++sequence};
            [encoder setComputePipelineState:pipeline];
            [encoder setBuffer:tags offset:0 atIndex:0];
            [encoder setBytes:params length:sizeof(params) atIndex:1];
            NSUInteger group = std::min<NSUInteger>(256, pipeline.maxTotalThreadsPerThreadgroup);
            [encoder dispatchThreads:MTLSizeMake(GPUThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(group, 1, 1)];
            [encoder endEncoding];
            [command commit];
            [command waitUntilCompleted];
            if (command.status != MTLCommandBufferStatusCompleted) return HXBenchMetalError;
            const auto *data = static_cast<const uint32_t *>(tags.contents);
            for (unsigned i = 0; i < GPUThreads; ++i)
                if (data[i] != sequence + i) return HXBenchVerification;
            return HXBenchOK;
        }
    }
};

// Payload bandwidth counts each copied byte once. Sample each pass, then
// compare the complete buffers outside timing. Stress checks every pass.
struct Memory {
    std::unique_ptr<uint64_t[]> source, destination;
    static constexpr size_t count = CopySize / sizeof(uint64_t);

    int prepare(Token &token) {
        source.reset(new (std::nothrow) uint64_t[count]);
        destination.reset(new (std::nothrow) uint64_t[count]);
        if (!source || !destination) return HXBenchResource;
        uint64_t state = 0xb6ad361f245d21e3ULL;
        for (size_t i = 0; i < count; ++i) {
            if (i % 262144 == 0 && token.check(true)) return token.code.load();
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            source[i] = state;
        }
        return batch(0, true);
    }

    bool matches() const { return std::memcmp(source.get(), destination.get(), CopySize) == 0; }
    int batch(uint64_t pass, bool stress) {
        const size_t slot = (pass * 7919) % count;
        source[slot] ^= ~pass;
        std::memcpy(destination.get(), source.get(), CopySize);
        // Materialize the full buffer even when the following comparison only
        // samples it. Both buffers stay allocated for the entire run.
        asm volatile("" : : "r"(destination.get()) : "memory");
        if (source[slot] != destination[slot] || (stress && !matches())) return HXBenchVerification;
        return HXBenchOK;
    }
};

struct File {
    int fd = -1;
    ~File() { if (fd >= 0) close(fd); }
};

// The only disk workload is a bounded, private, immediately unlinked file.
// F_NOCACHE bypasses the ordinary file cache; hardware caches can still apply.
HXBenchReply disk(Token &token) {
    constexpr size_t block = 4 * MiB;
    NSString *pattern = [NSTemporaryDirectory() stringByAppendingPathComponent:@"xinhu-test.XXXXXX"];
    if (!pattern) return failure(HXBenchDiskError);
    char path[PATH_MAX];
    if (![pattern getFileSystemRepresentation:path maxLength:sizeof(path)]) return failure(HXBenchDiskError);
    File file{mkstemp(path)};
    if (file.fd < 0 || unlink(path) != 0) return failure(HXBenchDiskError);
    struct statfs volume{};
    if (fstatfs(file.fd, &volume) || !(volume.f_flags & MNT_LOCAL)) return failure(HXBenchDiskError);
    if (double(volume.f_bavail) * volume.f_bsize < 2048.0 * MiB) return failure(HXBenchDiskSpace);
    if (fcntl(file.fd, F_NOCACHE, 1) == -1) return failure(HXBenchDiskError);
    std::unique_ptr<uint8_t[]> data(new (std::nothrow) uint8_t[block]);
    std::unique_ptr<uint8_t[]> copy(new (std::nothrow) uint8_t[block]);
    if (!data || !copy) return failure(HXBenchResource);
    arc4random_buf(data.get(), block);
    uint64_t ns[2]{};
    for (int phase = 0; phase < 2; ++phase) {
        for (size_t offset = 0; offset < FileSize; offset += block) {
            if (int error = token.check(false)) return failure(error);
            std::memcpy(data.get(), &offset, sizeof(offset));
            uint64_t start = now();
            ssize_t bytes = phase ? pread(file.fd, copy.get(), block, offset)
                                  : pwrite(file.fd, data.get(), block, offset);
            ns[phase] += now() - start;
            if (bytes != block) return failure(HXBenchDiskError);
            if (phase && std::memcmp(data.get(), copy.get(), block)) return failure(HXBenchVerification);
        }
        if (!phase) {
            uint64_t start = now();
            if (fsync(file.fd) != 0) return failure(HXBenchDiskError);
            ns[phase] += now() - start;
        }
    }
    if (int error = token.check(false)) return failure(error);
    if (!ns[0] || !ns[1]) return failure(HXBenchDiskError);
    return {HXBenchOK, FileSize * 1e3 / ns[1], FileSize * 1e3 / ns[0], (ns[0] + ns[1]) / 1e9};
}

// Use an identical starting timestamp for every worker. Throughput is the
// aggregate completed work divided by wall time through the last completion,
// not the sum of per-thread rates. Batches already submitted always finish.
struct Worker {
    int kind;
    uint64_t passes = 0, end = 0;
};

HXBenchReply exercise(Token &token, int mask, int seconds, int duty) {
    GPU gpu;
    Memory memory;
    if (mask & HXBenchMemory) {
        if (int error = memory.prepare(token)) return failure(error);
    }
    if (mask & HXBenchGPU) {
        if (int error = gpu.prepare()) return failure(error);
        if (int error = token.check(false)) return failure(error);
        if (int error = gpu.batch()) return failure(error);
    }
    if ((mask & (HXBenchSingle | HXBenchMulti)) && !cpuBatch(0)) return failure(HXBenchVerification);
    if (int error = token.check(mask & HXBenchMemory)) return failure(error);

    int cpus = mask & HXBenchSingle ? 1 : mask & HXBenchMulti ?
        std::clamp<int>(NSProcessInfo.processInfo.activeProcessorCount, 1, MaxWorkers) : 0;
    std::vector<Worker> workers(cpus, Worker{HXBenchMulti});
    if (mask & HXBenchGPU) workers.push_back({HXBenchGPU});
    if (mask & HXBenchMemory) workers.push_back({HXBenchMemory});
    const uint64_t duration = seconds ? uint64_t(seconds) * Second : MeasureTime;
    constexpr uint64_t cycle = Second / 10;
    const uint64_t active = cycle * duty / 100;
    std::atomic<uint64_t> epoch{0};
    std::atomic<unsigned> ready{0}, done{0};
    std::vector<std::thread> threads;
    threads.reserve(workers.size());
    try {
        for (auto &worker : workers) {
            threads.emplace_back([&, state = &worker] {
                pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
                ++ready;
                epoch.wait(0);
                const auto start = epoch.load();
                while (token.code.load() == HXBenchOK) {
                    const auto elapsed = now() - start;
                    if (elapsed >= duration) break;
                    // Limit a stress cycle's on-time while polling cancellation
                    // even during the idle part of a low duty-cycle run.
                    if (elapsed % cycle >= active) {
                        std::this_thread::sleep_for(std::chrono::nanoseconds(
                            std::min<uint64_t>(cycle - elapsed % cycle, 5'000'000)));
                        continue;
                    }
                    int status = HXBenchOK;
                    switch (state->kind) {
                    case HXBenchGPU: status = gpu.batch(); break;
                    case HXBenchMemory: status = memory.batch(state->passes + 1, seconds > 0); break;
                    default:
                        if (!cpuBatch(unsigned(state->passes))) status = HXBenchVerification;
                    }
                    if (status != HXBenchOK) {
                        token.stop(status);
                        break;
                    }
                    ++state->passes;
                }
                state->end = now();
                ++done;
            });
        }
    } catch (...) {
        // Join already-created workers even if the OS refused one of them.
        token.stop(HXBenchResource);
    }
    while (ready.load() < threads.size()) std::this_thread::sleep_for(1ms);
    const uint64_t start = now();
    epoch.store(start);
    epoch.notify_all();
    while (done.load() < threads.size()) {
        token.check(mask & HXBenchMemory);
        std::this_thread::sleep_for(20ms);
    }
    for (auto &t : threads) t.join();
    if (int error = token.check(mask & HXBenchMemory)) return failure(error);
    if ((mask & HXBenchMemory) && !memory.matches()) return failure(HXBenchVerification);
    uint64_t end = start, passes = 0;
    for (const auto &worker : workers) {
        if (!worker.passes) return failure(HXBenchResource);
        end = std::max(end, worker.end);
        passes += worker.passes;
    }
    const double elapsed = (end - start) / 1e9;
    if (seconds > 0) return {HXBenchOK, 0, 0, elapsed};
    const auto perBatch = mask == HXBenchMemory ? CopySize : mask == HXBenchGPU ? GPUWork : CPUWork;
    return {HXBenchOK, double(passes) * perBatch / (end - start), 0, elapsed};
}
} // namespace

void *HXBenchCreate() { return new (std::nothrow) Token; }
void HXBenchCancel(void *token) {
    if (token) static_cast<Token *>(token)->stop(HXBenchCancelled);
}
void HXBenchDestroy(void *token) { delete static_cast<Token *>(token); }

HXBenchReply HXBenchRun(void *context, int32_t mask, int32_t seconds, int32_t duty) {
    constexpr int stressMask = HXBenchMulti | HXBenchGPU | HXBenchMemory;
    if (!context || mask <= 0 || seconds < 0 || seconds > 3600 || duty < 10 || duty > 100)
        return failure(HXBenchInvalid);
    if (seconds > 0) {
        if (mask & ~stressMask) return failure(HXBenchInvalid);
    } else if (duty != 100 || (mask & (mask - 1)) != 0 ||
               (mask & ~(stressMask | HXBenchSingle | HXBenchDisk))) return failure(HXBenchInvalid);

    std::unique_lock guard(exclusive, std::try_to_lock);
    if (!guard.owns_lock()) return failure(HXBenchBusy);
    auto &token = *static_cast<Token *>(context);
    @autoreleasepool {
        if (int error = token.check(mask & HXBenchMemory)) return failure(error);
        try {
            if (mask == HXBenchDisk) return disk(token);
            return exercise(token, mask, seconds, duty);
        } catch (...) {
            return failure(HXBenchResource);
        }
    }
}
