// Included in Tb710fuBacklightPm.cpp to share its open-drain TLMM primitives.
// The pen has its own bus, pins, lock and saved pin state. No display I2C access.
struct PenDockIo {
    using Dock = Tb710fuPenDock;
    enum { InputCount = 3, PinCount = 9 };
    BlRegion gpio[PinCount];
    I2cBus bus;

    static unsigned number(unsigned i)
    {
        static constexpr unsigned pins[] = {
            Dock::Hall3, Dock::Hall4, Dock::Interrupt,
            Dock::Boost, Dock::Switch, Dock::Power, Dock::Sleep, Dock::Scan, Dock::OffState
        };
        return pins[i];
    }

    bool setup()
    {
        for (unsigned i = 0; i < PinCount; ++i) {
            if (!map_bl_region(TB710FU_TLMM_BASE + number(i) * TB710FU_TLMM_GPIO_STRIDE,
                               TB710FU_TLMM_GPIO_STRIDE, gpio[i]) ||
                rd32(gpio[i], 0) == UINT32_MAX) {
                for (unsigned j = 0; j <= i; ++j) unmap_bl_region(gpio[j]);
                return false;
            }
        }
        // Put the latch low before selecting output. Never pulse boost during init.
        for (unsigned i = 0; i < PinCount; ++i) {
            const uint32_t old = rd32(gpio[i], 0);
            const uint32_t mode = i < InputCount ? kTlmmPullUp : kTlmmDriveLow;
            if (i >= InputCount) wr32(gpio[i], 4, 0);
            wr32(gpio[i], 0, (old & ~0x3ffu) | mode);
        }
        return true;
    }

    int pin(unsigned which) const
    {
        for (unsigned i = 0; i < InputCount; ++i) {
            if (which != number(i)) continue;
            const uint32_t v = rd32(gpio[i], 4);
            return v == UINT32_MAX ? -1 : (int)(v & 1u);
        }
        return -1;
    }

    bool drive(unsigned which, bool high)
    {
        for (unsigned i = InputCount; i < PinCount; ++i) {
            if (which != number(i)) continue;
            const uint32_t value = high ? 2u : 0u;
            wr32(gpio[i], 4, value);
            const uint32_t readback = rd32(gpio[i], 4);
            return readback != UINT32_MAX && (readback & 2u) == value;
        }
        return false;
    }

    bool begin()
    {
        // QUP hub I2C3, SDA 70 / SCL 71. VDDIO is the existing ldob1 vote.
        uint32_t saved[2];
        return bb_prepare(bus, TB710FU_TLMM_BASE + 70u * TB710FU_TLMM_GPIO_STRIDE, saved);
    }

    void release() { bb_release(bus); }

    bool transfer(uint16_t reg, uint8_t &byte, bool write)
    {
        constexpr uint8_t address = TB710FU_CPS_I2C_ADDR << 1;
        bool ok = bb_start(bus) && bb_write_byte(bus, address) &&
                  bb_write_byte(bus, (uint8_t)(reg >> 8)) && bb_write_byte(bus, (uint8_t)reg);
        if (ok) {
            ok = write ? bb_write_byte(bus, byte) :
                (bb_start(bus) && bb_write_byte(bus, address | 1u) && bb_read_byte(bus, byte, false));
        }
        bb_stop(bus);
        return ok && bb_sda_in(bus);
    }

    bool get(uint16_t reg, uint8_t &value) { return transfer(reg, value, false); }
    bool put(uint16_t reg, uint8_t value)
    {
        // IRQ clear only. No firmware, voltage or operating-mode writes.
        return (reg == 9 || reg == 10) && transfer(reg, value, true);
    }
};

PenDockIo gDockIo{};
Tb710fuPenDock gDock{};
IOLock *gDockLock;
uint32_t gDockSleeping;
