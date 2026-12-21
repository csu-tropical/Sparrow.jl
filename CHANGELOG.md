# Changelog

All notable changes to Sparrow.jl are documented in this file.
The project follows [Semantic Versioning](https://semver.org/); while the
major version is 0, minor-version bumps may contain breaking changes.

## [0.3.1] - 2026-12-21

### Added

- `ronin_model_dir` for `RoninQCStep`: where the trained model files are on
  this machine, overriding the paths saved in the Ronin config.
- `max_file_retries` (default 3): a realtime file whose run raises, or archives
  nothing, is retried this many times and then left alone. Attempts are counted
  in a `.failed` file next to the processed markers.
- `file_settle_seconds` (default 0): hold a realtime file back until its size
  has stopped changing, for data that is written in place.

### Fixed

- **Realtime mode processes the file it detects.** The poller used to start a
  run over `[now, now + span_seconds)` without telling the worker which file it
  had found, so a file that had just arrived fell outside the window, was never
  marked processed, and was dispatched again on every poll. Each detected file
  is now handed to the new `process_realtime_file`, which runs the steps on that
  file alone over a window starting at the file's own time.
- **The realtime poller no longer waits on busy workers.** Checking whether a
  slot's task had finished asked the worker itself, which does not answer while
  it is in a long computation, so the poller stalled on that slot and left
  other workers idle. Task results are now tracked on the main process.

## [0.3.0] - 2026-12-16

First release registered in the Julia General registry. Sparrow and all of its
companion packages (Daisho, Ronin, Springsteel) now install with
`Pkg.add("Sparrow")`. Requires Julia 1.10 or later, Daisho 0.2 and Ronin 1.3.

### Breaking changes

- **Gridding is configured with a Daisho TOML file.** The `Grid*Step`s
  (`GridRHIStep`, `GridCompositeStep`, `GridVolumeStep`, `GridLatlonStep`,
  `GridPPIStep`, `GridQVPStep`) and `HybridScanStep` read their grid geometry and
  thresholds from the file named by the new `daisho_config` workflow parameter.
  The old per-workflow grid parameters (`rmin`, `rincr`, `rdim`, `zmin`, `zincr`,
  `zdim`, `vol_*`, `long_*`, `latmin`/`lonmin`/`degincr`, `beam_inflation`,
  `*power_threshold`, `missing_key`, `valid_key`, `grid_type_dict`,
  `moment_grid_type`, …) are now ignored and produce a warning. Move them into a
  Daisho TOML (`using Daisho; print_config("daisho.toml")` writes a template).
- **Plot steps use the Daisho Fields API.** Plot steps no longer read
  `qc_moment_dict`. Field roles and missing-value sentinels come from the Daisho
  config, so plot steps also require `daisho_config`.
- **`process_all` removed.** Every step now filters input to the
  `[start_time, stop_time)` processing window. Delete `process_all` from
  workflow files.
- **`minute_span` replaced by `span_seconds`.** `minute_span` still works for
  now. It is converted automatically and a deprecation warning is shown. The
  new `span_seconds` takes seconds as an integer, a unit string (`"20S"`,
  `"5M"`, `"10H"`, `"1D"`) or a `Dates.Period` such as `Minute(5)`.
- **Gridded output filenames use second precision** (`YYYYMMDD_hhmmss`) and
  carry the per-scan start time, so scans within the same minute no longer
  overwrite each other. The QVP product is now named `gridded_qvp_`. Use the new
  `index_time` parameter to change the time written to the file's time
  coordinate.
- **Stricter datetime handling.** Valid datetime strings are `YYYY`, `YYYYMM`,
  `YYYYMMDD`, `YYYYMMDD_hh`, `YYYYMMDD_hhmm` and `YYYYMMDD_hhmmss`, and anything
  else fails at startup. A `datetime` set in the workflow file is no longer
  overridden by the command-line default. Precedence is `--datetime` >
  `--start`/`--stop` > `start_time`/`stop_time` > `datetime` > now.
- **ISO 8601 notation for user-facing time tokens** (uppercase date fields,
  lowercase time fields). The old path placeholders `{YYYYmmdd}` and `{HH}` are
  still accepted as aliases for `{YYYYMMDD}` and `{hh}`.
- **`.sparrow` processed-marker location.** Markers now live under
  `base_archive_dir` with any date placeholders removed. A run that resumes
  output from an earlier version may reprocess files once. Set
  `reconcile_markers = true` to rebuild markers from existing archived output
  instead.
- **`--paths_file` is parsed, not `include`d.** Only `base_data_dir`,
  `base_working_dir`, `base_archive_dir`, `base_plot_dir` and `date_subdir` are
  read from it. A missing file, or one that defines none of them, is an error.
- Requires Ronin 1.3 (the 4-argument `Ronin.composite_QC` and the P-3
  reflectivity offset functions) and the Daisho 0.2 API.

### New features

- **Processing window:** `start_time` / `stop_time` workflow parameters and the
  `--start` / `--stop` command-line options give a half-open window that is
  chunked by `span_seconds` (#12, #13).
- **Input file filtering:** the `file_pattern` workflow parameter takes a
  `Regex` or a string. It selects which files in the data directory are
  processed, and `LocalDirSource` accepts a `file_pattern` keyword (#8, #16).
- **Flexible date directories:** `base_data_dir`, `base_archive_dir` and
  `base_plot_dir` accept `{YYYYMMDD}`, `{YYYY}`, `{MM}`, `{DD}`, `{hh}`, `{mm}`,
  `{YYYYMMDD_hh}` and `{YYYYMMDD_hhmm}` placeholders anywhere in the path, at
  day, hour or minute resolution. Set `date_subdir = false` for a flat layout
  (#11, #14).
- **P-3 tail radar reflectivity offset:** `RoninQCStep` can correct `DBZ` in
  NOAA P-3 tail Doppler radar files before QC. Set `apply_p3_dbz_offset = true`
  and `aircraft` to `"N42"`, `"N43"` or `"P3"`; with `"P3"` the aircraft is
  identified from each file name. Other aircraft are skipped with a warning, and
  an unset `aircraft` is an error. `p3_dbz_offset_inner_km` and
  `p3_dbz_offset_by_aircraft` override Ronin's defaults (#18).
- **`HybridScanStep`:** builds a near-surface hybrid scan from the PPI grids
  (`gridded_hybrid_<YYYYMMDD_hhmmss>.nc`), configured by the `[hybrid_scan]`
  block of the Daisho TOML.
- **`index_time`** parameter (`"scan_start"` (default), `"start_time"` or
  `"stop_time"`) selects the time coordinate written to gridded output.
- **`reconcile_markers`** flag lets an interrupted run resume by marking volumes
  whose archived output already exists.
- **`install_sparrow_script()`** and `sparrow_script_path()` install the
  `sparrow` command-line launcher (default `~/.local/bin`).
- **`plot_output_dir`** routes figures to `base_plot_dir`. `get_daisho_params`
  is now exported.
- `reverse` is now optional and defaults to `false`.
- RTMA sources accept the `_wexp` (westward expanded) product suffix.
- New example workflow `workflows/Piccolo_gridding_workflow.jl` with
  `Piccolo_gridding.toml`, and `workflows/path_parameters_example.jl`.

### Bug fixes and robustness

- Relative workflow and `--paths_file` paths are resolved against the current
  directory instead of the directory holding the `sparrow` launcher (#17).
- `get_scan_start` now works for CfRadial 2.0 files and falls back to the
  `time_coverage_start` attribute when needed.
- Sweeps whose `fixed_angle` is not a usable elevation (RHI, coplane, NaN) are
  skipped with a warning instead of being gridded as bogus PPI/QVP (#9).
- `.sparrow` markers are written as each volume is archived, so a killed job
  keeps its progress. Archiving skips outputs that already exist instead of
  failing, and working-directory cleanup retries and never aborts a run.
- Plot steps survive all-NaN and degenerate grids, which previously made
  contouring fail.
- Failures to load the plotting extension are reported with the underlying
  error and the `Pkg.add` line to fix them. Using a `Plot*Step` without the
  extension raises a clear error.
- Fixed an undefined-variable bug in `GridQVPStep` and a broken date check in
  `RadxConvertStep`. Workflows without gridding steps no longer fail during
  setup.
- Ronin configuration and models are cached per worker, which avoids a
  roughly 45 s model load for every chunk.
- The `sparrow` executable entry point (`Sparrow.julia_main`) now parses
  command-line arguments correctly.
- `@workflow_types` is now exported, as the documentation already showed.
- Basic authentication for `HTTPDirSource` works. It failed with an
  `UndefVarError` because Base64 was not loaded.
- `MergeVolumesStep` and `PiccoloMergeStep` write merged volumes into the step
  directory, so later steps and archiving find them. RadxConvert's own date
  folder had put them one level too deep.
- Map-style plot steps work on grids with an even number of points along a side.
  They failed with an `InexactError`.
- Removed the unused internal `seapol_level_one`, which could not run.
- The `--sge` option starts workers again. It failed with an `UndefVarError`
  because the SGE parallel-environment request used an undefined `num_threads`
  instead of `num_workers`.

### Documentation, CI and tests

- Rewritten README and Getting Started guide, which now start from the simplest
  runnable workflow (#2, #6, #10, #15). New sections cover processing windows,
  date directories, file filtering and per-machine paths files.
- Installation instructions updated for the registered package.
- CI tests on Julia LTS (1.10) and the latest release using registered
  dependencies. Added TagBot and CompatHelper. Live S3 integration tests run
  only on demand (`integration.yml`).
- New test suites for chunking, time windows, path placeholders, configuration,
  file patterns, gridding and the hybrid scan.
- Every test file now runs in CI, including the messaging, workflow and
  working-directory tests. These were rewritten for the current API.
  Coverage uploads to Codecov with a repository token.
- CI installs the LROSE Radx tools and the plotting packages, so the Radx, grid,
  QC, merge and plotting steps run in CI. New offline tests cover the S3 and
  HTTP data sources.

## [0.2.0] - 2026-03-12

- Remote data sources (S3, HTTP) including NEXRAD, RTMA, NBM and MRMS, and a
  refactored realtime worker loop.
- Plotting moved to a package extension (`SparrowPlotExt`) with plot workflow
  steps. Merge functions became workflow steps.
- Monthly and yearly archive processing. Distributed and Slurm support.

## [0.1.0] - 2026-02-26

- Initial release.
