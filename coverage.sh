#!/bin/sh
# Runs the unit tests and shows how many statements and branches they reach. Fails when PassRatCore misses a statement,
# or when the Mac app misses more than the real steps in Surroundings.swift and the start of the app in main.swift.
# ./coverage.sh --all also lists every statement and branch that never ran.
set -eu
cd "$(dirname "$0")"
swift test --enable-code-coverage
host="$(dirname "$(dirname "$(xcrun -f swiftc)")")/lib/swift/host" tool=.build/coverage-tool
if [ ! -x "$tool" ] || [ Tools/coverage/main.swift -nt "$tool" ]; then
  xcrun swiftc -O -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" -lSwiftSyntax -lSwiftParser Tools/coverage/main.swift -o "$tool"
fi
"$tool" "$(swift test --show-codecov-path)" Sources --require PassRatCore=100 --require PassRat=98 "$@"
