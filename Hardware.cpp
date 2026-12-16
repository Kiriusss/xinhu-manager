#include "Hardware.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/storage/IOBlockStorageDriver.h>
#include <mach/mach.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/sysctl.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <type_traits>

namespace {
constexpr double HXGiB = 1073741824.0;
using HXClock = std::chrono::steady_clock;

// Compare a device only to its own previous counters. Attaching a drive or
// bringing an interface back up must not count its entire history as traffic.
struct HXCounterSet {
    struct HXBytes { uint64_t id, in, out; };
    std::array<HXBytes, 32> devices{};
    size_t size = 0;

    void HXAdd(uint64_t id, uint64_t in, uint64_t out) {
        if (size < devices.size()) devices[size++] = {id, in, out};
    }

    void HXRates(const HXCounterSet &old, double seconds, double &input, double &output) const {
        if (seconds <= 0) return;
        double received = 0, sent = 0;
        bool found = false;
        for (size_t i = 0; i < size; ++i) {
            const auto &a = devices[i];
            for (size_t j = 0; j < old.size; ++j) {
                const auto &b = old.devices[j];
                if (a.id != b.id || a.in < b.in || a.out < b.out) continue;
                received += a.in - b.in;
                sent += a.out - b.out;
                found = true;
                break;
            }
        }
        if (found) {
            input = received / seconds;
            output = sent / seconds;
        }
    }
};

template<typename T> bool HXSysctl(const char *name, T &value) {
    size_t size = sizeof(value);
    return sysctlbyname(name, &value, &size, nullptr, 0) == 0 && size == sizeof(value);
}

template<typename T> bool HXNumber(CFDictionaryRef dict, CFStringRef key, T &value) {
    auto number = static_cast<CFNumberRef>(CFDictionaryGetValue(dict, key));
    return number && CFGetTypeID(number) == CFNumberGetTypeID() &&
           CFNumberGetValue(number, std::is_same_v<T, double> ? kCFNumberDoubleType : kCFNumberSInt64Type, &value);
}

// Caller owns the returned dictionary.
CFDictionaryRef HXCopyDictionary(io_object_t object, CFStringRef key) {
    auto property = IORegistryEntryCreateCFProperty(object, key, kCFAllocatorDefault, 0);
    if (property && CFGetTypeID(property) == CFDictionaryGetTypeID()) return static_cast<CFDictionaryRef>(property);
    if (property) CFRelease(property);
    return nullptr;
}

void HXGPU(HXHardwareSample &s) {
    auto device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    if (!device) return;
    if (auto stats = HXCopyDictionary(device, CFSTR("PerformanceStatistics"))) {
        double gpu = 0;
        if (HXNumber(stats, CFSTR("Device Utilization %"), gpu) && gpu >= 0 && gpu <= 100) s.gpuPercent = gpu;
        CFRelease(stats);
    }
    IOObjectRelease(device);
}

void HXMemory(host_t host, HXHardwareSample &s) {
    uint64_t total;
    if (HXSysctl("hw.memsize", total)) s.totalGiB = total / HXGiB;
    struct xsw_usage swap{};
    if (HXSysctl("vm.swapusage", swap)) s.swapUsedGiB = swap.xsu_used / HXGiB;
    int pressure;
    if (HXSysctl("kern.memorystatus_vm_pressure_level", pressure)) s.memoryPressureLevel = pressure;

    vm_statistics64_data_t vm{};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t pageSize;
    if (host_page_size(host, &pageSize) != KERN_SUCCESS || !pageSize ||
        host_statistics64(host, HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&vm), &count) != KERN_SUCCESS ||
        count < HOST_VM_INFO64_COUNT) return;
    const double unit = pageSize / HXGiB;
    s.wiredGiB = vm.wire_count * unit;
    s.compressedGiB = vm.compressor_page_count * unit;
    // Same accounting as Stats 3.1.3: exclude reclaimable and file-backed cache.
    const double used = double(vm.active_count) + vm.inactive_count + vm.speculative_count +
                        vm.wire_count + vm.compressor_page_count - vm.purgeable_count - vm.external_page_count;
    if (used >= 0) s.usedGiB = used * unit;
}

void HXBattery(HXHardwareSample &s) {
    auto snapshot = IOPSCopyPowerSourcesInfo();
    if (!snapshot) return;
    if (auto sources = IOPSCopyPowerSourcesList(snapshot)) {
        for (CFIndex i = 0; i < CFArrayGetCount(sources); ++i) {
            auto source = IOPSGetPowerSourceDescription(snapshot, CFArrayGetValueAtIndex(sources, i));
            if (!source) continue;
            auto type = CFDictionaryGetValue(source, CFSTR(kIOPSTypeKey));
            if (!type || !CFEqual(type, CFSTR(kIOPSInternalBatteryType))) continue;
            double current, maximum;
            if (HXNumber(source, CFSTR(kIOPSCurrentCapacityKey), current) &&
                HXNumber(source, CFSTR(kIOPSMaxCapacityKey), maximum) && maximum > 0 && current >= 0)
                s.batteryPercent = std::min(100.0, current / maximum * 100);
            auto charging = CFDictionaryGetValue(source, CFSTR(kIOPSIsChargingKey));
            if (charging && CFGetTypeID(charging) == CFBooleanGetTypeID()) s.isCharging = CFEqual(charging, kCFBooleanTrue);
            auto power = CFDictionaryGetValue(source, CFSTR(kIOPSPowerSourceStateKey));
            if (power) s.onACPower = CFEqual(power, CFSTR(kIOPSACPowerValue));
            break;
        }
        CFRelease(sources);
    }
    CFRelease(snapshot);
}

bool HXPhysicalDisk(io_object_t driver) {
    io_registry_entry_t parent;
    if (IORegistryEntryGetParentEntry(driver, kIOServicePlane, &parent) != KERN_SUCCESS) return false;
    bool physical = false;
    if (auto props = HXCopyDictionary(parent, CFSTR("Protocol Characteristics"))) {
        auto type = CFDictionaryGetValue(props, CFSTR("Physical Interconnect"));
        physical = type && CFGetTypeID(type) == CFStringGetTypeID() &&
                   CFStringGetLength(static_cast<CFStringRef>(type)) > 0 &&
                   !CFEqual(type, CFSTR("Virtual Interface"));
        CFRelease(props);
    }
    IOObjectRelease(parent);
    return physical;
}

HXCounterSet HXDisks(HXHardwareSample &s) {
    struct statfs fs{};
    if (statfs("/System/Volumes/Data", &fs) == 0 || statfs("/", &fs) == 0) {
        s.diskAvailableGiB = fs.f_bavail * (fs.f_bsize / HXGiB);
        s.diskTotalGiB = fs.f_blocks * (fs.f_bsize / HXGiB);
    }
    HXCounterSet disks;
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOBlockStorageDriverClass), &it) != KERN_SUCCESS)
        return disks;
    while (auto driver = IOIteratorNext(it)) {
        uint64_t id;
        if (HXPhysicalDisk(driver) && IORegistryEntryGetRegistryEntryID(driver, &id) == KERN_SUCCESS) {
            if (auto stats = HXCopyDictionary(driver, CFSTR(kIOBlockStorageDriverStatisticsKey))) {
                int64_t read, written;
                if (HXNumber(stats, CFSTR(kIOBlockStorageDriverStatisticsBytesReadKey), read) &&
                    HXNumber(stats, CFSTR(kIOBlockStorageDriverStatisticsBytesWrittenKey), written) &&
                    read >= 0 && written >= 0) disks.HXAdd(id, read, written);
                CFRelease(stats);
            }
        }
        IOObjectRelease(driver);
    }
    IOObjectRelease(it);
    return disks;
}

// NET_RT_IFLIST2 exposes 64-bit octet counters. Count physical Wi-Fi/Ethernet
// interfaces once, excluding loopback, tunnels, virtual bridges and AWDL.
HXCounterSet HXNetwork() {
    HXCounterSet network;
    int mib[] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t length = 0;
    if (sysctl(mib, 6, nullptr, &length, nullptr, 0) != 0 || !length || length > 16 * 1024 * 1024) return network;
    auto bytes = std::unique_ptr<uint8_t[]>(new (std::nothrow) uint8_t[length]);
    if (!bytes || sysctl(mib, 6, bytes.get(), &length, nullptr, 0) != 0) return network;
    for (size_t offset = 0; offset + 4 <= length;) {
        const uint8_t *p = bytes.get() + offset;
        uint16_t n;
        std::memcpy(&n, p, sizeof(n));
        if (n < 4 || n > length - offset) return {};
        offset += n;
        if (p[3] != RTM_IFINFO2 || n < sizeof(if_msghdr2) + offsetof(sockaddr_dl, sdl_data) + 3) continue;
        if_msghdr2 msg;
        std::memcpy(&msg, p, sizeof(msg));
        if (!(msg.ifm_flags & IFF_UP) || !(msg.ifm_addrs & RTA_IFP)) continue;
        const auto *link = p + sizeof(msg);
        const auto *name = link + offsetof(sockaddr_dl, sdl_data);
        if (link[offsetof(sockaddr_dl, sdl_family)] != AF_LINK || link[offsetof(sockaddr_dl, sdl_nlen)] < 3 ||
            name[0] != 'e' || name[1] != 'n' || name[2] < '0' || name[2] > '9') continue;
        network.HXAdd(msg.ifm_index, msg.ifm_data.ifi_ibytes, msg.ifm_data.ifi_obytes);
    }
    return network;
}
} // namespace

struct HXHardwareMeter {
    std::mutex mutex;
    HXClock::time_point last{};
    host_cpu_load_info_data_t previous{};
    bool hasCPU = false;
    HXCounterSet disks, network;
};

HXHardwareMeter *HXHardwareCreate() { return new (std::nothrow) HXHardwareMeter; }
void HXHardwareDestroy(HXHardwareMeter *meter) { delete meter; }

HXHardwareSample HXHardwareRead(HXHardwareMeter *meter) {
    HXHardwareSample s{};
    s.cpuPercent = s.gpuPercent = s.usedGiB = s.totalGiB = s.wiredGiB = s.compressedGiB = s.swapUsedGiB = -1;
    s.diskAvailableGiB = s.diskTotalGiB = s.diskReadBps = s.diskWriteBps = -1;
    s.networkRxBps = s.networkTxBps = s.batteryPercent = -1;
    s.isCharging = s.onACPower = s.memoryPressureLevel = -1;
    if (!meter) return s;

    std::lock_guard<std::mutex> lock(meter->mutex);
    const auto now = HXClock::now();
    double seconds = std::chrono::duration<double>(now - meter->last).count();
    if (seconds > 30 || meter->last == HXClock::time_point{}) seconds = 0;
    meter->last = now;
    const auto host = mach_host_self();
    host_cpu_load_info_data_t cpu{};
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    bool valid = host_statistics(host, HOST_CPU_LOAD_INFO, reinterpret_cast<host_info_t>(&cpu), &count) == KERN_SUCCESS &&
                 count == HOST_CPU_LOAD_INFO_COUNT;
    if (valid && meter->hasCPU && seconds > 0) {
        uint64_t busy = 0, total = 0;
        for (int i = 0; i < CPU_STATE_MAX; ++i) {
            const uint32_t delta = cpu.cpu_ticks[i] - meter->previous.cpu_ticks[i];
            if (i != CPU_STATE_IDLE) busy += delta;
            total += delta;
        }
        if (total) s.cpuPercent = 100.0 * busy / total;
    }
    meter->hasCPU = valid;
    meter->previous = cpu;
    HXMemory(host, s);
    mach_port_deallocate(mach_task_self(), host);
    HXGPU(s);
    HXBattery(s);
    const auto disks = HXDisks(s);
    const auto network = HXNetwork();
    disks.HXRates(meter->disks, seconds, s.diskReadBps, s.diskWriteBps);
    network.HXRates(meter->network, seconds, s.networkRxBps, s.networkTxBps);
    meter->disks = disks;
    meter->network = network;
    return s;
}
