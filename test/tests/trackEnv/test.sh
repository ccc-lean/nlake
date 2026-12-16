#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Test `trackEnv`: listed environment variables are part of module traces.

unset PKG_FLAG LIB_FLAG EXE_FLAG
# Check the traces themselves: with the artifact cache, switching a variable back
# would restore the earlier build from the cache instead of being out of date.
export LAKE_ARTIFACT_CACHE=false
NO_BUILD_CODE=3

test_run build Tracked Other exe
test_run build Tracked Other exe --no-build

echo "# TEST: a library's variable rebuilds only that library"
LIB_FLAG=1 test_status $NO_BUILD_CODE build Tracked --no-build
LIB_FLAG=1 test_run build Other --no-build
LIB_FLAG=1 test_out "Built Tracked" build Tracked
LIB_FLAG=1 test_run build Tracked --no-build
# an empty value differs from an unset variable
LIB_FLAG= test_status $NO_BUILD_CODE build Tracked --no-build
test_status $NO_BUILD_CODE build Tracked --no-build

echo "# TEST: a package variable rebuilds every library"
test_run build Tracked Other exe
PKG_FLAG=x test_status $NO_BUILD_CODE build Tracked --no-build
PKG_FLAG=x test_status $NO_BUILD_CODE build Other --no-build

echo "# TEST: an executable's variable"
EXE_FLAG=1 test_status $NO_BUILD_CODE build exe --no-build
EXE_FLAG=1 test_run build Tracked Other --no-build

echo "# TEST: the trace records the variables"
test_run build Tracked
match_text "LIB_FLAG unset" .lake/build/lib/lean/Tracked.trace
match_text "PKG_FLAG unset" .lake/build/lib/lean/Tracked.trace

echo "# TEST: an external file a library needs is part of its modules' traces"
echo one > data.txt
test_run build UsesData
test_run build UsesData --no-build
echo two > data.txt
test_status $NO_BUILD_CODE build UsesData --no-build
test_run build Tracked Other --no-build
