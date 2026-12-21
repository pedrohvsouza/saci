# Compile-time measurement harness

Scripts only (no `bench/*.cr` file, so `bin/bench-check` does not run them).

- `gen_app.cr` generates the representative app with the Saci CLI
  (`saci new` plus the smoke-suite generators) pointing at this worktree.
- `measure.sh app|cw|both [label]` builds the generated app and/or a copy of
  CityWizard twice with `crystal build --stats` (cold cache, then warm after
  touching a file) and summarizes the `--stats` phases plus `nm
  --defined-only` symbols grouped by `Saci::<Module>` and base type.
- `summarize.py` parses one build pair; `compare.py` prints before/after deltas
  between two JSON summaries.

```sh
# Builds run through the slot limiter when measure.sh is invoked directly.
bench/compile/measure.sh both before
bench/compile/measure.sh both after
python3 bench/compile/compare.py /tmp/saci-compile-measure/app.before.json \
  /tmp/saci-compile-measure/app.after.json
```

Environment: `APP_DIR` (`/tmp/saci_compile_app`), `CW_DIR` (`/tmp/cw`),
`OUT_DIR` (`/tmp/saci-compile-measure`), `REGEN=1` to regenerate the app,
`RECOPY_CW=1` to recopy CityWizard, `SLOT` (default
`/home/agent/bin/spec-slot`, empty disables), `BUILD_ARGS` (default empty;
e.g. `"--release"`).
