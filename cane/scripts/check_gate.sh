#!/bin/sh
set -eu

cd "$(dirname "$0")/.."

status=0

report_forbidden_imports() {
  if grep -rnE '^[[:space:]]*import[[:space:]]+gleam/(io|erlang|time|random)([^A-Za-z0-9_]|$)|os:' --include='*.gleam' src test; then
    echo 'FAIL: 出现禁止的 import（gleam/io、gleam/erlang、gleam/time、gleam/random）或 os: FFI' >&2
    status=1
  fi
}

report_misplaced_ffi() {
  if grep -rnE 'erlang:|@external[[:space:]]*\([[:space:]]*erlang([^A-Za-z0-9_]|$)' --include='*.gleam' src test | grep -vE '^src[/\\]cane[/\\]runtime[/\\]'; then
    echo 'FAIL: erlang FFI 标记只允许出现在 src/cane/runtime/' >&2
    status=1
  fi
}

report_atom() {
  if grep -rniE --include='*.gleam' --exclude-dir=build 'atom' .; then
    echo 'FAIL: 作者源码出现 atom 子串' >&2
    status=1
  fi
}

report_forbidden_imports
report_misplaced_ffi
report_atom

if [ "$status" -ne 0 ]; then
  exit 1
fi

echo 'OK: 静态核对通过'
