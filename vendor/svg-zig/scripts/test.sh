#!/bin/sh
# Runs the tests and shows only what matters.
cd "$(dirname "$0")/.." && nice zig build test "$@" 2>&1 | grep -v '^ *$' | head -60
