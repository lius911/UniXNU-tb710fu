"""Replay PON and independent volume GPIO samples through the board key filter."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest


INPUT = Path(__file__).resolve().parents[1] / "package/Tb710fuInput"

REPLAY = r"""
#include "Tb710fuKeys.h"
#include "Tb710fuInputHardware.h"
#include <stdio.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "%d: %s\n", __LINE__, #expr); return 1; } } while (0)
static struct tb710fu_key_filter filter;
static struct tb710fu_keys keys = {1, 2, 1, 1};
static unsigned pon_reads, gpio_reads;
static int pon_error, gpio_error;
static uint8_t pon, gpio;

int tb710fu_spmi_find_apid(const struct tb710fu_spmi *s, uint32_t ppid, int *apid)
{
    (void)s; (void)ppid; (void)apid;
    return 3;
}

int tb710fu_spmi_read8(const struct tb710fu_spmi *s, int apid, uint8_t reg, uint8_t *value)
{
    (void)s; (void)reg;
    if (apid == keys.pon_apid) {
        ++pon_reads;
        if (!pon_error) *value = pon;
        return pon_error;
    }
    ++gpio_reads;
    if (!gpio_error) *value = gpio;
    return gpio_error;
}

static int poll_keys(uint8_t raw_pon, int up, uint8_t expected, uint8_t fresh)
{
    unsigned before = pon_reads, before_gpio = gpio_reads;
    uint8_t sample = 0;
    pon = raw_pon;
    gpio_error = up < 0 ? 2 : 0;
    gpio = up ? 0 : TB710FU_PM_GPIO_RT_STS_LOW;
    int rc = tb710fu_keys_sample(NULL, &keys, &sample);
    CHECK(pon_reads == before + 1);
    CHECK(gpio_reads == before_gpio + (keys.have_gpio && !pon_error));
    CHECK(rc == pon_error);
    if (!rc) CHECK(tb710fu_key_filter_step(&filter, sample, 0, 0) == fresh);
    CHECK(filter.stable == expected);
    return 0;
}

int main(void)
{
    const uint8_t power = TB710FU_KEY_SAMPLE_POWER, up = TB710FU_KEY_SAMPLE_VOLUME_UP;
    const uint8_t both = power | TB710FU_KEY_SAMPLE_VOLUME_DOWN;
    const uint8_t p = TB710FU_PON_GEN3_KPDPWR, pd = p | TB710FU_PON_GEN3_RESIN;
    /* GPIO failure cannot discard a new power press or its release. */
    CHECK(!poll_keys(p, -1, 0, 0));
    CHECK(!poll_keys(p, -1, power, power));
    CHECK(!poll_keys(0, -1, power, 0));
    CHECK(!poll_keys(0, 0, 0, 0));
    /* A GPIO error breaks the run of matching press samples. */
    CHECK(!poll_keys(0, 1, 0, 0));
    CHECK(!poll_keys(0, -1, 0, 0));
    CHECK(!poll_keys(0, 1, 0, 0));
    CHECK(!poll_keys(0, 1, up, up));
    /* Keep held volume up stable while both PON keys change. */
    CHECK(!poll_keys(pd, 1, up, 0));
    CHECK(!poll_keys(pd, -1, up | both, both));
    CHECK(!poll_keys(pd, -1, up | both, 0));
    CHECK(!poll_keys(pd, 0, up | both, 0));
    CHECK(!poll_keys(pd, -1, up | both, 0));
    CHECK(!poll_keys(pd, 0, up | both, 0));
    CHECK(!poll_keys(pd, 0, both, 0));
    pon_error = 1;
    CHECK(!poll_keys(0, 1, both, 0));
    pon_error = 0;
    keys.have_gpio = 0;
    CHECK(!poll_keys(0, 0, both, 0));
    CHECK(!poll_keys(0, 0, 0, 0));
    return 0;
}
"""


class PowerKeysTest(unittest.TestCase):
    def test_independent_gpio_read_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "keys.c"
            source.write_text(REPLAY, encoding="ascii")
            exe = Path(tmp) / ("keys.exe" if os.name == "nt" else "keys")
            cc = shlex.split(os.environ.get("CC", "cc"))
            subprocess.run([*cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(INPUT),
                            str(source), str(INPUT / "Tb710fuKeys.c"), "-o", str(exe)], check=True)
            subprocess.run([str(exe)], check=True)


if __name__ == "__main__":
    unittest.main()
