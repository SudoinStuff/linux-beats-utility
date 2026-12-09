# beats-battery.sh — read Beats earbud battery levels on Linux.
#
# Re-implements the "B2P" protocol used by the Beats Android app
#
# Currently supported devices are: 
# 0x200B: "Powerbeats Pro", 0x200D: "Powerbeats", 0x200C: "Beats Solo Pro",
# 0x2011: "Beats Studio Buds", 0x2012: "Beats Fit Pro", 0x2016: "Beats Studio Buds +",
# 0x2017: "Beats Studio Pro", 0x2025: "Beats Solo 4", 0x2026: "Beats Solo Buds",
# 0x201A: "Beats Pill", 0x201D: "Powerbeats Pro 2", 0x202F: "Powerbeats Fit", 0x2038: "Beats 360"
#
# Requirements: bash, python3 (stdlib only), bluez (bluetoothctl; sdptool optional).
#
# Script execution is simple: $PWD/beats-battery.sh, no sudo or elevated privileges needed.
