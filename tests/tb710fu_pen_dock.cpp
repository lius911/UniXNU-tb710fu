// c++ -std=c++17 -Ipackage/Tb710fuInput tests/tb710fu_pen_dock.cpp
#include <cassert>
#include <cstdio>
#include <cstring>
#include "Tb710fuPenDock.h"

using Dock = Tb710fuPenDock;

struct Mock {
    int h3 = 0, h4 = 0, irq = 0, fail = -1, count = 0;
    int badPin = -1;
    bool changeDuringRead = false;
    bool tx = false, mapped = false, mapFailed = false;
    uint8_t reg[256] = {1, 0x86};
    int log[40] = {}, n = 0;

    int pin(int p) const {
        assert(p == 163 || p == 200 || p == 12);
        return p == 163 ? h3 : p == 200 ? h4 : irq;
    }
    bool begin() {
        assert(!mapped);
        mapped = !mapFailed;
        return mapped;
    }
    void release() { assert(!tx && mapped); mapped = false; }
    bool drive(int p, bool on) {
        assert(mapped && (p == 108 || p == 13 || p == 10));
        assert(n < 40);
        if (p == 108) tx = on;
        log[n++] = on ? p : -p;
        return p != badPin || !on;
    }
    bool get(int r, uint8_t &v) {
        assert(mapped && tx);
        assert(r == 0 || r == 1 || r == 7 || r == 8 || r == 64 || r == 65 || r == 66 || r == 68);
        if (++count == fail) return false;
        if (changeDuringRead) h3 = h4 = 1;
        v = reg[r];
        return true;
    }
    bool put(int r, uint8_t v) {
        assert(mapped && tx && (r == 9 || r == 10));
        if (++count == fail) return false;
        assert(reg[r - 2] == v);
        reg[r - 2] &= ~v;
        return true;
    }
    void status(int cmd) {
        reg[7] = 0x20;
        reg[64] = 0x84;
        reg[65] = cmd;
        reg[66] = 1;
        reg[68] = 67;
    }
};

static void dock(Dock &p, Mock &m) {
    p.tick(m, 0, true, true);
    assert(m.n == 3 && m.log[0] == 13 && m.log[1] == 10 && m.log[2] == 108);
    p.tick(m, 19, true, true);
    assert(!m.count && p.phase == Dock::Starting);
    p.tick(m, 20, true, true);
}

static void latched(Dock &p, Mock &m) {
    assert(!m.tx && !m.mapped && p.phase == Dock::Stopped && m.n == 6);
    assert(m.log[3] == -108 && m.log[4] == -10 && m.log[5] == -13);
    p.tick(m, 60, false, true);
    assert(p.activity() == 0);
    p.tick(m, 70, true, false);
    assert(p.activity() == 0);
    m.h3 = 1;
    p.tick(m, 80, true, true);
    m.h3 = 0;
    p.tick(m, 100, true, true);
    assert(m.n == 6 && !m.tx);
    m.h3 = m.h4 = 1;
    p.tick(m, 120, true, true);
    assert(p.phase == Dock::Off);
    assert(p.activity() == 1);
}

int main() {
    Dock observed{};
    int age;
    for (int mask = -1; mask <= 3; ++mask) {
        observed.hall = mask;
        auto sample = observed.hallSample(1000);
        assert(Dock::hallStatus(sample, 1000, &age) == mask);
        assert(age == (mask < 0 ? -1 : 0));
        assert(Dock::hallStatus(sample, 1500, &age) == mask);
        assert(age == (mask < 0 ? -1 : 500));
        assert(Dock::hallStatus(sample, 1501, &age) == -1 && age == -1);
        assert(Dock::hallStatus(sample, 999, &age) == -1 && age == -1);
    }
    int cases = 0;
    {
        // R3: two reads from one single-magnet attachment after a location alert.
        Mock m;
        Dock d{};
        m.h4 = 1;
        m.reg[8] = TB710FU_CPS_IRQ_DOCK_ERROR >> 8;
        d.tick(m, 0, true, true);
        d.tick(m, 200, true, true);
        d.tick(m, 220, true, true);
        assert(d.reason && std::strcmp(d.reason, "dock-fault") == 0);
        assert(d.phase == Dock::Stopped && d.hall == 1 && d.activity() == 2);
        assert(!m.tx && !m.mapped && !d.identitySeen);
        assert(d.sample.charge == TB710FU_CPS_UNKNOWN && d.sample.percent == -1);
        const int reads = m.count;
        d.tick(m, 151220, true, true);
        assert(m.count == reads && m.n == 6 && d.activity() == 2);
        m.h3 = 1;
        d.tick(m, 151240, true, true);
        assert(d.phase == Dock::Off && d.activity() == 1);
        cases++;
    }
    {
        Mock lift;
        Dock d{};
        dock(d, lift);
        assert(d.activity() == 2);
        lift.h3 = 1;
        d.tick(lift, 30, true, true);
        assert(d.phase == Dock::Waiting && d.activity() == 2);
        lift.h4 = 1;
        d.tick(lift, 60, true, true);
        assert(d.activity() == 1);
        cases++;
    }
    for (int a = -1; a <= 1; a++) for (int b = -1; b <= 1; b++)
    for (int e = 0; e < 2; e++) for (int w = 0; w < 2; w++) {
        Dock p{};
        Mock m;
        m.h3 = a;
        m.h4 = b;
        p.tick(m, 0, e, w);
        assert(m.tx == (a == 0 && b == 0 && e && w));
        cases++;
    }
    for (int i = 0; i < 4; i++) for (int t = 1; t <= 21; t += 20) {
        Mock m;
        Dock p{};
        p.tick(m, 0, true, true);
        if (t > 20) p.tick(m, 20, true, true);
        if (i == 0) m.h3 = 1;
        if (i == 1) m.h4 = 1;
        p.tick(m, t, i != 2, i != 3);
        assert(!m.tx && !m.mapped && m.n == 6);
        assert(p.phase == (i < 2 ? Dock::Waiting : Dock::Off));
        cases++;
    }
    for (int side = 1; side <= 2; ++side) {
        for (int action = 0; action < 9; ++action) {
            Mock m;
            Dock p{};
            m.h3 = side == 2;
            m.h4 = side == 1;
            p.tick(m, 17, true, true);
            p.tick(m, 216, true, true);
            assert(p.hall == side && p.phase == Dock::Waiting && !m.tx && !m.mapped && !m.n);
            assert(p.activity() == 0);
            if (action < 4) {
                if (action == 0) m.h3 = m.h4 = 1;
                if (action == 1) { m.h3 ^= 1; m.h4 ^= 1; }
                p.tick(m, 217, action != 2, action != 3);
                assert(!m.tx && !m.mapped && !m.n);
                if (action == 0) { m.h3 = side == 2; m.h4 = side == 1; }
                p.tick(m, 218, true, true);
                p.tick(m, 416, true, true);
                assert(!m.tx && !m.n);
                p.tick(m, 418, true, true);
                assert(m.tx && m.n == 3);
            } else {
                if (action == 4) m.h3 = m.h4 = 0;
                p.tick(m, 217, true, true);
                assert(m.tx && p.phase == Dock::Starting && m.n == 3);
                m.status(2);
                if (action == 5) m.reg[66] = TB710FU_CPS_HOT;
                if (action == 6) m.changeDuringRead = true;
                p.tick(m, 236, true, true);
                assert(!m.count);
                p.tick(m, 237, true, true);
                if (action == 5 || action == 6) {
                    assert(!m.tx && !m.mapped && p.phase == Dock::Stopped);
                    assert(!strcmp(p.reason, action == 5 ? "hot" : "hall-changed"));
                    m.h3 = side == 1; m.h4 = side == 2;
                    p.tick(m, 500, true, true);
                    p.tick(m, 720, true, true);
                    assert(!m.tx && p.phase == Dock::Stopped);
                } else {
                    assert(m.tx && p.phase == Dock::On && !p.reason && p.sample.percent == 67);
                    if (action == 7) {
                        m.h3 ^= 1; m.h4 ^= 1;
                        p.tick(m, 240, true, true);
                        p.tick(m, 439, true, true);
                        assert(!m.tx && !m.mapped && m.n == 6 && p.phase == Dock::Waiting);
                        p.tick(m, 440, true, true);
                        assert(m.tx && p.hall == 3 - side && m.n == 9);
                    }
                    p.tick(m, 500, true, false);
                    assert(!m.tx && !m.mapped && !strcmp(p.reason, "asleep"));
                }
            }
            m.h3 = m.h4 = 1;
            p.tick(m, 750, true, true);
            assert(!m.tx && !m.mapped && p.phase == Dock::Off && !strcmp(p.reason, "removed"));
            cases++;
        }
    }
    for (int fail = 1; fail <= 10; fail++) {
        Mock m;
        Dock p{};
        m.status(2);
        m.fail = fail;
        dock(p, m);
        latched(p, m);
        cases++;
    }
    for (int bit = 6; bit < 16; bit++) {
        Mock m;
        Dock p{};
        m.reg[7 + bit / 8] = 1u << (bit % 8);
        dock(p, m);
        latched(p, m);
        cases++;
    }
    for (int f = 0; f < 13; f++) {
        Mock m;
        Dock p{};
        m.status(2);
        switch (f) {
        case 0: m.reg[0] = 0; break;
        case 1: m.reg[1] = 0; break;
        case 2: m.reg[64] = 0; break;
        case 3: m.reg[65] = 3; break;
        case 4: m.reg[65] = 0; break;
        case 5: m.reg[66] = 7; break;
        case 6: m.reg[68] = 101; break;
        case 7: m.reg[68] = 100; break;
        case 8: m.reg[66] = 2; break;
        case 9: m.reg[66] = 3; break;
        case 10: m.reg[66] = 4; break;
        case 11: m.reg[66] = 6; break;
        case 12: m.irq = -1; break;
        }
        dock(p, m);
        latched(p, m);
        cases++;
    }
    const int failedPins[] = {0, 13, 10, 108};
    for (int pin : failedPins) {
        Mock m;
        Dock p{};
        m.badPin = pin;
        m.mapFailed = !pin;
        p.tick(m, 0, true, true);
        assert(!m.tx && !m.mapped && p.phase == Dock::Stopped);
        cases++;
    }
    Mock m;
    Dock p{};
    m.irq = 1;
    dock(p, m);
    assert(p.phase == Dock::On && p.sample.percent == -1);
    assert(p.activity() == 2);
    m.status(1);
    m.irq = 0;
    p.tick(m, 40, true, true);
    assert(p.sample.percent == -1 && m.tx);
    assert(p.activity() == 3);
    m.status(2);
    p.tick(m, 60, true, true);
    assert(p.sample.percent == 67 && m.tx && m.reg[7] == 0);
    assert(p.activity() == 3);
    m.status(3);
    p.tick(m, 80, true, true);
    assert(p.activity() == 2 && !p.identitySeen);
    latched(p, m);
    assert(p.sample.percent == -1);
    Mock idle;
    Dock p2{};
    idle.irq = 1;
    dock(p2, idle);
    idle.reg[0] = 0;
    p2.tick(idle, 269, true, true);
    assert(idle.tx);
    p2.tick(idle, 270, true, true);
    latched(p2, idle);
    printf("PASS %d dock cases\n", cases + 2);
}
