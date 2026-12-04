#!/usr/bin/env bash
# Python 标准库性质测试的 Shell 入口; 由 run-tests.sh 作为子套件调用。
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
exec python3 "$ROOT/tests/test-properties.py"
