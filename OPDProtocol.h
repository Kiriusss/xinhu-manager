#pragma once
#include "Vendor/OPD2515/Opd2515TelemetryProto.h"

// Make C expressions importable on all supported Swift toolchains.
static const uint32_t HXPadSensors = OPD_TELEM_FLAG_TSENS;
static const uint32_t HXPadGPU = OPD_TELEM_FLAG_GPU;
static const uint32_t HXPadDisplay = OPD_TELEM_FLAG_DPU;
static const uint32_t HXPadBattery = OPD_TELEM_FLAG_BATTERY;
