#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
# Exercise the per-family selector without probing any synthetic SMC keys.
cat > "$temp/native.mm" <<'EOF'
#include "Energy.mm"
#include "Hardware.h"
#include <cassert>
#include <set>

int main() {
    for (auto brand : {"Apple M1", "Apple M2 Ultra", "Apple M3 Max", "Apple M4",
                       "Apple M4 Pro", "Apple M5", "Apple M6", "Apple A18 Pro"}) {
        std::set<uint32_t> keys;
        bool cpu = false, gpu = false;
        thermalGroups(brand, [&](Zone zone, auto prefix, auto suffixes) {
            assert(prefix.size() == 3 && !suffixes.empty());
            for (char ch : suffixes) assert(keys.insert(code(prefix) << 8 | ch).second);
            (zone == Zone::cpu ? cpu : gpu) = true;
        });
        assert(cpu && gpu);
    }
    for (auto brand : {"", "Apple M10", "Other M1", "Apple A18", "Apple M3x"})
        thermalGroups(brand, [](auto, auto, auto) { assert(false); });

    auto noSensor = HXEnergyRead(nullptr, 1);
    assert(std::isnan(noSensor.cpuCelsius) && std::isnan(noSensor.gpuWatts));
    assert(std::isnan(noSensor.fan0RPM) && std::isnan(noSensor.batteryCelsius));
    auto noMeter = HXHardwareRead(nullptr);
    assert(noMeter.cpuPercent < 0 && noMeter.batteryPercent < 0 && noMeter.gpuPercent < 0);

    auto meter = HXEnergyCreate();
    const auto sample = HXEnergyRead(meter, 1);
    assert(std::isnan(sample.cpuWatts) && std::isnan(sample.gpuWatts));
    auto checkZone = [](double mean, double maximum) {
        if (std::isnan(mean)) assert(std::isnan(maximum));
        else assert(mean >= 1 && mean <= maximum && maximum <= 130);
    };
    checkZone(sample.cpuCelsius, sample.cpuMaxCelsius);
    checkZone(sample.gpuCelsius, sample.gpuMaxCelsius);
    HXEnergyDestroy(meter);
    printf("PASS thermal maps and sensor fallback, readable zones CPU %d GPU %d\n",
           int(std::isfinite(sample.cpuCelsius)), int(std::isfinite(sample.gpuCelsius)));
}
EOF
xcrun clang++ -std=c++20 -target arm64-apple-macos26.0 -fobjc-arc -I. -framework Foundation -framework IOKit \
    "$temp/native.mm" Hardware.cpp -o "$temp/native"
"$temp/native"
xcrun swiftc -swift-version 6 -O -parse-as-library -target arm64-apple-macos26.0 \
    HardwareProfile.swift ExtraSensors.swift tests/hardware-smoke.swift -o "$temp/hardware-smoke"
"$temp/hardware-smoke" "$@"
