#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

for sanitizer in address,undefined thread; do
	clang -std=c11 -Wall -Wextra -Werror -g -O1 -pthread \
		-fsanitize="$sanitizer" -fno-sanitize-recover=all \
		-I "$root/darwin/flutter_pcm_sound/Sources/flutter_pcm_sound" \
		"$root/test/native/pcm_queue_test.c" -o "$out/pcm_queue_test"
	"$out/pcm_queue_test"
done
android=android/src/main/java/com/lib/flutter_pcm_sound
javac -Xlint:all -Werror -d "$out" \
	"$root/$android/PcmWriter.java" \
	"$root/test/native/com/lib/flutter_pcm_sound/PcmWriterTest.java"
java -cp "$out" com.lib.flutter_pcm_sound.PcmWriterTest

echo "Native tests passed"
