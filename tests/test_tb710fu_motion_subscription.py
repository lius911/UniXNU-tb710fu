"""Replay the SSC worker and QRTR reports with an offline transport."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SENS = ROOT / "package/Tb710fuSensors"
ADSP = ROOT / "package/Tb710fuAdsp"

HEAD = r"""
// The bridge includes Darwin sysctl types. Some host runners request only
// POSIX names for unrelated fixtures in the same compiler environment.
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE 1
#endif
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "QcomQrtr.h"
#include "SensorsSsc.h"
constexpr uint32_t kQrtrSscPort = 10;
constexpr uint32_t kEvQrtrUp = 2, kEvQrtrRx = 1;
static void wakeVar(volatile uint32_t *, uint32_t) {}
static uint64_t clockMs = 100;
static bool dark, failSend;
static unsigned sends, hellos, announcements;
static uint64_t nowMs() { return clockMs; }
static bool tb710fu_backlight_is_off() { return dark; }
static void tb710fu_backlight_auto_lux(uint32_t) {}
static bool tb710fu_hid_accel_ready() { return false; }
static bool tb710fu_hid_als_ready() { return false; }
static void tb710fu_hid_als_report(uint32_t) {}
static void tb710fu_hid_accel_report(int, int, int) {}
struct Tb710fuPowerLink {};
static int tb710fu_power_link_send(Tb710fuPowerLink *, const uint8_t *packet, uint32_t) {
    ++sends;
    if (packet[4] == QCOM_QRTR_HELLO) ++hellos;
    if (packet[4] == QCOM_QRTR_NEW_SERVER) ++announcements;
    return failSend ? -1 : 0;
}
"""

SYSCTL = r"""
static bool readVector(const char *name, char *buf, size_t n) {
    assert(!strcmp(name, "kern.tb710fu_gravity") || !strcmp(name, "kern.tb710fu_accel"));
    int32_t v[3];
    int rc = strstr(name, "gravity") ? tb710fu_gravity_get_mms2(v) : tb710fu_accel_get_mms2(v);
    if (rc) snprintf(buf, n, "unavailable");
    else snprintf(buf, n, "%d,%d,%d", v[0], v[1], v[2]);
    return true;
}
"""

CHECKS = r"""
static void control(uint32_t type, uint32_t port = 7) {
    const uint32_t packet[] = {1, type, 2, QCOM_QRTR_PORT_CTRL, 0, 20, 1, QCOM_QRTR_PORT_CTRL,
                               type, SSC_QMI_SERVICE, 0, 2, port};
    qrtrLinkReceive(nullptr, (const uint8_t *)packet, sizeof(packet));
}

static void report(SscSuid id, uint32_t x, uint32_t y, uint32_t node = 2, uint32_t port = 7,
                   const char *discovery = nullptr, uint32_t z = 0, bool defer = false) {
    // QRTR DATA with a QMI report containing a real protobuf sensor sample.
    uint32_t packet[64] = {1, QCOM_QRTR_DATA, node, port, 0, 0, 1, kQrtrSscPort};
    auto *qmi = (uint8_t *)(packet + 8);
    SpbOut out;
    spb_out(&out, qmi + 12, 200);
    auto suid = spb_open(&out, 1);
    auto src = discovery ? ssc_suid_lookup : id;
    spb_put_fixed64(&out, 1, src.low); spb_put_fixed64(&out, 2, src.high);
    spb_close(&out, suid);
    auto ev = spb_open(&out, 2);
    spb_put_fixed32(&out, 1, discovery ? SSC_MSG_SUID_EVENT : SSC_MSG_SENSOR_EVENT);
    spb_put_fixed64(&out, 2, 19);
    auto sample = spb_open(&out, 3);
    if (discovery) {
        spb_put_string(&out, 1, discovery);
        auto target = spb_open(&out, 2);
        spb_put_fixed64(&out, 1, id.low); spb_put_fixed64(&out, 2, id.high);
        spb_close(&out, target);
    } else {
        for (auto value : {x, y, z}) spb_put_fixed32(&out, 1, value);
    }
    spb_close(&out, sample); spb_close(&out, ev);
    unsigned n = spb_done(&out); assert(n && n < 200);
    qmi[0] = SSC_QMI_INDICATION; qmi[3] = SSC_QMI_REPORT; qmi[5] = n + 5;
    qmi[7] = 2; qmi[8] = n + 2; qmi[10] = n;
    packet[5] = n + 12;
    qrtrLinkReceive(nullptr, (const uint8_t *)packet, 32 + packet[5]);
    if (!defer) serviceSensorQrtr();
}
int main() {
    auto tbReadQuarterTurn = [] { return tbReadQuarterTurnWith(readVector); };
    auto &q = gSens.qrtr;
    static QrtrPkt ring[kQrtrRingSlots];
    static Tb710fuPowerLink link;
    gSens.qrtrRing = ring;
    gSens.qrtrLink = &link;
    qcom_qrtr_init(&q, 1, qrtrSendPacket, nullptr);
    assert(!qcom_qrtr_add_service(&q, QCOM_SERVLOC_SERVICE, QCOM_SERVLOC_INSTANCE, 1, nullptr, nullptr));
    assert(!qcom_qrtr_add_client(&q, kQrtrSscPort, onSscReceive, nullptr));
    qrtrLinkState(nullptr, 1);
    failSend = true; step();
    assert(!q.hello_sent && hellos == 1 && q.tx_refused == 1);
    failSend = false; clockMs += 2999; step(); assert(hellos == 1);
    ++clockMs; step(); assert(hellos == 2 && q.hello_sent && !q.hello_received);
    clockMs += 6000; step(); assert(hellos == 2 && !gSens.snsUp);
    control(QCOM_QRTR_HELLO); control(QCOM_QRTR_NEW_SERVER); step();
    assert(hellos == 2 && announcements == 1 && q.hello_received && gSens.snsUp);
    const SscSuid accel{1, 2}, gravity{3, 4};
    const uint32_t nine = 0x41100000u;
    auto discover = [&] {
        report(accel, 0, 0, 2, q.remote[0].port, "accel");
        report(gravity, 0, 0, 2, q.remote[0].port, "gravity");
        gSens.suidFound = gSens.subSent = true; gSens.alsEvents = 1;
        step();
    };
    discover();
    report(gravity, nine, 0); report(accel, 0, nine);
    assert(tbReadQuarterTurn() == 0 && tb710fu_orientation_get_deg() == 90);
    dark = true; step();
    report(gravity, 0, nine); report(accel, nine, 0);
    assert(tbReadQuarterTurn() == -1 && tb710fu_orientation_get_deg() == -1);
    assert(gSens.gravEvents == 1 && gSens.accelEvents == 1);
    failSend = true; dark = false; step();
    assert(!gSens.gravSubSent && !gSens.accelSubSent);
    report(gravity, nine, 0); assert(!gSens.gravValid);
    failSend = false;
    unsigned before = sends;
    clockMs += 2999; step(); assert(sends == before);
    clockMs++; step(); assert(sends == before + 2);
    report(accel, 0, nine);
    assert(tbReadQuarterTurn() == 1 && tb710fu_orientation_get_deg() == 0);
    // Gravity alone has not produced a first sample. A failed retry
    // doesn't invalidate the successful request already in flight.
    failSend = true; clockMs += 3000; report(accel, 0, nine);
    step(); assert(sends == before + 3);
    report(gravity, nine, 0); assert(tbReadQuarterTurn() == 0);
    failSend = false; clockMs += 2999; step(); assert(sends == before + 3);
    control(QCOM_QRTR_NEW_SERVER, 8); control(QCOM_QRTR_DEL_SERVER); step();
    assert(tbReadQuarterTurn() == -1 && gSens.snsPort == 8);
    discover();
    report(gravity, nine, 0); report(accel, nine, 0, 3, 8);
    assert(tbReadQuarterTurn() == -1);
    report(accel, 0, nine, 2, 8); assert(tbReadQuarterTurn() == 1);
    control(QCOM_QRTR_DEL_SERVER, 8); step();
    assert(!gSens.snsUp && tbReadQuarterTurn() == -1);
    control(QCOM_QRTR_NEW_SERVER, 8); step(); discover();
    report(gravity, nine, 0, 2, 8); assert(tbReadQuarterTurn() == 0);
    q.resume_owed = 1;
    qrtrLinkState(nullptr, 0); before = sends; step(); report(gravity, nine, 0, 2, 8);
    assert(tbReadQuarterTurn() == -1 && !gSens.gravSubSent && !gSens.accelSubSent);
    assert(!q.remote_count && !q.hello_sent && !q.hello_received && !q.resume_owed);
    assert(!gSens.snsUp && sends == before && q.remote_node == QCOM_QRTR_NODE_BROADCAST);
    control(QCOM_QRTR_NEW_SERVER, 9); step(); assert(!gSens.snsUp);
    qrtrLinkState(nullptr, 1); failSend = true; step();
    assert(!q.hello_sent && hellos == 3 && !gSens.snsUp);
    // The peer's HELLO triggers the router's own successful reply before retry time.
    failSend = false; control(QCOM_QRTR_HELLO); step();
    assert(q.hello_sent && q.hello_received && announcements == 2 && hellos == 4);
    clockMs += 3000; step(); assert(hellos == 4 && !gSens.snsUp);
    control(QCOM_QRTR_NEW_SERVER, 8); step(); discover();
    report(accel, 0, nine, 2, 8); assert(tbReadQuarterTurn() == 1);
    assert(gSens.accelEvents == 5 && gSens.gravEvents == 3);
    report(gravity, nine, 0, 2, 8);
    before = sends;
    discover(); assert(sends == before && tbReadQuarterTurn() == 0);
    const SscSuid nextGravity{5, 6}, nextAccel{7, 8};
    report(nextGravity, 0, 0, 2, 7, "gravity"); // previous service
    assert(gSens.gravValid && tbReadQuarterTurn() == 0);
    report(nextGravity, 0, 0, 2, 8, "gravity");
    assert(!gSens.gravValid && gSens.accelValid && tbReadQuarterTurn() == 1);
    step(); assert(sends == before + 1);
    report(gravity, nine, 0, 2, 8); assert(!gSens.gravValid);
    report(nextGravity, nine, 0, 2, 8); assert(tbReadQuarterTurn() == 0);
    report(nextAccel, 0, 0, 2, 8, "accel");
    assert(!gSens.accelValid && gSens.gravValid && tbReadQuarterTurn() == 0);
    step(); assert(sends == before + 2);
    report(nextAccel, 0, nine, 2, 8); assert(gSens.accelValid);

    // No service change. Keep both streams alive beyond the config timeout.
    auto portrait = [&] { report(nextAccel, 0, nine, 2, 8); };
    auto landscape = [&] { report(nextGravity, nine, 0, 2, 8); };
    before = sends;
    for (int i = 1; i <= 80; ++i) {
        clockMs += 50; portrait();
        if (i % 2 == 0) landscape();
        step(); assert(sends == before && tbReadQuarterTurn() == 0);
    }
    // A silent gravity stream must stop masking live portrait acceleration.
    for (int i = 1; i < 60; ++i) {
        clockMs += 50; portrait(); step();
        assert(sends == before && tbReadQuarterTurn() == (i < 20 ? 0 : 1));
    }
    clockMs += 49;
    report(nextGravity, 0x7fc00000u, 0, 2, 8); // NaN is not a sample
    step(); assert(sends == before && tbReadQuarterTurn() == 1);
    failSend = true; ++clockMs; portrait(); step();
    assert(tbReadQuarterTurn() == 1 && tb710fu_orientation_get_deg() == 0);
    assert(!gSens.gravValid && gSens.accelValid && sends == before + 1);
    failSend = false;
    clockMs += 2999; step(); assert(sends == before + 1);
    // Both sources are now silent. One gravity retry and one accel retry.
    ++clockMs; step();
    assert(sends == before + 3 && !gSens.accelValid && !gSens.gravValid);
    assert(tbReadQuarterTurn() == -1 && tb710fu_orientation_get_deg() == -1);
    landscape(); step();
    assert(tbReadQuarterTurn() == 0 && tb710fu_orientation_get_deg() == 90);
    clockMs += 3000; landscape(); step();
    assert(sends == before + 4 && gSens.gravValid && !gSens.accelValid);
    portrait(); step();
    assert(gSens.accelValid && gSens.gravValid && tbReadQuarterTurn() == 0);
    // Accel alone expires without disturbing live gravity or resending it.
    clockMs += 3000; landscape(); step();
    assert(sends == before + 5 && !gSens.accelValid && gSens.gravValid);
    assert(tbReadQuarterTurn() == 0 && tb710fu_orientation_get_deg() == 90);
    const auto accelEvents = gSens.accelEvents, gravEvents = gSens.gravEvents;
    dark = true; step(); before = sends;
    clockMs += 6000; landscape(); portrait(); step();
    assert(sends == before && tbReadQuarterTurn() == -1 && tb710fu_orientation_get_deg() == -1);
    assert(gSens.accelEvents == accelEvents && gSens.gravEvents == gravEvents);
    dark = false; step(); assert(tbReadQuarterTurn() == -1);
    portrait(); step(); assert(tbReadQuarterTurn() == 1 && tb710fu_orientation_get_deg() == 0);

    // Same-address withdrawal and return in a single drain must lose the old subscription.
    control(QCOM_QRTR_DEL_SERVER, 8); control(QCOM_QRTR_NEW_SERVER, 8); step();
    assert(gSens.snsUp && !gSens.accelSuidFound && !gSens.gravSuidFound);
    assert(!gSens.accelSubSent && !gSens.gravSubSent && tbReadQuarterTurn() == -1);
    discover(); report(accel, 0, nine, 2, 8); assert(tbReadQuarterTurn() == 1);
    // Down/up coalesced between worker turns. Keep only the new link's first announcement.
    const auto priorRx = q.rx_packets;
    control(QCOM_QRTR_NEW_SERVER, 9);
    qrtrLinkState(nullptr, 0); qrtrLinkState(nullptr, 1);
    before = sends;
    assert(qcom_qrtr_send_data(&q, kQrtrSscPort, 2, 8, nullptr, 0) && sends == before);
    control(QCOM_QRTR_HELLO); control(QCOM_QRTR_NEW_SERVER, 8); step();
    assert(q.rx_packets == priorRx + 2 && q.remote_count == 1 && q.remote[0].port == 8);
    assert(gSens.snsUp && gSens.snsPort == 8 && !gSens.accelSubSent && tbReadQuarterTurn() == -1);
    assert(q.local_count == 2 && announcements == 3 && hellos == 5 && q.tx_refused >= 2);
    discover(); report(gravity, nine, 0, 2, 8); assert(tbReadQuarterTurn() == 0);

    // A coherent vector expires at 1 s, independently of the worker.
    int32_t v[3] = {};
    assert(!tb710fu_gravity_get_mms2(v) && v[0] == 9000 && v[1] == 0 && v[2] == 0);
    ++gSens.gravSample.sequence;
    assert(tb710fu_gravity_get_mms2(v) == -1);
    ++gSens.gravSample.sequence;
    clockMs += 999; assert(tb710fu_orientation_get_deg() == 90);
    ++clockMs; assert(tb710fu_orientation_get_deg() == -1);
    const auto delivered = gSens.gravEvents;
    report(gravity, nine, 0, 2, 8, nullptr, 0, true);
    clockMs += 1000; step();
    assert(gSens.gravEvents == delivered && tbReadQuarterTurn() == -1);
    report(accel, 0, nine, 2, 8);
    report(gravity, nine, 0, 2, 8, nullptr, nine);
    assert(tb710fu_orientation_get_deg() == -1 && tbReadQuarterTurn() == -1);
    report(gravity, nine | 0x80000000u, 0, 2, 8); assert(tb710fu_orientation_get_deg() == 270);
    report(gravity, 0, nine | 0x80000000u, 2, 8); assert(tb710fu_orientation_get_deg() == 180);

    // A refused automatic HELLO reply also starts the retry interval.
    qrtrLinkState(nullptr, 0); qrtrLinkState(nullptr, 1);
    assert(tb710fu_orientation_get_deg() == -1); // no worker pass since the link changed
    failSend = true; control(QCOM_QRTR_HELLO); step();
    assert(hellos == 6 && !q.hello_sent && q.hello_received && !gSens.snsUp);
    failSend = false; clockMs += 2999; step(); assert(hellos == 6);
    ++clockMs; step(); assert(hellos == 7 && q.hello_sent);
    qrtrLinkState(nullptr, 1); clockMs += 6000; step(); assert(hellos == 7);
}
"""


class MotionSubscription(unittest.TestCase):
    def test_motion(self):
        source = (SENS / "Tb710fuSensors.cpp").read_text()
        motion = (ROOT / "tools/tb710fu-touch-suite/OPDTouchControl/TB710FUMotion.h").read_text()

        def part(start, end):
            i = source.index(start)
            return source[i:source.index(end, i)]

        parts = [
            HEAD, "#include <initializer_list>",
            part("struct QrtrPkt {", "struct SensorsState {"), "struct SensorsState {",
            part("Tb710fuPowerLink *qrtrLink", "static inline void dsb()"),
            part("static bool floatBitsToMilliLux(", "// Apps SMMU"),
            part("static void qrtrLinkState(", "static void onServlocReceive("),
            part("static bool sendSscRequest(", "static void sscWorker("),
            "static void step() {", part("serviceSensorQrtr();", "// Seed AppleHIDALS"), "}",
            part('extern "C" int tb710fu_accel_get_mms2(', 'extern "C" int tb710fu_gyro_get_mrads('),
            part('extern "C" int32_t tb710fu_orientation_get_deg(', 'extern "C" size_t tb710fu_sensors_report('),
            SYSCTL, motion[motion.index("static inline int tbQuarterTurn("):], CHECKS,
        ]
        with tempfile.TemporaryDirectory() as tmp:
            cpp = Path(tmp) / "motion.cpp"
            cpp.write_text("\n".join(parts))
            exe = cpp.with_suffix(".exe")
            cmd = shlex.split(os.environ.get("CXX", "c++")) + shlex.split(os.environ.get("CXXFLAGS", ""))
            objects = []
            for src in (SENS / "SensorsSsc.c", SENS / "SensorsPb.c", ADSP / "QcomQrtr.c"):
                obj = Path(tmp) / (src.stem + ".o")
                subprocess.run([*cmd, "-x", "c", "-c", str(src), "-o", str(obj)], check=True)
                objects.append(str(obj))
            subprocess.run([*cmd, "-std=c++17", "-I", str(SENS), "-I", str(ADSP),
                            str(cpp), *objects, "-o", str(exe)], check=True)
            subprocess.run([str(exe)], check=True)


if __name__ == "__main__":
    unittest.main()
