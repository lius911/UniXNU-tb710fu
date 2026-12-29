// SPDX-License-Identifier: BSD-2-Clause-Patent
// The battery as macOS reads it (boot argument battery=1): an IOPMPowerSource whose values come from the battery
// manager the audio DSP runs over PMIC GLINK (Tb710fuBattmgr.c). powerd finds every IOPMPowerSource, reads
// CurrentCapacity/MaxCapacity, IsCharging, ExternalConnected, voltage, amperage and AdapterDetails and listens for
// the status change message updateStatus sends; the menu bar, the lock screen's charging state and Settings >
// Battery follow from that.
//
// Design: everything runs on the service's work loop. The transport's callbacks only copy a message into a small
// ring and signal an IOInterruptEventSource (no provider: a software event), so its thread never waits for this
// driver. One request is in flight at a time; a 2 s timer gives up on an unanswered one. Battery notifications
// start a refresh at once, and a 60 s timer refreshes in any case (the fields that hardly change, every tenth
// time). Charging itself is the DSP firmware's; the only write is the input current limit on a computer's USB port,
// automatically bounded by the USB2 configuration and the DSP's reported maximum on an SDP.
//
// The transport is a separate subsystem (Tb710fuPowerLink.h). Without it the driver prints one line saying so and
// does not register: a power source with no readings would read as an empty battery.
#include <IOKit/IOLib.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOInterruptEventSource.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/IOPMPowerSource.h>
#include <kern/clock.h>
#include <libkern/c++/OSBoolean.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSSymbol.h>
#include <libkern/c++/OSString.h>
#include <pexpert/device_tree.h>
#include <pexpert/pexpert.h>
#include "QcomUcsi.h"
#include "QcomAltmode.h"
#include "../Tb710fuUsbCdc/CdcUsbPower.h"
extern "C" {
#include "Tb710fuBattmgr.h"
#include "Tb710fuPowerLink.h"
void tb710fu_smc_publish(void);
void tb710fu_smc_update(bool present, bool external, int32_t voltage_mv);
}

extern "C" Tb710fuPowerLink *tb710fu_power_link_acquire(const char *, uint32_t, uint32_t,
                                                        const Tb710fuPowerLinkClient *, void *) __attribute__((weak_import));
extern "C" int tb710fu_power_link_send(Tb710fuPowerLink *, const void *, uint32_t) __attribute__((weak_import));
extern "C" void tb710fu_otg_ucsi_update(int connected, int usb, int partner, uint32_t status) __attribute__((weak_import));
extern "C" void tb710fu_dp_altmode_update(uint8_t port, uint8_t orientation, uint8_t mux_ctrl,
                                          uint16_t svid, uint8_t pin_assignment,
                                          uint8_t hpd_state, uint8_t hpd_irq) __attribute__((weak_import));

// [0] stage (1 class up, 2 channel registered, 3 channel up, 4 published; negative: the step that failed),
// [1] percent, [2] mV, [3] mA, [4] temperature (raw hundredths), [5] flags (bit 0 present, 1 external, 2 charging,
// 3 full, 4 subscription reply observed), [6] refresh cycles, [7] answers, [8] timeouts | errors << 16,
// [9] notifications, [10] USB type (raw), [11] full mAh, [12] design mAh, [13] cycles,
// [14] messages dropped (ring full) | ignored << 16, [15] send refusals
extern "C" {volatile int32_t native_battery_stats[16];}
// [0] capacity property (hundredths of a percent), [1..4] reserved, [5] temperature property, [6] current property
// (uA, discharge positive), [7] valid field bits, [8] the field the last timeout skipped (-1 none), [9] charge
// control limit (uA)
extern "C" {volatile int32_t native_battery_raw[10];}

namespace {
constexpr uint32_t kRequestMs = 2000, kRefreshMs = 60000, kSlowEvery = 10, kRing = 16, kMessage = 560;
constexpr char kChannel[] = "PMIC_RTR_ADSP_APPS";
static_assert(kMessage >= QCOM_UCSI_MAX_MESSAGE, "GLINK intents must hold UCSI 2.x");

struct PowerSample {
    Tb710fuBatterySnapshot readings;
    uint32_t valid;
    uint32_t cycle;
    uint64_t time;
};

IOSimpleLock *gPowerSampleLock;
PowerSample gPowerSample;

bool hasSampleFields(uint32_t valid, uint32_t fields)
{
    return (valid & fields) == fields;
}

// One line per boot describing what the ADT says about the path this driver needs. Read-only.
void survey()
{
    DTEntry glink = nullptr, charger = nullptr;
    if (SecureDTLookupEntry(nullptr, "/soc/qcom,pmic_glink", &glink) != kSuccess || !glink) {
        printf("TB710FU battery: ADT has no /soc/qcom,pmic_glink; the DSP battery channel is not described\n");
        return;
    }
    const void *value = nullptr; unsigned size = 0;
    const char *channel = "-";
    if (SecureDTGetProperty(glink, "qcom,pmic-glink-channel", &value, &size) == kSuccess && value && size) {
        channel = static_cast<const char *>(value);
    }
    const char *domain = "-";
    if (SecureDTGetProperty(glink, "qcom,protection-domain", &value, &size) == kSuccess && value && size) {
        domain = static_cast<const char *>(value);
    }
    const bool hasCharger = SecureDTLookupEntry(glink, "qcom,battery_charger", &charger) == kSuccess && charger;
    printf("TB710FU battery: ADT pmic-glink channel=%s protection=%s battery-charger=%u\n",
           channel, domain, hasCharger ? 1u : 0u);
}
}

class AppleSmartBatteryPack : public IOService {
    OSDeclareDefaultStructors(AppleSmartBatteryPack)
};

class AppleSmartBatteryBank : public IOService {
    OSDeclareDefaultStructors(AppleSmartBatteryBank)
};

class Tb710fuBattery : public IOPMPowerSource {
    OSDeclareDefaultStructors(Tb710fuBattery)
    IOWorkLoop *loop = nullptr;
    IOTimerEventSource *request = nullptr, *refresh = nullptr;
    IOTimerEventSource *ucsiTimer = nullptr;
    IOInterruptEventSource *inbox = nullptr;
    IOSimpleLock *ringLock = nullptr;
    struct {uint32_t length; uint8_t data[kMessage];} ring[kRing];
    uint32_t ringHead = 0, ringCount = 0;
    volatile uint32_t channelUp = 0, channelChanged = 0, channelLost = 0;
    bool wasUp = false, published = false;
    uint32_t refreshes = 0;
    uint64_t lastNotification = 0, lastPowerCycle = 0;
    Tb710fuBattmgr bm;
    QcomUcsi ucsi = {};
    QcomAltmode altmode = {};
    uint32_t ucsiPending = 0;
    bool ucsiEnabled = true;
    bool usbNotice = false, usbOnline = false;
    unsigned usbMv = 0;  // from the last complete battery cycle, never a partial update
    uint32_t sdpLimit = 0;
    bool autoSdp = true;
    Tb710fuPowerLink *link = nullptr;

    static void linkState(void *context, int up) {
        Tb710fuBattery *self = static_cast<Tb710fuBattery *>(context);
        if (!up) {
            IOSimpleLockLock(self->ringLock);
            self->ringHead = self->ringCount = 0;
            IOSimpleLockUnlock(self->ringLock);
            __atomic_store_n(&self->channelLost, 1u, __ATOMIC_RELEASE);
        }
        __atomic_store_n(&self->channelUp, up ? 1u : 0u, __ATOMIC_RELEASE);
        __atomic_store_n(&self->channelChanged, 1u, __ATOMIC_RELEASE);
        self->inbox->interruptOccurred(nullptr, nullptr, 0);
    }
    static void linkReceive(void *context, const uint8_t *data, uint32_t length) {
        Tb710fuBattery *self = static_cast<Tb710fuBattery *>(context);
        IOSimpleLockLock(self->ringLock);
        if (self->ringCount < kRing && length <= kMessage) {
            auto &slot = self->ring[(self->ringHead + self->ringCount) % kRing];
            memcpy(slot.data, data, length);
            slot.length = length;
            self->ringCount++;
        } else {
            native_battery_stats[14] = native_battery_stats[14] + 1;
        }
        IOSimpleLockUnlock(self->ringLock);
        self->inbox->interruptOccurred(nullptr, nullptr, 0);
    }

    AppleSmartBatteryPack *pack = nullptr;
    AppleSmartBatteryBank *bank = nullptr;
    OSString *packLabel = nullptr;

    void updatePack(OSDictionary *data) {
        if (pack) {
            pack->setProperty("BatteryData", data);
            bank->setProperty("BatteryData", data);
            return;
        }
        // Publish a complete hierarchy once, before registering the power source.
        if (!data->getObject("DesignCapacity") || !data->getObject("MaxCapacity") ||
            !data->getObject("CycleCount") || !data->getObject("Serial")) return;
        auto *p = OSTypeAlloc(AppleSmartBatteryPack);
        auto *b = OSTypeAlloc(AppleSmartBatteryBank);
        if (p && b && p->init() && b->init() &&
            p->setProperty("ID", (uint64_t)0, 32) &&
            p->setProperty("BankCount", (uint64_t)1, 32) &&
            b->setProperty("ID", (uint64_t)0, 32) &&
            p->setProperty("BatteryData", data) && b->setProperty("BatteryData", data) &&
            p->attach(this)) {
            if (b->attach(p)) {
                pack = p;
                bank = b;
                pack->registerService(kIOServiceSynchronous);
                bank->registerService(kIOServiceSynchronous);
                return;
            }
            p->detach(this);
        }
        OSSafeReleaseNULL(b);
        OSSafeReleaseNULL(p);
    }
    void withdrawBatteryData() {
        // setPSProperty ignores null. Remove both the staged and published copies.
        properties->removeObject("BatteryData");
        removeProperty("BatteryData");
        if (pack) pack->removeProperty("BatteryData");
        if (bank) bank->removeProperty("BatteryData");
    }
    void publishBatteryData(const Tb710fuBatterySnapshot &s) {
        if ((bm.valid & (1u << BmPresent)) && !s.present) {
            withdrawBatteryData();
            return;
        }
        // Use a fresh snapshot so failed reads drop out, including after link loss.
        // Unlike the percentage scale at the top level, these capacities are mAh.
        OSDictionary *data = OSDictionary::withCapacity(17);
        const OSSymbol *key = OSSymbol::withCString("BatteryData");
        if (data && key) {
            auto put = [data](const char *name, unsigned value) {
                OSNumber *n = OSNumber::withNumber((unsigned long long)value, 32);
                if (n) {data->setObject(name, n); n->release();}
            };
            if (s.design_mah > 0) put("DesignCapacity", s.design_mah);
            if (s.full_mah > 0) {
                put("FullChargeCapacity", s.full_mah);
                put("MaxCapacity", s.full_mah);
                put("NominalChargeCapacity", s.full_mah);
                put("AppleRawMaxCapacity", s.full_mah);
            }
            if (s.raw_mah >= 0) {
                put("RemainingCapacity", s.raw_mah);
                put("AppleRawCurrentCapacity", s.raw_mah);
            }
            if (s.charge_known) put("StateOfCharge", s.percent);
            if (s.cycles_valid) put("CycleCount", s.cycles);
            auto telemetry = [data](const char *name, int64_t value) {
                OSNumber *n = OSNumber::withNumber((uint64_t)value, 64);
                if (n) {data->setObject(name, n); n->release();}
            };
            if (s.temperature_valid) {
                telemetry("Temperature", s.temperature);
                telemetry("VirtualTemperature", s.temperature);
            }
            if (s.voltage_mv > 0) put("Voltage", s.voltage_mv);
            if ((bm.valid & (1u << BmCurrent)) && bm.value[BmCurrent] != INT32_MIN &&
                bm.value[BmCurrent] != INT32_MAX) {
                telemetry("AverageCurrent", s.current_ma);
                telemetry("InstantAmperage", s.current_ma);
            }
            if (s.external_known && (!s.external || s.status_known)) put("FullyCharged", s.fully_charged);
            // Stable local pack label only. No chip ID or assumed health value.
            if (!packLabel) packLabel = OSString::withCString("TB710FU-BAT0");
            if (packLabel) {
                const OSSymbol *serial = OSSymbol::withCString("Serial");
                if (serial) setPSProperty(serial, packLabel);
                OSSafeReleaseNULL(serial);
                data->setObject("Serial", packLabel);
            }
            setPSProperty(key, data);
            updatePack(data);
        } else {
            withdrawBatteryData();
        }
        OSSafeReleaseNULL(key);
        OSSafeReleaseNULL(data);
    }
    void resetBatteryLink() {
        withdrawBatteryData();
        tb710fu_battmgr_init(&bm);
        bm.sdp_limit_ua = sdpLimit;
    }
    void reportSubscription() {
        setProperty("Tb710fuNotifyAttempts", static_cast<uint32_t>(bm.notify_attempts), 32);
        if (bm.notify_attempts)
            setProperty("Tb710fuNotifySendResult", static_cast<uint32_t>(bm.notify_send_result), 32);
        else if (getProperty("Tb710fuNotifySendResult")) removeProperty("Tb710fuNotifySendResult");
        setProperty("Tb710fuNotifyReplyType", static_cast<uint32_t>(bm.notify_reply_type), 32);
    }
    void subscribe() {
        uint8_t enable[TB710FU_BATTMGR_ENABLE_BYTES];
        const uint32_t length = tb710fu_battmgr_enable_request(&bm, enable);
        if (!length) return;
        bm.notify_send_result = tb710fu_power_link_send(link, enable, length);
        if (bm.notify_send_result) native_battery_stats[15] = native_battery_stats[15] + 1;
        reportSubscription();
    }
    void recordInterval(const char *key, uint64_t &previous) {
        const uint64_t now = mach_absolute_time();
        if (previous && now >= previous) {
            uint64_t ns = 0;
            absolutetime_to_nanoseconds(now - previous, &ns);
            setProperty(key, ns / 1000000u, 64);
        }
        previous = now;
    }
    void resetNotificationHistory() {
        lastNotification = lastPowerCycle = 0;
        removeProperty("Tb710fuNotifyLastCode");
        removeProperty("Tb710fuNotifyIntervalMs");
        removeProperty("Tb710fuPowerCycleIntervalMs");
        setProperty("Tb710fuPowerCycle", bm.cycles_done, 32);
        setProperty("Tb710fuNotifyCount", bm.notifications, 32);
        setProperty("Tb710fuNotifyUsbCount", bm.usb_events, 32);
    }

    void pump() {
        if (!wasUp || !link) return;
        if (autoSdp) tb710fu_battmgr_usb_session(&bm, tb710fu_cdc_usb_session());
        uint8_t out[TB710FU_BATTMGR_REQUEST_BYTES];
        const uint32_t n = tb710fu_battmgr_next(&bm, out);
        if (!n) return;
        if (tb710fu_power_link_send(link, out, n)) native_battery_stats[15] = native_battery_stats[15] + 1;  // the timer skips the field
        request->setTimeoutMS(kRequestMs);
    }
    void reportUcsi() {
        if (!ucsi.status_valid && (bm.usb_source || bm.usb_detached)) {
            bm.usb_source = bm.usb_detached = 0;
            tb710fu_battmgr_usb_changed(&bm);
            invalidateInput();
            pump();
        }
        setProperty("Tb710fuUcsiState", static_cast<uint64_t>(ucsi.state), 32);
        setProperty("Tb710fuUcsiPdoQuarantined", ucsi.pdo_quarantined ? kOSBooleanTrue : kOSBooleanFalse);
        setProperty("Tb710fuUcsiVersion", ucsi.version, 32);
        setProperty("Tb710fuUcsiStatusValid", ucsi.status_valid ? kOSBooleanTrue : kOSBooleanFalse);
        setProperty("Tb710fuUcsiStatus", ucsi.status_valid ? ucsi.status : 0, 32);
        setProperty("Tb710fuUcsiPowerRole", static_cast<uint32_t>(ucsi_power_role(&ucsi)), 32);
        setProperty("Tb710fuUcsiStatusReads", ucsi.status_reads, 32);
        if (ucsi.status_reads)
            setProperty("Tb710fuUcsiPdoSupported", ucsi.features & (1u << 4) ? kOSBooleanTrue : kOSBooleanFalse);
        else if (getProperty("Tb710fuUcsiPdoSupported")) removeProperty("Tb710fuUcsiPdoSupported");
        reportPd();
    }
    void reportPd() {
        // A source PDO and an RDO describe one requested operating point.
        // Neither implies an IBUS measurement or the rating of the adapter.
        QcomUcsiPdRequest pd = {};
        const bool ready = usbOnline && ucsi.state == kUcsiReady && !ucsi.refresh_due && !usbNotice;
        setProperty("Tb710fuUcsiRDO", ready && ucsi_pd_sink(&ucsi) ? ucsi.rdo : 0, 32);
        const bool valid = usbOnline && !usbNotice && ucsi_pd_request(&ucsi, &pd);
        if (valid && usbMv)
            setProperty("Tb710fuUsbPdVoltageDeltaMv", ucsi_voltage_delta_mv(&pd, usbMv), 32);
        else if (getProperty("Tb710fuUsbPdVoltageDeltaMv")) removeProperty("Tb710fuUsbPdVoltageDeltaMv");
        if (valid) {
            setProperty("Tb710fuUcsiSourcePDO", ucsi.source_pdo, 32);
            setProperty("Tb710fuUsbPdPps", pd.pps ? kOSBooleanTrue : kOSBooleanFalse);
            setProperty("Tb710fuUsbPdRequestMv", pd.requested_mv, 32);
            setProperty("Tb710fuUsbPdRequestMa", pd.requested_ma, 32);
            setProperty("Tb710fuUsbPdRequestMw", pd.requested_mv * pd.requested_ma / 1000u, 32);
            setProperty("Tb710fuUsbPdSourceMinMv", pd.min_mv, 32);
            setProperty("Tb710fuUsbPdSourceMaxMv", pd.max_mv, 32);
            setProperty("Tb710fuUsbPdSourceMaxMa", pd.max_ma, 32);
        } else if (getProperty("Tb710fuUcsiSourcePDO")) {
            removeProperty("Tb710fuUcsiSourcePDO");
            removeProperty("Tb710fuUsbPdPps");
            removeProperty("Tb710fuUsbPdRequestMv");
            removeProperty("Tb710fuUsbPdRequestMa");
            removeProperty("Tb710fuUsbPdRequestMw");
            removeProperty("Tb710fuUsbPdSourceMinMv");
            removeProperty("Tb710fuUsbPdSourceMaxMv");
            removeProperty("Tb710fuUsbPdSourceMaxMa");
        }
    }
    void sendUcsi(const uint8_t *data, uint32_t length) {
        if (length && !tb710fu_power_link_send(link, data, length)) {
            ucsiPending = ucsi_get32(data + 8);
            ucsiTimer->setTimeoutMS(5000);
        } else if (length && !ucsi_optional_write_rejected(&ucsi, ucsi_get32(data + 8)) &&
                   !ucsi_drain_optional(&ucsi)) {
            ucsi.state = kUcsiFailed;
            ucsi.status_valid = 0;
        }
        if (!ucsiPending && ucsi_needs_tick(&ucsi) && ucsi.state != kUcsiFailed)
            ucsiTimer->setTimeoutMS(ucsi_poll_delay(&ucsi));
        reportUcsi();
    }
    void recheckContract() {
        if (!ucsiEnabled || !wasUp) return;
        ucsi_request_refresh(&ucsi);
        uint8_t out[QCOM_UCSI_MAX_MESSAGE];
        const uint32_t n = ucsi_take_refresh(&ucsi, ucsiPending, out);
        if (n) sendUcsi(out, n);
        else reportPd();
    }
    void receiveUcsi(const uint8_t *data, uint32_t length) {
        if (!wasUp || !ucsiEnabled || length < 12 || ucsi.state == kUcsiFailed) return;
        const uint32_t opcode = ucsi_get32(data + 8);
        if (opcode == kUcsiOpNotify) {
            if (!ucsi_notify_ready(&ucsi, ucsiPending)) return;
        } else {
            if (!ucsi_expected_reply(ucsiPending, data, length)) return;
            ucsiTimer->cancelTimeout();
            ucsiPending = 0;
            if (ucsi_get32(data + length - 4)) {
                if (!ucsi_optional_write_rejected(&ucsi, opcode) && !ucsi_drain_optional(&ucsi)) {
                    ucsi.state = kUcsiFailed;
                    ucsi.status_valid = 0;
                }
                sendUcsi(nullptr, 0);
                return;
            }
        }
        uint8_t out[QCOM_UCSI_MAX_MESSAGE];
        const uint32_t reads = ucsi.status_reads, prior = ucsi.status, rdo = ucsi.rdo;
        const bool firstStatus = !ucsi.status_valid;
        const uint32_t n = ucsi_receive(&ucsi, data, length, out);
        const bool statusRead = reads != ucsi.status_reads && ucsi.status_valid && !ucsi.change_pending;
        // The connector, power direction, mode or selected request can change
        // without a plug interrupt. A passive read with no change must not
        // trigger another GLINK sample of its own.
        const bool supplyChanged = statusRead && (firstStatus || ucsi.change_read ||
            ((ucsi.status ^ prior) & (0x1fu << 16)) || rdo != ucsi.rdo);
        if (statusRead) {
            bm.usb_source = ucsi_power_role(&ucsi) == kUcsiPowerSource;
            bm.usb_detached = ucsi_power_role(&ucsi) == kUcsiPowerDetached;
            usbNotice = false;
        }
        if (supplyChanged) {
            tb710fu_battmgr_usb_changed(&bm);
            invalidateInput();
        }
        sendUcsi(out, n);
        if (statusRead && ucsi.status_valid && tb710fu_otg_ucsi_update) {
            tb710fu_otg_ucsi_update(ucsi.connected, ucsi.usb, ucsi.partner, ucsi.status);
        }
        if (supplyChanged) pump();
    }
    static void ucsiAction(OSObject *owner, IOTimerEventSource *) {
        Tb710fuBattery *self = OSDynamicCast(Tb710fuBattery, owner);
        if (!self || !self->wasUp) return;
        if (self->ucsiPending) {
            self->ucsiPending = 0;
            if (ucsi_drain_optional(&self->ucsi)) {
                self->sendUcsi(nullptr, 0);
                return;
            }
            self->ucsi.state = kUcsiFailed;
            self->ucsi.status_valid = 0;
        }
        uint8_t out[QCOM_UCSI_MAX_MESSAGE];
        const uint32_t n = self->ucsi.state == kUcsiFailed ? 0 : ucsi_tick(&self->ucsi, out);
        if (self->ucsi.state == kUcsiFailed) self->ucsi.status_valid = 0;
        self->sendUcsi(out, n);
    }
    void number(const char *key, int64_t value) {
        const OSSymbol *symbol = OSSymbol::withCString(key);
        OSNumber *n = OSNumber::withNumber((unsigned long long)value, 32);
        if (symbol && n) setPSProperty(symbol, n);
        OSSafeReleaseNULL(n); OSSafeReleaseNULL(symbol);
    }
    void flag(const char *key, bool value) {
        const OSSymbol *symbol = OSSymbol::withCString(key);
        if (symbol) setPSProperty(symbol, value ? kOSBooleanTrue : kOSBooleanFalse);
        OSSafeReleaseNULL(symbol);
    }
    void recordRaw() {
        static const int fields[7] = {BmCapacity, BmGauge1Remaining, BmGauge1Full, BmGauge2Remaining, BmGauge2Full, BmTemperature, BmCurrent};
        for (unsigned i = 0; i < 7; ++i) native_battery_raw[i] = (bm.valid >> fields[i]) & 1 ? bm.value[fields[i]] : -999999;
        native_battery_raw[7] = (int32_t)bm.valid;
        native_battery_raw[8] = bm.last_timeout;
        native_battery_raw[9] = (bm.valid >> BmCtrlLimit) & 1 ? bm.value[BmCtrlLimit] : -1;
    }
    void optionalReading(const char *key, int value) {
        if (value >= 0) setProperty(key, static_cast<uint32_t>(value), 32);
        else if (getProperty(key)) removeProperty(key);
    }
    void reportInput(const Tb710fuBatterySnapshot &s) {
        usbOnline = s.usb_input_status >= BmInputNoVoltage;
        usbMv = static_cast<unsigned>(s.adapter_mv);
        setProperty("Tb710fuUsbInputStatus", static_cast<uint32_t>(s.usb_input_status), 32);
        setProperty("Tb710fuUsbInputPowerValid", s.usb_power_valid ? kOSBooleanTrue : kOSBooleanFalse);
        optionalReading("Tb710fuUsbInputVoltageMv", s.adapter_mv);
        optionalReading("Tb710fuUsbInputCurrentMa", s.adapter_ma);
        optionalReading("Tb710fuBatteryChargeType", s.charge_type);
        optionalReading("Tb710fuUsbAdapterType", s.adapter_type ? s.adapter_type : -1);
        optionalReading("Tb710fuUsbRealType", s.usb_real_type ? s.usb_real_type : -1);
        optionalReading("Tb710fuUsbVoltageMaxUv", s.usb_max_uv);
        optionalReading("Tb710fuUsbCurrentMaxUa", s.usb_max_ua);
        optionalReading("Tb710fuUsbInputLimitUa", s.usb_limit_ua);
        optionalReading("Tb710fuUsbSourceWatts", s.source_watts);
        optionalReading("Tb710fuUsbPdVerified", s.pd_verified);
        optionalReading("Tb710fuUsbInputSuspended", s.input_suspended);
        reportPd();
    }
    void invalidateInput() {
        // The USB fields have just been discarded. Preserve the independent
        // battery readings in IORegistry until a complete new cycle arrives.
        Tb710fuBatterySnapshot empty = {};
        tb710fu_battmgr_snapshot(&bm, &empty);
        reportInput(empty);
        if (IOSimpleLock *lock = __atomic_load_n(&gPowerSampleLock, __ATOMIC_ACQUIRE)) {
            IOSimpleLockLock(lock);
            gPowerSample = {};
            IOSimpleLockUnlock(lock);
        }
    }

    void publish() {
        Tb710fuBatterySnapshot s = {};
        tb710fu_battmgr_snapshot(&bm, &s);
        if (bm.valid & (1u << BmUsbOnline)) {
            if (!s.external) ucsi.source_pdo = 0;
            if (usbNotice || (!usbOnline && s.usb_input_status >= BmInputNoVoltage &&
                              !ucsi.source_pdo && ucsi.state == kUcsiReady)) {
                usbNotice = false;
                recheckContract();
            }
        }
        if (IOSimpleLock *lock = __atomic_load_n(&gPowerSampleLock, __ATOMIC_ACQUIRE)) {
            const PowerSample sample = {s, bm.valid, bm.cycles_done, mach_absolute_time()};
            IOSimpleLockLock(lock);
            gPowerSample = sample;
            IOSimpleLockUnlock(lock);
        }
        const bool presentKnown = s.charge_known || (bm.valid & (1u << BmPresent));
        if (presentKnown) setBatteryInstalled(s.present);
        if (s.external_known) {
            setExternalConnected(s.external);
            setExternalChargeCapable(s.external);
            // On arm64 powerd reads the raw connection separately. An absent
            // key looks like discharge and can pin the published percentage
            // even while CurrentCapacity and the time-to-full keep updating.
            // A connected full battery still has external power.
            flag("AppleRawExternalConnected", s.external);
        }
        const bool publishCharge = s.external_known && (!s.external || s.status_known);
        if (publishCharge) setIsCharging(s.charging);
        // Leave the last published percentage untouched on a missed GET.
        // A real 0% is valid. Keep a prior low warning until the gauge
        // recovers, external power returns or the battery is removed.
        if (s.charge_known) {
            setCurrentCapacity((unsigned)s.percent);
            setMaxCapacity(100);
            native_battery_stats[1] = s.percent;
        }
        if (s.charge_known || s.external || (presentKnown && !s.present)) setAtCriticalLevel(s.critical);
        setVoltage((unsigned)(s.voltage_mv > 0 ? s.voltage_mv : 0));
        setAmperage(s.current_ma);
        if (s.cycles_valid) setCycleCount((unsigned)s.cycles);
        setTimeRemaining(s.remaining_min >= 0 ? s.remaining_min : 0xffff);
        if (publishCharge) flag("FullyCharged", s.fully_charged);
        number("InstantAmperage", s.current_ma);
        setProperty("Tb710fuPowerCycle", bm.cycles_done, 32);
        recordInterval("Tb710fuPowerCycleIntervalMs", lastPowerCycle);
        setProperty("Tb710fuBatteryPowerValid", s.battery_power_valid ? kOSBooleanTrue : kOSBooleanFalse);
        reportInput(s);
        if (s.temperature_valid) number("Temperature", s.temperature);
        if (s.raw_mah >= 0) number("AppleRawCurrentCapacity", s.raw_mah);
        if (s.full_mah > 0) {number("AppleRawMaxCapacity", s.full_mah); number("NominalChargeCapacity", s.full_mah);}
        if (s.design_mah > 0) number("DesignCapacity", s.design_mah);
        // A diagnostic, not a persistent power-source setting. Keeping it
        // out of the PS dictionary lets a later missing GET retire the key.
        optionalReading("ChargeControlLimit", s.ctrl_limit_ua >= 1000 ? s.ctrl_limit_ua / 1000 : -1);
        publishBatteryData(s);
        OSDictionary *adapter = OSDictionary::withCapacity(5);
        if (adapter) {
            // The same family mapping sheng verified: the USB family's error space, 0xe0004000 + n.
            uint32_t family = 0xe0004007u;  // unknown
            switch (s.adapter_type) {
            case 1: family = 0xe0004000u; break;  // SDP, a host port
            case 2: family = 0xe0004004u; break;  // DCP
            case 3: family = 0xe0004005u; break;  // CDP
            case 5: family = 0xe0004009u; break;  // Type-C
            case 6: case 7: case 8: family = 0xe000400au; break;  // PD, PD DRP, PD PPS
            default: break;
            }
            OSNumber *fam = OSNumber::withNumber((unsigned long long)family, 32);
            if (fam) {adapter->setObject(kIOPMPSAdapterDetailsFamilyKey, fam); fam->release();}
            if (s.external && s.adapter_mv > 0) {
                // Never pair measured VBUS with the independent current
                // ceiling. Omit IBUS if this port provides no measurement.
                OSNumber *mv = OSNumber::withNumber((unsigned long long)s.adapter_mv, 32);
                if (mv) {adapter->setObject(kIOPMPSAdapterDetailsVoltage, mv); mv->release();}
                if (s.usb_power_valid) {
                    OSNumber *ma = OSNumber::withNumber((unsigned long long)s.adapter_ma, 32);
                    if (ma) {adapter->setObject(kIOPMPSAdapterDetailsAmperageKey, ma); ma->release();}
                }
            }
            const OSSymbol *key = OSSymbol::withCString(kIOPMPSAdapterDetailsKey);
            if (key) setPSProperty(key, adapter);
            OSSafeReleaseNULL(key);
            adapter->release();
        }
        native_battery_stats[2] = s.voltage_mv; native_battery_stats[3] = s.current_ma;
        native_battery_stats[4] = s.temperature;
        native_battery_stats[5] = s.present | s.external << 1 | s.charging << 2 | s.fully_charged << 3 | bm.enabled << 4;
        native_battery_stats[10] = (bm.valid >> BmUsbType) & 1 ? bm.value[BmUsbType] : -1;
        native_battery_stats[11] = s.full_mah; native_battery_stats[12] = s.design_mah; native_battery_stats[13] = s.cycles;
        recordRaw();
        tb710fu_smc_update(s.present, s.external_known && s.external, s.voltage_mv);
        if (!published && !s.charge_known) return;  // no charge reading yet: 0 % would read as an empty battery
        if (!published) {
            // The properties are in place before anyone finds the service.
            published = true;
            registerService();
            native_battery_stats[0] = 4;
            printf("TB710FU battery: published %d%% %d mV %d mA charging=%d\n",
                   s.percent, s.voltage_mv, s.current_ma, s.charging);
        }
        updateStatus();
    }
    void counters() {
        native_battery_stats[6] = (int32_t)bm.cycles_done;
        native_battery_stats[7] = (int32_t)bm.responses;
        native_battery_stats[8] = (int32_t)(bm.timeouts | bm.errors << 16);
        native_battery_stats[9] = (int32_t)bm.notifications;
        native_battery_stats[14] = (native_battery_stats[14] & 0xffff) | (int32_t)(bm.ignored << 16);
    }
    void handle(int result) {
        if (result == BmCycleDone) publish();
        if (result == BmEnabled) reportSubscription();
        if (result == BmNotified) {
            setProperty("Tb710fuNotifyCount", bm.notifications, 32);
            setProperty("Tb710fuNotifyUsbCount", bm.usb_events, 32);
            setProperty("Tb710fuNotifyLastCode", static_cast<uint32_t>(bm.notify_last_code), 32);
            recordInterval("Tb710fuNotifyIntervalMs", lastNotification);
        }
        pump();
        counters();
    }

    static void inboxAction(OSObject *owner, IOInterruptEventSource *, int) {
        Tb710fuBattery *self = OSDynamicCast(Tb710fuBattery, owner);
        if (!self || !self->link) return;
        if (__atomic_exchange_n(&self->channelChanged, 0u, __ATOMIC_ACQ_REL)) {
            const bool up = __atomic_load_n(&self->channelUp, __ATOMIC_ACQUIRE) != 0;
            // A down/up pair may coalesce into one event. Remember the loss so the readings are re-read.
            if (__atomic_exchange_n(&self->channelLost, 0u, __ATOMIC_ACQ_REL)) {
                self->request->cancelTimeout();
                self->ucsiTimer->cancelTimeout();
                self->refresh->cancelTimeout();
                self->ucsiPending = 0;
                self->ucsi = {};
                self->altmode = {};
                self->resetBatteryLink();
                self->reportSubscription();
                self->resetNotificationHistory();
                self->reportUcsi();
                // Retain the last battery percentage for powerd. The old
                // port and measured power are no longer live after ADSP loss.
                self->usbNotice = false;
                self->setProperty("Tb710fuBatteryPowerValid", kOSBooleanFalse);
                self->optionalReading("ChargeControlLimit", -1);
                self->invalidateInput();
                self->wasUp = false;
            }
            const bool before = self->wasUp;
            self->wasUp = up;
            if (up && !before) {
                native_battery_stats[0] = self->published ? 4 : 3;
                self->resetNotificationHistory();
                self->subscribe();
                tb710fu_battmgr_refresh(&self->bm, 1);
                self->pump();
                if (self->ucsiEnabled) {
                    uint8_t out[QCOM_UCSI_MAX_MESSAGE];
                    const uint32_t n = ucsi_start(&self->ucsi, out);
                    self->sendUcsi(out, n);
                    uint8_t amReq[QCOM_ALTMODE_REQ_BYTES];
                    memset(&self->altmode, 0, sizeof(self->altmode));
                    (void)tb710fu_power_link_send(self->link, amReq, altmode_enable_request(amReq));
                }
                self->refresh->setTimeoutMS(kRefreshMs);
                printf("TB710FU battery: channel up\n");
            }
            if (!up && before) {
                self->request->cancelTimeout();
                self->resetBatteryLink();
                printf("TB710FU battery: channel down\n");
            }
        }
        for (;;) {
            uint8_t data[kMessage];
            uint32_t length = 0;
            IOSimpleLockLock(self->ringLock);
            if (self->ringCount) {
                auto &slot = self->ring[self->ringHead];
                length = slot.length;
                memcpy(data, slot.data, length);
                self->ringHead = (self->ringHead + 1) % kRing;
                self->ringCount--;
            }
            IOSimpleLockUnlock(self->ringLock);
            if (!length) break;
            if (length >= 12 && ucsi_get32(data) == QCOM_UCSI_OWNER) {
                self->receiveUcsi(data, length);
                continue;
            }
            if (length >= 12 && altmode_get32(data) == QCOM_ALTMODE_OWNER) {
                if (!self->wasUp || !self->ucsiEnabled) continue;
                uint8_t amAck[QCOM_ALTMODE_REQ_BYTES];
                int changed = 0;
                const uint32_t n = altmode_receive(&self->altmode, data, length, amAck, &changed);
                if (n && self->wasUp && self->link) {
                    (void)tb710fu_power_link_send(self->link, amAck, n);
                }
                if (changed) {
                    printf("TB710FU AltMode: port=%u orient=%u mux=%u svid=0x%04x pin=%u hpd=%u irq=%u (cnt=%u)\n",
                           self->altmode.port, self->altmode.orientation, self->altmode.mux_ctrl,
                           self->altmode.svid, self->altmode.pin_assignment,
                           self->altmode.hpd_state, self->altmode.hpd_irq, self->altmode.notifies);
                    if (tb710fu_dp_altmode_update) {
                        tb710fu_dp_altmode_update(self->altmode.port, self->altmode.orientation,
                                                  self->altmode.mux_ctrl, self->altmode.svid,
                                                  self->altmode.pin_assignment,
                                                  self->altmode.hpd_state, self->altmode.hpd_irq);
                    }
                }
                continue;
            }
            if (!self->wasUp) continue;
            const uint32_t usbEvents = self->bm.usb_events;
            const int result = tb710fu_battmgr_receive(&self->bm, data, length);
            if (usbEvents != self->bm.usb_events) {
                self->usbNotice = true;
                self->ucsi.source_pdo = 0;
                self->reportUcsi();
                self->invalidateInput();
            }
            if (result == BmAnswer || result == BmCycleDone) self->request->cancelTimeout();
            self->handle(result);
        }
    }
    static void requestAction(OSObject *owner, IOTimerEventSource *) {
        Tb710fuBattery *self = OSDynamicCast(Tb710fuBattery, owner);
        if (!self || !self->wasUp) return;
        const uint32_t before = self->bm.cycles_done;
        tb710fu_battmgr_timeout(&self->bm);
        self->handle(self->bm.cycles_done != before ? BmCycleDone : BmAnswer);
    }
    static void refreshAction(OSObject *owner, IOTimerEventSource *sender) {
        Tb710fuBattery *self = OSDynamicCast(Tb710fuBattery, owner);
        if (!self || !self->wasUp) return;
        // A local queue refusal is definitive. Silence after enqueue is
        // not: keep polling as before without duplicating a subscription.
        if (self->bm.notify_send_result) self->subscribe();
        // A PPS voltage change need not deliver a connector event. Piggyback
        // on the existing minute timer only while a supply is indicated.
        const bool online = (self->bm.valid & (1u << BmUsbOnline)) && self->bm.value[BmUsbOnline] > 0;
        if (online || ucsi_pd_sink(&self->ucsi)) self->recheckContract();
        tb710fu_battmgr_refresh(&self->bm, ++self->refreshes % kSlowEvery == 0);
        self->handle(BmAnswer);
        sender->setTimeoutMS(kRefreshMs);
    }

public:
    void free() override {
        OSSafeReleaseNULL(bank);
        OSSafeReleaseNULL(pack);
        OSSafeReleaseNULL(packLabel);
        IOPMPowerSource::free();
    }
    bool startBattery() {
        tb710fu_battmgr_init(&bm);
        uint32_t ma = 0;
        autoSdp = !PE_parse_boot_argn("usb-sdp-ma", &ma, sizeof ma);
        if (!autoSdp) bm.sdp_limit_ua = ma > 3000 ? 3000000u : ma * 1000u;
        sdpLimit = bm.sdp_limit_ua;
        uint32_t enableUcsi = 1;
        PE_parse_boot_argn("tb710fu-ucsi", &enableUcsi, sizeof enableUcsi);
        ucsiEnabled = enableUcsi != 0;
        loop = IOWorkLoop::workLoop();
        ringLock = IOSimpleLockAlloc();
        inbox = IOInterruptEventSource::interruptEventSource(this, &Tb710fuBattery::inboxAction);
        request = IOTimerEventSource::timerEventSource(this, &Tb710fuBattery::requestAction);
        refresh = IOTimerEventSource::timerEventSource(this, &Tb710fuBattery::refreshAction);
        ucsiTimer = IOTimerEventSource::timerEventSource(this, &Tb710fuBattery::ucsiAction);
        if (!loop || !ringLock || !inbox || !request || !refresh || !ucsiTimer ||
            loop->addEventSource(inbox) != kIOReturnSuccess || loop->addEventSource(request) != kIOReturnSuccess ||
            loop->addEventSource(refresh) != kIOReturnSuccess || loop->addEventSource(ucsiTimer) != kIOReturnSuccess)
            return false;
        native_battery_stats[0] = 1;
        if (!tb710fu_power_link_acquire || !tb710fu_power_link_send) {
            printf("TB710FU battery: no PMIC GLINK transport in this kernel; ADSP battery channel unread\n");
            native_battery_stats[0] = -1;
            return false;
        }
        const Tb710fuPowerLinkClient client = {&Tb710fuBattery::linkState, &Tb710fuBattery::linkReceive};
        link = tb710fu_power_link_acquire(kChannel, kMessage, 4, &client, this);
        if (!link) {
            printf("TB710FU battery: the ADSP transport is not running (add adsp=2); channel %s unread\n", kChannel);
            native_battery_stats[0] = -2;
            return false;
        }
        native_battery_stats[0] = 2;
        inbox->interruptOccurred(nullptr, nullptr, 0);
        return true;
    }
};
OSDefineMetaClassAndStructors(Tb710fuBattery, IOPMPowerSource)
OSDefineMetaClassAndStructors(AppleSmartBatteryPack, IOService)
OSDefineMetaClassAndStructors(AppleSmartBatteryBank, IOService)

// Called by Macos27Services.cpp before postModLoad (the constructor below is deferred, like the AES class).
extern "C" void tb710fu_battery_meta_init(void) __asm__("__GLOBAL__sub_I_Tb710fuBattery.cpp");

extern "C" void tb710fu_battery_report(void)
{
    IOSimpleLock *lock = __atomic_load_n(&gPowerSampleLock, __ATOMIC_ACQUIRE);
    if (!lock || !IOSimpleLockTryLock(lock)) {
        printf("TB710FU power: PMIC GLINK sample unavailable\n");
        return;
    }
    const PowerSample sample = gPowerSample;
    IOSimpleLockUnlock(lock);
    if (!sample.time) {
        printf("TB710FU power: waiting for first PMIC GLINK refresh\n");
        return;
    }

    uint64_t ageNs = 0;
    absolutetime_to_nanoseconds(mach_absolute_time() - sample.time, &ageNs);
    const Tb710fuBatterySnapshot &s = sample.readings;
    printf("TB710FU power: source=pmic-glink cycle=%u age_ms=%llu external=%d charging=%d\n",
           sample.cycle, (unsigned long long)(ageNs / 1000000),
           hasSampleFields(sample.valid, 1u << BmUsbOnline) ? s.external : -1,
           hasSampleFields(sample.valid, (1u << BmUsbOnline) | (1u << BmStatus)) ? s.charging : -1);
    printf("TB710FU power: adapter_type=%d source_w=%d usb_max_ua=%d usb_limit_ua=%d pd_verified=%d input_suspended=%d\n",
           s.adapter_type, s.source_watts, s.usb_max_ua, s.usb_limit_ua, s.pd_verified, s.input_suspended);
    printf("TB710FU power: usb_real_type=%d usb_max_uv=%d\n", s.usb_real_type, s.usb_max_uv);
    if (s.battery_power_valid) {
        printf("TB710FU power: battery_mv=%d battery_ma=%d battery_mw=%lld (negative=discharge)\n",
               s.voltage_mv, s.current_ma, (long long)s.voltage_mv * s.current_ma / 1000);
    } else {
        printf("TB710FU power: battery sample unavailable\n");
    }
    if (s.usb_power_valid) {
        printf("TB710FU power: usb_mv=%d usb_ma=%d usb_mw=%lld\n",
               s.adapter_mv, s.adapter_ma, (long long)s.adapter_mv * s.adapter_ma / 1000);
    } else {
        printf("TB710FU power: USB input sample unavailable (mv=%d ma=%d)\n", s.adapter_mv, s.adapter_ma);
    }
}

extern "C" void tb710fu_battery_start(void)
{
    uint32_t enabled = 0;
    if (!PE_parse_boot_argn("battery", &enabled, sizeof enabled) || !enabled) {
        printf("TB710FU battery: not requested (add battery=1)\n");
        return;
    }
    __atomic_store_n(&gPowerSampleLock, IOSimpleLockAlloc(), __ATOMIC_RELEASE);
    tb710fu_smc_publish();
    survey();
    Tb710fuBattery *battery = OSTypeAlloc(Tb710fuBattery);
    if (!battery || !battery->init() || !battery->attach(IOService::getPlatform())) {
        if (battery) battery->release();
        native_battery_stats[0] = -1;
        printf("TB710FU battery: service did not attach\n");
        return;
    }
    if (!battery->startBattery()) {
        native_battery_stats[0] = native_battery_stats[0] > 0 ? -native_battery_stats[0] - 1 : -1;
        battery->detach(IOService::getPlatform());
        battery->release();
        return;
    }
    battery->release();  // the platform's attachment keeps it
}
