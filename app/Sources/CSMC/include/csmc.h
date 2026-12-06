// Read-only access to the SMC for Fan Monitor. Nothing here writes.
#ifndef CSMC_H
#define CSMC_H

#include <stdint.h>

// 0 when the SMC is open, -1 otherwise.
int csmc_open(void);
// Number of fans, 0 when there are none, -1 when not readable.
int csmc_fan_count(void);
// what: "Ac" current rpm, "Tg" target, "Mn" minimum, "Mx" maximum. 0 on success.
int csmc_fan_value(int fan, const char *what, float *out);
// 0 automatic, 1 manual, -1 not readable.
int csmc_fan_mode(int fan);
// The mode key's raw value: 0 automatic, 1 manual, 3 automatic held by macOS; -1 not readable.
int csmc_fan_mode_raw(int fan);
// Writes fan 0's mode key ("F0md" or "F0Md") to out; -1 when the Mac has neither.
int csmc_mode_key(char out[5]);
// Ftst (M3 and M4 laptops): 1 while macOS has let the fans go, 0 otherwise; -1 when this Mac has no such key, -2 when
// it could not be read (then nothing says the fans are back with macOS).
int csmc_ftst(void);
// Fills keys with the chip temperature sensors and returns how many there are (at most capacity), -1 on error.
int csmc_scan_sensors(uint32_t *keys, int capacity);
// 0 on success.
int csmc_read_sensor(uint32_t key, float *out);

#endif
