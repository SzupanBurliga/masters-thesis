#!/usr/bin/env bash
# Uruchamia wszystkie testy skryptów powłoki (loadtests/tests/test_*.sh); kod != 0, gdy którykolwiek zawiedzie.
cd "$(dirname "$0")/../.." || exit 1
fail=0
for t in loadtests/tests/test_*.sh; do
  echo "== $t"
  bash "$t" || { echo "ZAWIÓDŁ: $t"; fail=1; }
done
exit $fail
