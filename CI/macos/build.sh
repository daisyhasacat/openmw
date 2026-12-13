#!/bin/sh -ex

cmake --build build --target package --parallel "$(sysctl -n hw.logicalcpu)"
