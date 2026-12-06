#include "include/csmc.h"
#include "../../../smc.h"

int csmc_open(void) { return smc_open(); }
int csmc_fan_count(void) { return fan_count(); }
int csmc_fan_value(int fan, const char *what, float *out) { return fan_value(fan, what, out); }
int csmc_fan_mode(int fan) { return fan_mode(fan); }
int csmc_fan_mode_raw(int fan) { return fan_mode_raw(fan); }
int csmc_mode_key(char out[5]) { return fan_md_key(0, out); }
int csmc_ftst(void) { return fan_ftst(); }

int csmc_scan_sensors(uint32_t *keys, int capacity) {
  int total = smc_key_count(), found = 0;
  if (total < 0 || total > 100000) return -1;  // #KEY implausible: as in fancurve, retry instead of scanning millions
  for (int i = 0; i < total && found < capacity; i++) {
    uint32_t key; SMCKeyInfo info; char name[5];
    if (smc_key_at((uint32_t)i, &key) || smc_info(key, &info)) continue;
    if (info.dataType != smc_key("flt ") || info.dataSize != 4) continue;
    smc_name(key, name);
    if (is_chip_sensor(name)) keys[found++] = key;
  }
  return found;
}

int csmc_read_sensor(uint32_t key, float *out) { return smc_float_key(key, out); }
