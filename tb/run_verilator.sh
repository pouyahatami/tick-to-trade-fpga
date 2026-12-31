#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Pouya Hatami
# Builds one testbench with Verilator and runs it. Run it in WSL from the repository root
# Usage: tb/run_verilator.sh MODULE [SIMULATION ARGUMENT ...]

set -euo pipefail

module=$1
shift
# Building on the Linux disk is much faster than on the Windows one
build_directory=$HOME/.cache/tick_to_trade_verilator/$module$*
mkdir -p "$build_directory"

# Packages come first, because the modules import them. An undeclared signal stops the build
if ! verilator --binary --timing -O3 -j 4 -Wno-fatal -Wno-lint -Wno-style --timescale 1ns/1ps \
        -Wwarn-IMPLICIT -Werror-IMPLICIT \
        -Itb --x-initial unique --top-module "${module}_tb" \
        --Mdir "$build_directory" -o simulation \
        rtl/itch_pkg.sv rtl/settings_pkg.sv $(ls rtl/*.sv | grep -v _pkg.sv) "tb/${module}_tb.sv" \
        > "$build_directory/build.log" 2>&1; then
    grep -A3 "rror" "$build_directory/build.log" | head -40
    exit 1
fi

"$build_directory/simulation" "$@" +verilator+rand+reset+2 +verilator+seed+7 \
    | tee "$build_directory/simulation.log"
grep -q "^PASS:" "$build_directory/simulation.log"
