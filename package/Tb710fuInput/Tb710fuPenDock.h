// TB710FU pen transmitter. Only an awake worker with a serialized bus may tick.
// The bus exposes raw inputs, not the logical hall-notifier values.
#pragma once
#include "Tb710fuCps8601.h"

struct Tb710fuPenDock {
    enum Phase { Off, Waiting, Starting, On, Stopped } phase;
    enum Pin { Power = 13, Switch = 10, Boost = 108, Interrupt = 12,
               Sleep = 15, Scan = 85, OffState = 111, Hall3 = 163, Hall4 = 200 };
    uint64_t dueMs;
    tb710fu_cps_sample sample;
    int hall;
    const char *reason;
    bool identitySeen, docked;

    // Publish both Hall bits and their sampling time in one word. A raw
    // mask is independent of the latched position and charger state.
    uint64_t hallSample(uint64_t ms) const {
        return hall < 0 || !ms ? 0 : (ms << 2) | unsigned(hall);
    }
    static int hallStatus(uint64_t sample, uint64_t now, int *ageMs) {
        const uint64_t stamp = sample >> 2;
        if (!ageMs) return -1;
        *ageMs = -1;
        if (!stamp || stamp > now || now - stamp > 500u) return -1;
        *ageMs = int(now - stamp);
        return int(sample & 3u);
    }

    // Expose only the confirmed position and the presence of an identity
    // packet in this docking session. Never request its address bytes.
    unsigned activity() const
    {
        if (hall < 0) return 0;
        if (hall == 0) return 1;
        if (!docked) return 0;
        return phase == On && identitySeen ? 3u : 2u;
    }

    template<class Bus> void stop(Bus &bus, Phase next, const char *why)
    {
        if (phase == Starting || phase == On) {
            bus.drive(Boost, false);
            bus.drive(Switch, false);
            bus.drive(Power, false);
            bus.release();
        }
        phase = next;
        identitySeen = false;
        reason = why;
        sample = {TB710FU_CPS_UNKNOWN, -1};
    }

    template<class Bus> static bool read16(Bus &bus, uint16_t reg, uint16_t &out)
    {
        uint8_t lo, hi;
        if (!bus.get(reg, lo) || !bus.get(reg + 1, hi)) return false;
        out = (uint16_t)(lo | (uint16_t)hi << 8);
        return true;
    }

    // A null result means the transmitter can stay on. Keep the reason for
    // stopping until full removal, without saving an identity packet.
    template<class Bus> const char *service(Bus &bus)
    {
        uint16_t id, flags;
        if (!read16(bus, TB710FU_CPS_REG_ID, id)) return "id-read";
        if (id != TB710FU_CPS_CHIP_ID) return "chip-id";
        if (!read16(bus, TB710FU_CPS_REG_IRQ, flags)) return "irq-read";

        // Cut power without further bus traffic on EPT, timeouts, dock errors
        // or an unrecognized high interrupt. Bits 0..4 are startup/negotiation.
        if (flags & TB710FU_CPS_IRQ_TX_STOP) return "tx-stop";
        if (flags & TB710FU_CPS_IRQ_DOCK_ERROR) return "dock-fault";
        if (flags & TB710FU_CPS_IRQ_EPT) return "ept";
        if (flags & 0xffc0u) return "irq-fault";
        if (flags & TB710FU_CPS_IRQ_ASK) {
            uint8_t prefix[5] = {};
            constexpr uint16_t reg = TB710FU_CPS_REG_ASK;
            if (!bus.get(reg, prefix[0]) || !bus.get(reg + 1, prefix[1])) return "ask-read";
            // Command 1 carries an address. Never read the identity payload.
            if (prefix[1] == 2 && (!bus.get(reg + 2, prefix[2]) ||
                                   !bus.get(reg + 4, prefix[4]))) return "ask-read";
            tb710fu_cps_sample status;
            switch (tb710fu_cps_decode(id, flags, prefix, sizeof(prefix), &status)) {
            case TB710FU_CPS_STATUS:
                if (status.charge == TB710FU_CPS_HOT) return "hot";
                if (status.charge == TB710FU_CPS_COLD) return "cold";
                if (status.percent == 100 || status.charge == TB710FU_CPS_FULL) return "full";
                if (status.charge == TB710FU_CPS_UNKNOWN) return "unknown-status";
                sample = status;
                break;
            case TB710FU_CPS_IDENTITY:
                identitySeen = true;
                break;
            case TB710FU_CPS_NOTICE:
                break;
            case TB710FU_CPS_STOP:
                return "pen-stop";
            default:
                return "ask-format";
            }
        }
        // Only acknowledge flags actually consumed, byte-wise like the board.
        if (flags && (!bus.put(0x0009, (uint8_t)flags) ||
                      !bus.put(0x000a, (uint8_t)(flags >> 8)))) return "irq-ack";
        return nullptr;
    }

    template<class Bus> void tick(Bus &bus, uint64_t ms, bool enabled, bool awake)
    {
        if (!awake || !enabled) {
            if (phase != Stopped) stop(bus, Off, !awake ? "asleep" : "disabled");
            docked = false;
            hall = -1;
            return;
        }
        const int previous = hall;
        hall = tb710fu_cps_hall_mask(bus.pin(Hall3), bus.pin(Hall4));
        // During removal one magnet may release before the other. Keep a
        // previously confirmed position through that intermediate sample.
        if (hall <= 0) docked = false;
        if (hall == 3) docked = true;
        // A fault stays off until both sensors have seen removal. A switch
        // toggle, half-detach or sleep transition must not retrigger a fault.
        if (hall == 0) { stop(bus, Off, "removed"); return; }
        if (phase == Stopped) return;
        if (hall < 0) { stop(bus, Stopped, "hall-read"); return; }
        // Stock hall_cps_notify enables both halls immediately. Either single
        // orientation waits 50 ticks at CONFIG_HZ=250. Restart that interval
        // on every change, dropping the previous drive before reversing.
        if (hall != 3 && (phase == Off || previous != hall)) {
            stop(bus, Waiting, previous > 0 ? "changed" : "settling");
            dueMs = ms + 200;
            return;
        }
        if (phase == Waiting && hall != 3 && ms < dueMs) return;
        docked = true;
        if (phase == Off || phase == Waiting) {
            sample = {TB710FU_CPS_UNKNOWN, -1};
            if (!bus.begin()) { stop(bus, Stopped, "bus-init"); return; }
            phase = Starting;
            reason = nullptr;
            if (!bus.drive(Power, true) || !bus.drive(Switch, true) || !bus.drive(Boost, true)) {
                stop(bus, Stopped, "gpio-drive");
                return;
            }
            dueMs = ms + 20;  // CPS8601 power-on settling time
            return;
        }
        if (phase == Starting && ms < dueMs) return;
        const int irq = bus.pin(Interrupt);
        if (irq < 0) { stop(bus, Stopped, "irq-pin"); return; }
        // An idle IRQ must not keep a disconnected or failed bus alive.
        if (phase == On && irq == 1 && ms < dueMs) return;
        if (const char *why = service(bus)) {
            stop(bus, Stopped, why);
            return;
        }
        const int after = tb710fu_cps_hall_mask(bus.pin(Hall3), bus.pin(Hall4));
        if (after != hall) {
            hall = after;
            if (hall <= 0) docked = false;
            stop(bus, Stopped, after < 0 ? "hall-read" : "hall-changed");
            return;
        }
        phase = On;
        dueMs = ms + 250;
    }
};
