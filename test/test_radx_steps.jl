# Workflow steps and helpers that shell out to the LROSE tools RadxPrint and
# RadxConvert: get_scan_start, filterByTimeStep, RadxConvertStep, the merge steps,
# the grid steps (which select files with get_scan_start), and the Ronin QC step.
#
# These run the real tools on synthetic CfRadial files. When the tools are not on
# PATH the file records one skipped test, unless SPARROW_REQUIRE_RADX=1 (set in CI)
# in which case it fails so the coverage can never silently disappear.

using Test
using Sparrow
using Sparrow.NCDatasets
using Dates
using Random
using Daisho

include("generate_test_cfradial.jl")

@workflow_type RadxStepTestWorkflow

const RADX_STEP_DAISHO_FIXTURE = joinpath(@__DIR__, "fixtures", "daisho_test_config.toml")
const RADX_STEP_DAY = DateTime(2024, 9, 3)

# Run `f` with stdout and stderr (including the RadxConvert/RadxPrint banners and
# Ronin's progress output) sent to a temp file. Returns (result, captured_text).
function _radx_step_capture(f)
    mktemp() do path, io
        result = redirect_stdio(f; stdout = io, stderr = io)
        flush(io)
        return result, read(path, String)
    end
end

# Synthetic CfRadial whose volume spans `start` to `start + duration`
function _radx_step_file(path, start; duration = Second(50), kwargs...)
    generate_test_cfradial(path; start_time = start, end_time = start + duration, kwargs...)
    return path
end

_radx_step_t(h, m, s = 0) = RADX_STEP_DAY + Hour(h) + Minute(m) + Second(s)

_radx_step_run(wf, step, input_dir, output_dir; start_time, stop_time) =
    _radx_step_capture() do
        Sparrow.workflow_step(wf, step, input_dir, output_dir;
            start_time = start_time, stop_time = stop_time, step_name = string(step))
    end

# Non-directory entries of `dir`, by basename
_radx_step_files(dir) = sort(filter(f -> !isdir(joinpath(dir, f)), readdir(dir)))

const _RADX_STEP_HAVE_TOOLS =
    Sys.which("RadxPrint") !== nothing && Sys.which("RadxConvert") !== nothing

if !_RADX_STEP_HAVE_TOOLS
    if get(ENV, "SPARROW_REQUIRE_RADX", "0") == "1"
        error("SPARROW_REQUIRE_RADX=1 but RadxPrint and/or RadxConvert are not on PATH")
    end
    println("Skipping RadxPrint/RadxConvert step tests: LROSE tools not on PATH.")
    @testset "Radx steps (skipped: no LROSE tools)" begin
        @test_skip true
    end
else

_radx_step_old_level = Sparrow.MSG_LEVEL[]
try
    set_message_level(MSG_DEBUG)

@testset "get_scan_start" begin
    mktempdir() do dir
        # CfRadial-1 read by RadxPrint
        t = _radx_step_t(12, 0, 8)
        f = _radx_step_file(joinpath(dir, "cfrad.a.nc"), t)
        @test Sparrow.get_scan_start(f) == t
        # The time comes from the file contents, not the file name
        f2 = _radx_step_file(joinpath(dir, "cfrad.20000101_000000.nc"), _radx_step_t(23, 59, 59))
        @test Sparrow.get_scan_start(f2) == _radx_step_t(23, 59, 59)

        # A file RadxPrint cannot read: far-past sentinel plus a warning naming the
        # file and the RadxPrint failure
        junk = joinpath(dir, "junk.nc")
        write(junk, "this is not a radar file")
        result, output = _radx_step_capture(() -> Sparrow.get_scan_start(junk))
        @test result == DateTime(1970, 1, 1)
        @test occursin("Could not determine scan start time for $junk", output)
        @test occursin("RadxPrint failed", output)

        # CfRadial 2.0: RadxPrint leaves startTimeSecs unset, so the
        # time_coverage_start global attribute is read instead
        cf2_dir = joinpath(dir, "cf2")
        _radx_step_capture(() -> run(`RadxConvert -cf2 -outdir $cf2_dir -f $f`))
        cf2_files = [joinpath(r, x) for (r, _, xs) in walkdir(cf2_dir) for x in xs]
        @test length(cf2_files) == 1
        @test startswith(basename(only(cf2_files)), "cfrad2.")
        meta = read(`RadxPrint -meta_only -f $(only(cf2_files))`, String)
        @test occursin(r"startTimeSecs:\s*=+ NOT SET", meta)
        @test Sparrow.get_scan_start(only(cf2_files)) == t
    end
end

@testset "filterByTimeStep" begin
    mktempdir() do dir
        in_dir = mkpath(joinpath(dir, "in"))
        out_dir = mkpath(joinpath(dir, "out"))
        mkpath(joinpath(in_dir, "subdir"))  # directories are ignored
        _radx_step_file(joinpath(in_dir, "before.nc"), _radx_step_t(11, 59, 59))
        _radx_step_file(joinpath(in_dir, "at_start.nc"), _radx_step_t(12, 0))
        _radx_step_file(joinpath(in_dir, "inside.nc"), _radx_step_t(12, 15))
        _radx_step_file(joinpath(in_dir, "at_stop.nc"), _radx_step_t(12, 30))
        write(joinpath(in_dir, "junk.nc"), "not radar data")

        _, output = _radx_step_run(RadxStepTestWorkflow(), filterByTimeStep, in_dir, out_dir;
            start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 30))
        # The window is [start_time, stop_time); unreadable files are skipped
        @test _radx_step_files(out_dir) == ["at_start.nc", "inside.nc"]
        @test !isdir(joinpath(out_dir, "subdir"))
        @test read(joinpath(out_dir, "inside.nc")) == read(joinpath(in_dir, "inside.nc"))
        @test occursin("Skipping $(joinpath(in_dir, "before.nc"))", output)
        @test occursin("Skipping $(joinpath(in_dir, "at_stop.nc"))", output)
        @test occursin("Skipping $(joinpath(in_dir, "junk.nc"))", output)
        @test occursin("Checking $(joinpath(in_dir, "inside.nc")) at 20240903 1215", output)
        # Inputs are untouched
        @test length(_radx_step_files(in_dir)) == 5
    end
end

@testset "RadxConvertStep" begin
    mktempdir() do dir
        in_dir = mkpath(joinpath(dir, "base_data", "20240903"))
        # Working-tree layout: temp/<step>/YYYYMMDD; RadxConvert adds YYYYMMDD itself
        out_dir = joinpath(dir, "convert", "20240903")
        mkpath(joinpath(in_dir, "subdir"))
        _radx_step_file(joinpath(in_dir, "in_window.nc"), _radx_step_t(12, 0, 8);
                        scan_name = "SEAPOL_VOL1", nsweeps = 2)
        _radx_step_file(joinpath(in_dir, "late.nc"), _radx_step_t(13, 0, 8))
        write(joinpath(in_dir, "junk.nc"), "not radar data")

        wf = RadxStepTestWorkflow()
        _, output = _radx_step_run(wf, RadxConvertStep, in_dir, out_dir;
            start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 10))
        @test occursin("Executing Step RadxConvertStep", output)
        @test isdir(out_dir)
        # Exactly one converted file, in the step's dated directory (not nested)
        produced = _radx_step_files(out_dir)
        @test length(produced) == 1
        @test !isdir(joinpath(out_dir, "20240903"))
        @test startswith(only(produced), "cfrad.20240903_120008")
        converted = joinpath(out_dir, only(produced))
        @test Sparrow.get_scan_start(converted) == _radx_step_t(12, 0, 8)
        NCDataset(converted) do ds
            @test ds.dim["sweep"] == 2
            @test haskey(ds, "DBZ")
        end
        @test occursin("Skipping $(joinpath(in_dir, "late.nc"))", output)
        @test occursin("Skipping $(joinpath(in_dir, "junk.nc"))", output)

        # A RadxConvert failure is reported as a warning and does not abort the step.
        # Here its output parent is a regular file, so it cannot write anything.
        blocker = joinpath(dir, "blocker")
        write(blocker, "")
        _, output = _radx_step_run(wf, RadxConvertStep, in_dir, joinpath(blocker, "20240903");
            start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 10))
        @test occursin("Error converting $(joinpath(in_dir, "in_window.nc")) with RadxConvert", output)
        @test isfile(blocker)
    end
end

@testset "MergeVolumesStep" begin
    mktempdir() do dir
        in_dir = mkpath(joinpath(dir, "in"))
        out_dir = joinpath(dir, "merge", "20240903")
        _radx_step_file(joinpath(in_dir, "a.nc"), _radx_step_t(12, 0, 8))
        _radx_step_file(joinpath(in_dir, "b.nc"), _radx_step_t(12, 1, 8))
        _radx_step_file(joinpath(in_dir, "c.nc"), _radx_step_t(12, 2, 8))
        _radx_step_file(joinpath(in_dir, "outside.nc"), _radx_step_t(12, 40))
        mkpath(joinpath(in_dir, "subdir"))

        wf = RadxStepTestWorkflow()
        _, output = _radx_step_run(wf, MergeVolumesStep, in_dir, out_dir;
            start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 10))
        @test occursin("Merging 3 files", output)

        # The merged volume lands directly in the step directory, where the next
        # step and archive_workflow look, not in a date folder RadxConvert adds
        @test !isdir(joinpath(out_dir, "20240903"))
        merged = _radx_step_files(out_dir)
        @test length(merged) == 1
        path = joinpath(out_dir, only(merged))
        # One volume holding the three in-window sweeps, without the outside file
        @test Sparrow.get_scan_start(path) == _radx_step_t(12, 0, 8)
        NCDataset(path) do ds
            @test ds.dim["sweep"] == 3
        end

        # An empty window writes nothing and does not call RadxConvert
        empty_out = joinpath(dir, "merge_empty", "20240903")
        _, output = _radx_step_run(wf, MergeVolumesStep, in_dir, empty_out;
            start_time = _radx_step_t(14, 0), stop_time = _radx_step_t(14, 10))
        @test occursin("Merging 0 files", output)
        @test isdir(empty_out)
        @test isempty(readdir(empty_out))
    end
end

@testset "PiccoloMergeStep" begin
    mktempdir() do dir
        in_dir = mkpath(joinpath(dir, "in"))
        out_dir = joinpath(dir, "merge", "20240903")
        # Volume 1 takes every scan name except VOL2 and RHI
        vol1 = ["PICCOLO_LONG", "SEAPOL_CIRL", "SEAPOL_CIRC", "PICO_LONGVOL", "SEAPOL_VOL1"]
        for (i, name) in enumerate(vol1)
            _radx_step_file(joinpath(in_dir, "v1_$i.nc"), _radx_step_t(12, i - 1, 8);
                            scan_name = name)
        end
        _radx_step_file(joinpath(in_dir, "v2.nc"), _radx_step_t(12, 5, 8); scan_name = "SEAPOL_VOL2")
        for (i, m) in enumerate((6, 7))
            _radx_step_file(joinpath(in_dir, "rhi_$i.nc"), _radx_step_t(12, m, 8);
                            scan_name = "SEAPOL_RHI", sweep_mode = "rhi", nrays = 20, nsweeps = 2)
        end
        _radx_step_file(joinpath(in_dir, "outside.nc"), _radx_step_t(12, 40); scan_name = "SEAPOL_VOL2")

        wf = RadxStepTestWorkflow()
        _, output = _radx_step_run(wf, PiccoloMergeStep, in_dir, out_dir;
            start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 10))
        @test occursin("Merging volumes", output)

        @test !isdir(joinpath(out_dir, "20240903"))
        merged = [joinpath(out_dir, f) for f in _radx_step_files(out_dir)]
        @test length(merged) == 3
        summary = sort([(Sparrow.get_scan_start(f),
                         NCDataset(ds -> ds.dim["sweep"], f)) for f in merged])
        @test summary == [(_radx_step_t(12, 0, 8), 5),   # volume 1: five one-sweep scans
                          (_radx_step_t(12, 5, 8), 1),   # volume 2 (out-of-window VOL2 excluded)
                          (_radx_step_t(12, 6, 8), 4)]   # two two-sweep RHI files

        # Nothing in the window: no output and no RadxConvert call
        empty_out = joinpath(dir, "merge_empty", "20240903")
        _radx_step_run(wf, PiccoloMergeStep, in_dir, empty_out;
            start_time = _radx_step_t(14, 0), stop_time = _radx_step_t(14, 10))
        @test isempty(readdir(empty_out))
    end
end

@testset "grid_input_files and grid steps" begin
    mktempdir() do dir
        in_dir = mkpath(joinpath(dir, "in"))
        mkpath(joinpath(in_dir, "subdir"))
        sur_t = _radx_step_t(12, 0, 8)
        rhi_t = _radx_step_t(12, 1, 8)
        # Two PPI sweeps at 0.5 and 1.5 degrees; two RHI sweeps at azimuths 0 and 90
        sur = _radx_step_file(joinpath(in_dir, "cfrad.20240903_120008_SUR.nc"), sur_t;
                              nsweeps = 2, nrays = 40, dbz_value = 20)
        rhi = _radx_step_file(joinpath(in_dir, "cfrad.20240903_120108_RHI.nc"), rhi_t;
                              nsweeps = 2, nrays = 40, sweep_mode = "rhi", dbz_value = 20)
        _radx_step_file(joinpath(in_dir, "cfrad.20240903_124000_SUR.nc"), _radx_step_t(12, 40);
                        nsweeps = 2, nrays = 40, dbz_value = 20)
        write(joinpath(in_dir, "junk.nc"), "not radar data")

        start_time, stop_time = _radx_step_t(12, 0), _radx_step_t(12, 10)
        selected, _ = _radx_step_capture(() ->
            Sparrow.grid_input_files(in_dir, start_time, stop_time))
        @test sort(selected) == [(sur, sur_t), (rhi, rhi_t)]
        @test isempty(Sparrow.grid_input_files(mkpath(joinpath(dir, "empty")), start_time, stop_time))

        # The fixture plus a lat-lon grid around the synthetic radar (8.49N, 30.83W)
        config = joinpath(dir, "daisho.toml")
        write(config, read(RADX_STEP_DAISHO_FIXTURE, String) * """

            [grid.latlon]
            lonmin  = -31.0
            londim  = 35
            latmin  = 8.3
            latdim  = 35
            degincr = 0.01
            zmin    = 0.0
            zincr   = 500.0
            zdim    = 5
            """)
        wf = RadxStepTestWorkflow(daisho_config = config, max_ppi_angle = 1.0, min_qvp_angle = 1.0)
        wf["daisho_params"] = Daisho.DaishoParameters(config)

        name = Sparrow.grid_output_name
        expected = [
            (GridRHIStep,       [name("rhi", rhi_t, 0.0), name("rhi", rhi_t, 90.0)]),
            (GridCompositeStep, [name("composite", sur_t)]),
            (GridVolumeStep,    [name("volume", sur_t)]),
            (GridLatlonStep,    [name("latlon", sur_t)]),
            # Only the 0.5 degree sweep is at or below max_ppi_angle = 1.0
            (GridPPIStep,       [name("ppi", sur_t, 0.5)]),
            # Only the 1.5 degree sweep is at or above min_qvp_angle = 1.0
            (GridQVPStep,       [name("qvp", sur_t, 1.5)]),
        ]
        @test expected[1][2] == ["gridded_rhi_20240903_120108_0.0.nc", "gridded_rhi_20240903_120108_90.0.nc"]
        @test expected[5][2] == ["gridded_ppi_20240903_120008_0.5.nc"]

        for (step, names) in expected
            @testset "$step" begin
                out_dir = mkpath(joinpath(dir, string(step)))
                _, output = _radx_step_run(wf, step, in_dir, out_dir;
                    start_time = start_time, stop_time = stop_time)
                @test _radx_step_files(out_dir) == sort(names)
                @test occursin("Executing Step $step", output)
                for f in names
                    NCDataset(joinpath(out_dir, f)) do ds
                        @test any(k -> occursin("DBZ", k), keys(ds))
                    end
                end
            end
        end

        # Legacy grid parameters are reported, and index_time is validated
        out_dir = mkpath(joinpath(dir, "legacy"))
        wf["rmin"] = 0.0
        _, output = _radx_step_run(wf, GridCompositeStep, in_dir, out_dir;
            start_time = start_time, stop_time = stop_time)
        @test occursin("Ignoring legacy grid parameters: rmin", output)
        @test _radx_step_files(out_dir) == [name("composite", sur_t)]
        delete!(wf.params, "rmin")

        wf["index_time"] = "bogus"
        @test_throws ErrorException _radx_step_run(wf, GridVolumeStep, in_dir,
            mkpath(joinpath(dir, "bad_index")); start_time = start_time, stop_time = stop_time)
    end
end

@testset "RoninQCStep and _get_ronin_resources" begin
    Ronin = Sparrow.Ronin
    # Ronin's hand-tuned features need DBZ, VEL and NCP; training labels come
    # from VG (VEL with non-meteorological gates removed). VV and ZZ are QC'd.
    function add_ronin_fields(path, seed)
        rng = MersenneTwister(seed)
        NCDataset(path, "a") do ds
            ng, nr = ds.dim["range"], ds.dim["time"]
            vel = Float32.(rand(rng, -30:0.1:30, ng, nr))
            dbz = Float32.(rand(rng, -10:0.5:65, ng, nr))
            ncp = Float32.(rand(rng, ng, nr))
            vg = Matrix{Union{Missing,Float32}}(vel)
            vg[rand(rng, Bool, ng, nr)] .= missing
            ds["DBZ"][:, :] = dbz
            for (n, v, u) in (("VEL", vel, "m/s"), ("VV", vel, "m/s"), ("ZZ", dbz, "dBZ"),
                              ("NCP", ncp, "1"), ("VG", vg, "m/s"))
                defVar(ds, n, v, ("range", "time");
                       fillvalue = Float32(-9999), attrib = Dict("units" => u))
            end
        end
        return path
    end

    mktempdir() do dir
        train = add_ronin_fields(
            _radx_step_file(joinpath(dir, "train.nc"), _radx_step_t(11, 0); nrays = 40, ngates = 30), 7)
        tasks = joinpath(dir, "tasks.txt")
        write(tasks, "DBZ, VEL, NCP")
        config = Ronin.make_config(; num_models = 1, input_path = train,
            experiment_name = "sparrow_radx_test",
            model_output_paths = [joinpath(dir, "model.jld2")],
            feature_output_paths = [joinpath(dir, "features.h5")],
            mask_names = ["mask_pass_0"], met_probs = [(0.1f0, 0.9f0)],
            file_preprocessed = [false], task_mode = "",
            task_paths = Union{String,Vector{String}}[tasks],
            task_weights = [[Matrix{Union{Missing,Float32}}(undef, 0, 0)]],
            HAS_INTERACTIVE_QC = true, QC_var = "VG", remove_var = "VV",
            REMOVE_LOW_SIG_QUALITY = false, REMOVE_HIGH_PGG = false, SIG_QUALITY_VAR = "NCP",
            n_trees = 5, max_depth = 4, class_weights = "balanced",
            write_out = true, verbose = false, overwrite_output = true)
        _radx_step_capture(() -> Ronin.train_multi_model(config))
        config_path = joinpath(dir, "ronin_config.jld2")
        Ronin.save_config(config_path, config)

        key = abspath(config_path)
        try
            # Loads once and caches by absolute path
            first_load, output = _radx_step_capture(() -> Sparrow._get_ronin_resources(config_path))
            @test occursin("Loading Ronin config", output)
            @test haskey(Sparrow.RONIN_CACHE, key)
            @test first_load.config.model_output_paths == config.model_output_paths
            @test length(first_load.models) == 1
            @test first_load.models[1] isa Ronin.DecisionTree.RandomForestClassifier
            @test length(first_load.metadata) == 1
            second_load, output = _radx_step_capture(() -> Sparrow._get_ronin_resources(config_path))
            @test second_load === first_load
            @test !occursin("Loading Ronin config", output)

            in_dir = mkpath(joinpath(dir, "in"))
            out_dir = mkpath(joinpath(dir, "out"))
            mkpath(joinpath(in_dir, "subdir"))
            src = add_ronin_fields(_radx_step_file(joinpath(in_dir, "cfrad.20240903_120008.nc"),
                                   _radx_step_t(12, 0, 8); nrays = 40, ngates = 30), 3)
            add_ronin_fields(_radx_step_file(joinpath(in_dir, "cfrad.20240903_124000.nc"),
                             _radx_step_t(12, 40); nrays = 40, ngates = 30), 4)
            wf = RadxStepTestWorkflow(ronin_config = config_path)
            _, output = _radx_step_run(wf, RoninQCStep, in_dir, out_dir;
                start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 10))
            @test occursin("Processing with Ronin", output)
            # Only the in-window file is copied and QC'd; the input is left alone
            @test _radx_step_files(out_dir) == ["cfrad.20240903_120008.nc"]
            NCDataset(src) do ds
                @test !haskey(ds, "VV_QC")
            end
            NCDataset(joinpath(out_dir, "cfrad.20240903_120008.nc")) do ds
                @test haskey(ds, "VV_QC")
                @test haskey(ds, "ZZ_QC")
                @test haskey(ds, "met_prob_pass_1")
                vv, vv_qc = ds["VV"][:, :], ds["VV_QC"][:, :]
                kept = .!ismissing.(vv_qc)
                # QC only removes gates; the ones it keeps are unchanged
                @test count(kept) < length(vv_qc)
                @test vv_qc[kept] == vv[kept]
            end

            # A config saved on another machine names model files that are not
            # there; ronin_model_dir says where they are on this one
            moved = mkpath(joinpath(dir, "moved"))
            cp(joinpath(dir, "model.jld2"), joinpath(moved, "model.jld2"))
            away_config = deepcopy(config)
            away_config.model_output_paths = ["/somewhere/else/model.jld2"]
            away_path = joinpath(dir, "ronin_config_away.jld2")
            Ronin.save_config(away_path, away_config)
            try
                @test_throws Exception _radx_step_capture(() -> Sparrow._get_ronin_resources(away_path))
                relocated, _ = _radx_step_capture(() -> Sparrow._get_ronin_resources(away_path, moved))
                @test relocated.config.model_output_paths == [joinpath(moved, "model.jld2")]
                @test relocated.models[1] isa Ronin.DecisionTree.RandomForestClassifier
                # Cached separately from the same config without a model directory
                @test Sparrow._get_ronin_resources(away_path, moved) === relocated

                moved_out = mkpath(joinpath(dir, "out_moved"))
                wf_moved = RadxStepTestWorkflow(ronin_config = away_path, ronin_model_dir = moved)
                _radx_step_run(wf_moved, RoninQCStep, in_dir, moved_out;
                    start_time = _radx_step_t(12, 0), stop_time = _radx_step_t(12, 10))
                NCDataset(joinpath(moved_out, "cfrad.20240903_120008.nc")) do ds
                    @test haskey(ds, "VV_QC")
                end
            finally
                filter!(kv -> !startswith(kv.first, abspath(away_path)), Sparrow.RONIN_CACHE)
            end

            # No files in the window: nothing is copied and Ronin is not invoked
            empty_out = mkpath(joinpath(dir, "out_empty"))
            _radx_step_run(wf, RoninQCStep, in_dir, empty_out;
                start_time = _radx_step_t(14, 0), stop_time = _radx_step_t(14, 10))
            @test isempty(readdir(empty_out))
        finally
            pop!(Sparrow.RONIN_CACHE, key, nothing)
        end
    end
end

finally
    set_message_level(_radx_step_old_level)
end

end # LROSE tools available
