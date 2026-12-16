#include "ProcessMeter.h"
#include <libproc.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#include <sys/resource.h>
#include <unistd.h>
#include <cstdlib>
#include <cstring>
#include <cerrno>
#include <vector>

namespace {
uint64_t startup(uint64_t sec, uint64_t usec) {
    return sec * 1'000'000 + usec;
}

// Keep a single BSD snapshot for names, ownership and start times, including
// system processes that deny detailed accounting to unprivileged callers.
bool listProcesses(std::vector<kinfo_proc> &list) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    for (int attempt = 0; attempt < 3; ++attempt) {
        size_t bytes = 0;
        if (sysctl(mib, 3, nullptr, &bytes, nullptr, 0) != 0 || bytes == 0) return false;
        list.resize(bytes / sizeof(kinfo_proc) + 96);
        bytes = list.size() * sizeof(kinfo_proc);
        if (sysctl(mib, 3, list.data(), &bytes, nullptr, 0) == 0) {
            list.resize(bytes / sizeof(kinfo_proc));
            return !list.empty();
        }
        if (errno != ENOMEM) return false;
    }
    return false;
}
}

HXProcessCounter *HXProcessSnapshot(size_t *count) {
    if (!count) return nullptr;
    *count = 0;
    std::vector<kinfo_proc> list;
    if (!listProcesses(list)) return nullptr;
    auto *out = static_cast<HXProcessCounter *>(calloc(list.size(), sizeof(HXProcessCounter)));
    if (!out) return nullptr;

    mach_timebase_info_data_t scale{};
    mach_timebase_info(&scale);
    const double secondsPerTick = 1e-9 * scale.numer / scale.denom;
    for (const auto &info : list) {
        const auto &process = info.kp_proc;
        if (process.p_pid <= 0 || process.p_stat == SZOMB || (process.p_flag & P_WEXIT)) continue;
        auto &row = out[(*count)++];
        row.pid = process.p_pid;
        row.uid = info.kp_eproc.e_ucred.cr_uid;
        row.startMicros = startup(process.p_starttime.tv_sec, process.p_starttime.tv_usec);
        row.cpuSeconds = -1;
        // Prefer a complete executable name when the BSD comm field is truncated.
        const size_t n = strnlen(process.p_comm, sizeof(process.p_comm));
        if (!n || n >= MAXCOMLEN - 1) {
            char path[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(row.pid, path, sizeof(path)) > 0) {
                const char *last = strrchr(path, '/');
                strlcpy(row.name, last ? last + 1 : path, sizeof(row.name));
            }
        }
        if (!row.name[0]) memcpy(row.name, process.p_comm, n);
        rusage_info_v2 data{};
        if (proc_pid_rusage(row.pid, RUSAGE_INFO_V2, reinterpret_cast<rusage_info_t *>(&data)) == 0) {
            row.cpuSeconds = (data.ri_user_time + data.ri_system_time) * secondsPerTick;
            row.resident = data.ri_resident_size;
            row.footprint = data.ri_phys_footprint;
            row.diskRead = data.ri_diskio_bytesread;
            row.diskWrite = data.ri_diskio_byteswritten;
        }
    }
    return out;
}

void HXProcessFree(HXProcessCounter *rows) {
    free(rows);
}

// Match the exact start time in the list, including processes whose rusage
// or PROC_PIDTBSDINFO the caller cannot read. Zero means unavailable.
uint64_t HXProcessStartMicros(int32_t pid) {
    if (pid <= 0) return 0;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    kinfo_proc entry{};
    size_t size = sizeof(entry);
    if (sysctl(mib, 4, &entry, &size, nullptr, 0) != 0 || size != sizeof(entry)) return 0;
    const auto &process = entry.kp_proc;
    if (process.p_pid != pid || process.p_stat == SZOMB || (process.p_flag & P_WEXIT)) return 0;
    return startup(process.p_starttime.tv_sec, process.p_starttime.tv_usec);
}

// Recheck the kernel identity immediately before requesting a GUI application
// quit. A stale row, changed owner or elevated process is never actionable.
int HXProcessCheckOwner(int32_t pid, uint64_t startMicros) {
    const uid_t uid = getuid();
    if (pid <= 1 || pid == getpid() || uid == 0 || uid != geteuid() || !startMicros) return 0;
    proc_bsdinfo b{};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, sizeof(b)) != sizeof(b)) return 0;
    return b.pbi_pid == static_cast<uint32_t>(pid) && b.pbi_uid == uid && b.pbi_ruid == uid
        && b.pbi_svuid == uid && !(b.pbi_flags & (PROC_FLAG_SYSTEM | PROC_FLAG_INEXIT | PROC_FLAG_PSUGID))
        && b.pbi_status != SZOMB && startup(b.pbi_start_tvsec, b.pbi_start_tvusec) == startMicros;
}
