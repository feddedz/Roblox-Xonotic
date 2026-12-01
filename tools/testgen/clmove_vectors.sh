#!/usr/bin/env bash
# Regenerate tests/vectors/clmove.tsv: the release's cl_input.c (included by clmove_vectors.c -DCLM_PART_INPUT to
# reach its static CL_ClientMovement_* functions), cl_collision.c, collision.c, polygon.c, bih.c, mathlib.c and
# matrixlib.c compiled unchanged, with model_brush.c and a synthetic world included by the clmove_vectors.c driver
# (needs gcc and the release source: tools/release/fetch.sh source). Everything the called functions do not reach
# is dropped at link time (--gc-sections), so the rest of the engine does not have to be linked.
set -euo pipefail
cd "$(dirname "$0")/../.."
dp=work/source/Xonotic/source/darkplaces
out=$(mktemp -d)
cf=(-std=gnu11 -O0 -ffp-contract=off -ffunction-sections -fdata-sections -w -I "$dp" -I tools/testgen)
gcc "${cf[@]}" -DCLM_PART_INPUT -c -o "$out/input.o" tools/testgen/clmove_vectors.c
gcc "${cf[@]}" -o "$out/clmove_vectors" tools/testgen/clmove_vectors.c "$out/input.o" "$dp/cl_collision.c" \
	"$dp/collision.c" "$dp/polygon.c" "$dp/bih.c" "$dp/mathlib.c" "$dp/matrixlib.c" \
	-Wl,--gc-sections -Wl,--unresolved-symbols=ignore-all -lm
"$out/clmove_vectors" > tests/vectors/clmove.tsv || { tail -n 3 tests/vectors/clmove.tsv | cut -c1-300; exit 1; }
rm -rf "$out"
