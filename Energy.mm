#include "Energy.h"
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <dlfcn.h>
#include <new>
#include <string_view>
#include <vector>

namespace {
using Clock = std::chrono::steady_clock;
constexpr double unknown = __builtin_nan("");

// Use only the read-key-info (9) and read-key (5) commands on the AppleSMC user client.
struct SMCMessage {
    uint32_t key;
    uint8_t reserved[24];
    uint32_t size, type;
    uint8_t attributes[4];
    uint8_t result, status, command, padding;
    uint32_t index;
    uint8_t bytes[32];
};
static_assert(sizeof(SMCMessage) == 80 && offsetof(SMCMessage, bytes) == 48);

constexpr uint32_t code(std::string_view label) {
    uint32_t key = 0;
    for (unsigned char c : label) key = (key << 8) | c;
    return key;
}

class SMC {
    io_connect_t connection = IO_OBJECT_NULL;
    std::vector<uint32_t> cpu, gpu;
    uint32_t system = 0, psvr = 0, battery = 0, fan0 = 0, fan1 = 0;

    bool query(SMCMessage &request, SMCMessage &reply) const {
        size_t size = sizeof reply;
        return connection && IOConnectCallStructMethod(connection, 2, &request, sizeof request,
                    &reply, &size) == KERN_SUCCESS && size == sizeof reply && reply.result == 0;
    }

    uint32_t floatKey(uint32_t key) const {
        SMCMessage in{}, out{};
        in.key = key;
        in.command = 9;
        if (!query(in, out) || out.size != sizeof(float) || out.type != code("flt ")) return 0;
        return key;
    }

    double read(uint32_t key, double low, double high) const {
        SMCMessage in{}, out{};
        in.key = key;
        in.size = sizeof(float);
        in.command = 5;
        if (!key || !query(in, out)) return unknown;
        float value;
        std::memcpy(&value, out.bytes, sizeof value);
        return value >= low && value <= high ? double(value) : unknown;
    }

    void probes(std::vector<uint32_t> &keys, uint32_t prefix, std::string_view suffixes) {
        for (unsigned char suffix : suffixes) {
            if (auto key = floatKey((prefix << 8) | suffix)) keys.push_back(key);
        }
    }

    void temperatures(const std::vector<uint32_t> &keys, double &mean, double &peak) const {
        double sum = 0, maximum = 0;
        size_t count = 0;
        for (auto key : keys) {
            const auto t = read(key, 1, 130);
            if (!std::isfinite(t)) continue;
            sum += t;
            maximum = std::max(maximum, t);
            ++count;
        }
        if (count) {
            mean = sum / count;
            peak = maximum;
        }
    }

public:
    SMC() {
        const auto service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (!service) return;
        const auto status = IOServiceOpen(service, mach_task_self(), 0, &connection);
        IOObjectRelease(service);
        if (status != KERN_SUCCESS || !connection) {
            connection = IO_OBJECT_NULL;
            return;
        }
        system = floatKey(code("PSTR"));
        psvr = floatKey(code("PSVR"));
        battery = floatKey(code("TB0T"));
        fan0 = floatKey(code("F0Ac"));
        fan1 = floatKey(code("F1Ac"));
        // CPU core and GPU region keys discovered on the 18-core M5 Max. Use
        // only supported floats, and take the maximum within the current sample.
        probes(cpu, code("Tp0"), "048CGKORUXadgjmpuy");
        probes(gpu, code("Tg0"), "8CORUXadgj");
        probes(gpu, code("Tg1"), "26IMQUYckox");
        probes(gpu, code("Tg2"), "9DPTXbfjnr");
        probes(gpu, code("Tg3"), "BFRVZdhltx");
        probes(gpu, code("Tg4"), "3DGPSVYbehk");
        probes(gpu, code("Tg5"), "03CFILORYbhqt");
        probes(gpu, code("Tg6"), "369CFILOehqtw");
        probes(gpu, code("Tg7"), "036CFL");
    }
    ~SMC() { if (connection) IOServiceClose(connection); }

    void measure(HXEnergySample &out, bool full) const {
        // The SMC polls these rails asynchronously. PSVR is left as a separate
        // raw rail. Neither its value nor PSTR can stand in for GPU power.
        out.systemWatts = read(system, 0.001, 500);
        out.psvrWatts = read(psvr, 0.001, 500);
        if (!full) return;
        out.batteryCelsius = read(battery, 1, 100);
        out.fan0RPM = read(fan0, 0, 15000);
        out.fan1RPM = read(fan1, 0, 15000);
        temperatures(cpu, out.cpuCelsius, out.cpuMaxCelsius);
        temperatures(gpu, out.gpuCelsius, out.gpuMaxCelsius);
    }
};

// libIOReport and its schema are private. Keep the framework alive for the
// lifetime of the process. Missing symbols leave the SMC measurements usable.
void *reportSymbol(const char *name) {
    static void *const handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_LOCAL | RTLD_LAZY);
    return handle ? dlsym(handle, name) : nullptr;
}

template<typename Fn> Fn resolve(const char *name) {
    return reinterpret_cast<Fn>(reportSymbol(name));
}

struct IOReportAPI {
    using Copy = CFMutableDictionaryRef (*)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
    using Subscribe = CFTypeRef (*)(CFMutableDictionaryRef, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
    using Samples = CFDictionaryRef (*)(CFTypeRef, CFMutableDictionaryRef, CFTypeRef);
    using Label = CFStringRef (*)(CFDictionaryRef);
    using Counter = int64_t (*)(CFDictionaryRef, int32_t);
    Copy copy = resolve<Copy>("IOReportCopyChannelsInGroup");
    Subscribe subscribe = resolve<Subscribe>("IOReportCreateSubscription");
    Samples samples = resolve<Samples>("IOReportCreateSamples");
    Label name = resolve<Label>("IOReportChannelGetChannelName");
    Label unit = resolve<Label>("IOReportChannelGetUnitLabel");
    Counter value = resolve<Counter>("IOReportSimpleGetIntegerValue");
    explicit operator bool() const { return copy && subscribe && samples && name && unit && value; }
};

// macOS 27 batches the standard CPU Energy mJ channel. On this driver the
// AppleCLPC nJ counters remain live. Report IDs depend on both OS and driver.
// ID reference: https://github.com/vladkens/macmon/blob/afdd572/src/clpc.rs
bool addCLPC(NSMutableArray *items) {
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 27) return false;
    const auto service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleCLPC"));
    if (!service) return false;
    uint64_t driver = 0;
    NSString *bundle = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, CFSTR("CFBundleIdentifier"), nullptr, 0));
    const auto status = IORegistryEntryGetRegistryEntryID(service, &driver);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS || ![bundle isEqual:@"com.apple.driver.AppleT6050CLPC"]) return false;
    auto append = [&](int64_t channelID, NSString *label) {
        [items addObject:[@{
            @"DriverID": @(driver), @"DriverName": @"AppleCLPC",
            @"IOReportGroupName": @"CLPC", @"IOReportSubGroupName": @"Energy Counters",
            @"IOReportChannelInfo": @{@"IOReportChannelUnit": @(0x0300007600000000LL)},
            @"LegendChannel": @[@(channelID), @(0x100020001LL), label]
        } mutableCopy]];
    };
    append(0x10d3ab60bbLL, @"CLPC CPU");
    append(0x1927cd4ce5LL, @"CLPC GPU");
    return true;
}

double scale(NSString *unit) {
    if ([unit isEqual:@"nJ"]) return 1e-9;
    if ([unit isEqual:@"mJ"]) return 1e-3;
    if ([unit isEqual:@"uJ"] || [unit isEqual:@"µJ"] || [unit isEqual:@"μJ"]) return 1e-6;
    if ([unit isEqual:@"J"]) return 1;
    return unknown;
}

struct Joules {
    double cpu = unknown, gpu = unknown, gpuCLPC = unknown;
    Clock::time_point time = Clock::now();
};

class Meter {
    IOReportAPI api;
    CFTypeRef owner = nullptr;
    CFMutableDictionaryRef channels = nullptr;
    Joules previous;

    bool connect(NSDictionary *group, NSMutableArray *items) {
        if (!items.count) return false;
        NSMutableDictionary *selection = [group mutableCopy];
        selection[@"IOReportChannels"] = items;
        CFMutableDictionaryRef actual = nullptr;
        CFTypeRef subscription = api.subscribe(nullptr, (__bridge CFMutableDictionaryRef)selection, &actual, 0, nullptr);
        if (subscription && actual) {
            owner = subscription;
            channels = actual;
            return true;
        }
        if (subscription) CFRelease(subscription);
        if (actual) CFRelease(actual);
        return false;
    }

    Joules read() const {
        Joules result;
        if (!owner || !channels) return result;
        NSDictionary *snapshot = CFBridgingRelease(api.samples(owner, channels, nullptr));
        NSArray *items = snapshot[@"IOReportChannels"];
        if (![items isKindOfClass:NSArray.class]) return result;
        for (NSDictionary *row in items) {
            if (![row isKindOfClass:NSDictionary.class]) continue;
            auto channel = (__bridge CFDictionaryRef)row;
            NSString *label = (__bridge NSString *)api.name(channel);
            const int64_t value = api.value(channel, 0);
            if (value < 0) continue;
            const double energy = double(value) * scale((__bridge NSString *)api.unit(channel));
            if ([label isEqual:@"GPU Energy"]) result.gpu = energy;
            if ([label isEqual:@"CLPC GPU"]) result.gpuCLPC = energy;
            if ([label isEqual:@"CLPC CPU"] || [label isEqual:@"CPU Energy"]) result.cpu = energy;
        }
        return result;
    }

public:
    Meter() {
        if (!api) return;
        NSDictionary *group = CFBridgingRelease(api.copy(CFSTR("Energy Model"), nullptr, 0, 0, 0));
        NSArray *rows = group[@"IOReportChannels"];
        if (![rows isKindOfClass:NSArray.class]) return;
        NSMutableArray *standard = [NSMutableArray array], *live = [NSMutableArray array];
        for (NSDictionary *row in rows) {
            if (![row isKindOfClass:NSDictionary.class]) continue;
            NSString *name = (__bridge NSString *)api.name((__bridge CFDictionaryRef)row);
            if ([name isEqual:@"GPU Energy"]) {
                [live addObject:row];
                [standard addObject:row];
            } else if ([name isEqual:@"CPU Energy"] && NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27) {
                [standard addObject:row];
            }
        }
        if (addCLPC(live) && connect(group, live)) return;
        connect(group, standard);
    }

    ~Meter() {
        if (owner) CFRelease(owner);
        if (channels) CFRelease(channels);
    }

    void measure(HXEnergySample &out) {
        const auto now = read(), last = previous;
        previous = now;
        const double dt = std::chrono::duration<double>(now.time - last.time).count();
        if (dt < 0.10 || dt > 30) return;
        auto watts = [dt](double a, double b) {
            const double power = (a - b) / dt;
            // A stalled counter is indistinguishable from a powered-off rail.
            return power > 0 && power <= 250 ? power : unknown;
        };
        out.cpuWatts = watts(now.cpu, last.cpu);
        const double gpu = out.gpuReportWatts = watts(now.gpu, last.gpu);
        const double clpc = out.gpuCLPCWatts = watts(now.gpuCLPC, last.gpuCLPC);
        if (std::isfinite(gpu) && std::isfinite(clpc)) {
            // Allow small timing differences between driver snapshots. Withhold
            // the headline value if two live counters materially disagree.
            if (std::abs(gpu - clpc) > std::max(1.0, 0.25 * std::max(gpu, clpc))) {
                out.gpuSource = 4;
                return;
            }
            out.gpuWatts = gpu;
            out.gpuSource = 3;
        } else if (std::isfinite(gpu)) {
            out.gpuWatts = gpu;
            out.gpuSource = 1;
        } else if (std::isfinite(clpc)) {
            out.gpuWatts = clpc;
            out.gpuSource = 2;
        }
    }
};
} // namespace

struct HXEnergy {
    Meter meter;
    SMC smc;
};

HXEnergy *HXEnergyCreate() {
    @autoreleasepool { return new (std::nothrow) HXEnergy(); }
}

void HXEnergyDestroy(HXEnergy *reader) {
    @autoreleasepool { delete reader; }
}

HXEnergySample HXEnergyRead(HXEnergy *reader, int full) {
    @autoreleasepool {
        HXEnergySample sample{unknown,unknown,unknown,unknown,unknown,unknown,unknown,unknown,
                              unknown,unknown,unknown,unknown,unknown,0};
        if (reader) {
            reader->meter.measure(sample);
            reader->smc.measure(sample,full != 0);
        }
        return sample;
    }
}
