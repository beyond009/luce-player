#!/bin/zsh
# Compile and run the library's pure-logic tests (no Xcode project needed). Usage: App/Tests/run.sh
set -e
cd "${0:A:h}/.."
T=$(mktemp -d)
cp Tests/NameParserTests.swift $T/main.swift
swiftc -O Luce/Library/NameParser.swift $T/main.swift -o $T/npt
$T/npt
