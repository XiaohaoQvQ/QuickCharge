#!/bin/sh
# 编译 Rust 运行时：sh build-qcmon.sh → bin/qcmon
set -e
cd "$(dirname "$0")"
cargo build --release
mkdir -p bin
cp target/release/qcmon bin/qcmon
chmod 755 bin/qcmon
ls -l bin/qcmon
