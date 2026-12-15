# Tests for the SparrowPlotExt package extension (ext/SparrowPlotExt/).
#
# Loads the plotting stack so the extension activates, then runs every plot
# step's `workflow_step` on tiny synthetic gridded NetCDF files laid out the way
# Daisho's gridding writers (`write_gridded_radar_ppi` / `_rhi`, called by
# Sparrow's grid steps) produce them, and checks the figures land where
# `plot_output_dir_for_file` says with the expected names. Also covers the
# shared helpers (colormap resolution, role/field lookup, blanking,
# safe_contourf!/data_colorbar! fallbacks) and the error paths for
# misconfigured roles and missing fields.
#
# Network: none. PlotLargemapStep uses `GeoMakie.coastlines()` with no scale
# argument, which reads the 110m coastline GeoJSON bundled in GeoMakie's assets.

using Test
using Sparrow
using Dates
using CairoMakie, GeoMakie, ColorSchemes, Images
using Daisho
using Sparrow.NCDatasets: NCDataset, defVar   # NCDatasets is not a direct test dep

const PLOTEXT = Base.get_extension(Sparrow, :SparrowPlotExt)

@workflow_type PlotExtTestWorkflow

# Daisho config with every field the plot steps can ask for. VEL carries the
# `velocity` role (needed by the DBZ/Vel and RHI plots).
const PLOTEXT_FULL_TOML = """
[fields]
DBZ   = ["linear_interp", "define_detection"]
VEL   = ["weighted_interp", "velocity"]
SQI   = ["weighted_interp", "define_scanned"]
ZDR   = ["linear_interp"]
KDP   = ["linear_interp"]
PHIDP = ["linear_interp"]
RHOHV = ["linear_interp"]
RATE_CSU_BLENDED = ["linear_interp"]

[io]
fill_value = -32768.0
undetect   =  -9999.0
"""

# Same, but no field carries the `define_scanned` or `velocity` roles.
const PLOTEXT_NOROLE_TOML = """
[fields]
DBZ = ["linear_interp", "define_detection"]
VEL = ["weighted_interp"]

[io]
fill_value = -32768.0
undetect   =  -9999.0
"""

const PLOTEXT_FILL = -32768.0f0
const PLOTEXT_UNDETECT = -9999.0f0
const PLOTEXT_T0 = DateTime(2024, 1, 1, 12, 0, 0)
const PLOTEXT_T1 = DateTime(2024, 1, 1, 12, 5, 0)

function _plotext_params(dir, toml)
    path = joinpath(dir, "daisho_$(hash(toml)).toml")
    write(path, toml)
    return Daisho.DaishoParameters(path)
end

_plotext_timeattrib() = Dict("units" => "seconds since 1970-01-01T00:00:00Z")
_plotext_varattrib() = Dict("_FillValue" => PLOTEXT_FILL,
                            "missing_value" => PLOTEXT_FILL)

# Default synthetic moment values on an (n1, n2) grid. DBZ ramps across the
# dBZ levels, SQI is scanned (0.9) except the first column which is un-scanned
# (fill) and one undetect gate (scanned but no echo).
function _plotext_fields(n1, n2)
    a = range(0, 1, length = n1) * range(0.2, 1, length = n2)'
    sqi = fill(0.9f0, n1, n2)
    sqi[1, :] .= PLOTEXT_FILL
    sqi[2, 2] = PLOTEXT_UNDETECT
    return Dict(
        "DBZ"   => Float32.(-5 .+ 60 .* a),
        "VEL"   => Float32.(-30 .+ 60 .* a),
        "SQI"   => sqi,
        "ZDR"   => Float32.(-0.5 .+ 4 .* a),
        "KDP"   => Float32.(-1 .+ 5 .* a),
        "PHIDP" => Float32.(350 .* a),
        "RHOHV" => Float32.(0.8 .+ 0.2 .* a),
        "RATE_CSU_BLENDED" => Float32.(140 .* a),
    )
end

# Write a gridded PPI/composite file with the layout of
# Daisho.write_gridded_radar_ppi: dims X, Y, time; lat/lon and moments on
# (X, Y, time); start/stop time as CF seconds since epoch.
function _plotext_write_ppi(file; nx = 7, ny = 7, fields = _plotext_fields(nx, ny),
                            lon0 = -40.0, lat0 = 10.0, dlon = 0.5, dlat = 0.5,
                            start_time = PLOTEXT_T0, stop_time = PLOTEXT_T1)
    NCDataset(file, "c") do ds
        ds.dim["time"] = Inf
        ds.dim["X"] = nx
        ds.dim["Y"] = ny
        for (name, t) in (("time", start_time), ("start_time", start_time),
                          ("stop_time", stop_time))
            v = defVar(ds, name, Float64, ("time",), attrib = _plotext_timeattrib())
            v[1] = Dates.datetime2unix(t)
        end
        defVar(ds, "X", Float32.(range(-1000 * (nx ÷ 2), step = 1000, length = nx)), ("X",))
        defVar(ds, "Y", Float32.(range(-1000 * (ny ÷ 2), step = 1000, length = ny)), ("Y",))
        lon = [lon0 + dlon * (i - (nx + 1) / 2) for i in 1:nx, j in 1:ny]
        lat = [lat0 + dlat * (j - (ny + 1) / 2) for i in 1:nx, j in 1:ny]
        vlat = defVar(ds, "latitude", Float32, ("X", "Y", "time"))
        vlon = defVar(ds, "longitude", Float32, ("X", "Y", "time"))
        vlat[:, :, 1] = Float32.(lat)
        vlon[:, :, 1] = Float32.(lon)
        for (name, data) in fields
            v = defVar(ds, name, Float32, ("X", "Y", "time"), attrib = _plotext_varattrib())
            v[:, :, 1] = data
        end
    end
    return file
end

# Write a gridded RHI file with the layout of Daisho.write_gridded_radar_rhi:
# dims R, Z, time; lat/lon on (R, time); moments on (R, Z, time).
function _plotext_write_rhi(file; nr = 9, nz = 6, fields = _plotext_fields(nr, nz),
                            start_time = PLOTEXT_T0, stop_time = PLOTEXT_T1)
    NCDataset(file, "c") do ds
        ds.dim["time"] = Inf
        ds.dim["R"] = nr
        ds.dim["Z"] = nz
        for (name, t) in (("time", start_time), ("start_time", start_time),
                          ("stop_time", stop_time))
            v = defVar(ds, name, Float64, ("time",), attrib = _plotext_timeattrib())
            v[1] = Dates.datetime2unix(t)
        end
        defVar(ds, "R", Float32.(range(0, step = 10_000, length = nr)), ("R",))
        defVar(ds, "Z", Float32.(range(0, step = 2_000, length = nz)), ("Z",))
        vlat = defVar(ds, "latitude", Float32, ("R", "time"))
        vlon = defVar(ds, "longitude", Float32, ("R", "time"))
        vlat[:, 1] = Float32.(10 .+ 0.01 .* (0:nr-1))
        vlon[:, 1] = Float32.(-40 .+ 0.01 .* (0:nr-1))
        for (name, data) in fields
            v = defVar(ds, name, Float32, ("R", "Z", "time"), attrib = _plotext_varattrib())
            v[:, :, 1] = data
        end
    end
    return file
end

# Run a plot step with the usual keyword arguments, with chatter suppressed.
function _plotext_run(wf, step, indir, outdir; step_name = "plot_test",
                      start_time = PLOTEXT_T0, stop_time = PLOTEXT_T0 + Hour(1))
    return redirect_stdout(devnull) do
        Sparrow.workflow_step(wf, step, indir, outdir;
            start_time = start_time, stop_time = stop_time, step_name = step_name)
    end
end

# Assert a PNG exists, is non-empty, and decodes to a non-trivial image.
function _plotext_check_png(path)
    @test isfile(path)
    isfile(path) || return nothing
    @test filesize(path) > 0
    img = Images.load(path)
    @test ndims(img) == 2
    @test all(size(img) .> 10)
    return img
end

# Run `f`, silencing stdout (msg_error prints before throwing), and return the
# exception it throws, or `nothing`.
function _plotext_err(f)
    try
        redirect_stdout(f, devnull)
        return nothing
    catch e
        return e
    end
end

# Shared fixtures. Each testset below is top level (not nested in one big
# closure) to keep compile time down.
const PLOTEXT_TMP = mktempdir()
const PLOTEXT_P_FULL = _plotext_params(PLOTEXT_TMP, PLOTEXT_FULL_TOML)
const PLOTEXT_P_NOROLE = _plotext_params(PLOTEXT_TMP, PLOTEXT_NOROLE_TOML)
const PLOTEXT_FIGS = joinpath(PLOTEXT_TMP, "figs")
const PLOTEXT_DATE = "20240101"
const PLOTEXT_PPI_NAME = "gridded_ppi_20240101_120000_0.5.nc"
const PLOTEXT_COMP_NAME = "gridded_composite_20240101_120000.nc"
const PLOTEXT_RHI_NAME = "gridded_rhi_20240101_120000_45.0.nc"
# Small axes keep the CairoMakie renders fast
const PLOTEXT_WF_KW = (daisho_params = PLOTEXT_P_FULL, base_plot_dir = PLOTEXT_FIGS,
                       radar_name = "TEST", file_prefix = "TST",
                       plot_width = 120, plot_height = 120)

@testset "SparrowPlotExt: extension loaded" begin
    @test PLOTEXT !== nothing
    # The ext's methods are the ones dispatched for the plot steps
    m = which(Sparrow.workflow_step, (PlotExtTestWorkflow, Type{PlotRHIStep}, String, String))
    @test m.module === PLOTEXT
end

@testset "SparrowPlotExt: colorschemes" begin
    PLOTEXT.ensure_colorschemes()
    @test haskey(ColorSchemes.colorschemes, :chaseSpectral)
    @test haskey(ColorSchemes.colorschemes, :romaRhoHV)
    @test length(ColorSchemes.colorschemes[:chaseSpectral]) > 100
    @test length(ColorSchemes.colorschemes[:romaRhoHV]) > 100
    # Idempotent
    PLOTEXT.ensure_colorschemes()
    @test haskey(ColorSchemes.colorschemes, :chaseSpectral)
    # Re-defining is harmless as well
    redirect_stdout(PLOTEXT.define_colorschemes, devnull)   # prints "overwritten"
    @test ColorSchemes.colorschemes[:chaseSpectral] isa ColorScheme
end

@testset "SparrowPlotExt: cmap" begin
    @test PLOTEXT.cmap(:chaseSpectral) === ColorSchemes.colorschemes[:chaseSpectral]
    @test PLOTEXT.cmap(:balance) isa ColorScheme       # registered ColorSchemes name
    @test PLOTEXT.cmap(:not_a_registered_scheme) === :not_a_registered_scheme
    r = Reverse(:RdYlGn)
    @test PLOTEXT.cmap(r) === r
    v = [:red, :blue]
    @test PLOTEXT.cmap(v) === v
end

@testset "SparrowPlotExt: role_field" begin
    @test PLOTEXT.role_field(PLOTEXT_P_FULL, :define_detection, "X plot") == "DBZ"
    @test PLOTEXT.role_field(PLOTEXT_P_FULL, :velocity, "X plot") == "VEL"
    @test PLOTEXT.role_field(PLOTEXT_P_FULL, :define_scanned, "X plot") == "SQI"
    err = _plotext_err(() -> PLOTEXT.role_field(PLOTEXT_P_NOROLE, :define_scanned, "My plot"))
    @test err isa ErrorException
    @test occursin("My plot", err.msg)
    @test occursin("define_scanned", err.msg)
end

@testset "SparrowPlotExt: masked and scanned_blanking" begin
    io = PLOTEXT_P_FULL.io
    raw = Float32[1 PLOTEXT_FILL; PLOTEXT_UNDETECT 4]
    g = (fields = Dict("A" => raw, "S" => raw), io = io)
    m = PLOTEXT.masked(g, "A", "P")
    @test m[1, 1] == 1 && m[2, 2] == 4
    @test isnan(m[1, 2]) && isnan(m[2, 1])
    err = _plotext_err(() -> PLOTEXT.masked(g, "MISSING", "Some plot"))
    @test err isa ErrorException
    @test occursin("Some plot", err.msg) && occursin("MISSING", err.msg)

    b = PLOTEXT.scanned_blanking(g, "S")
    # Scanned (incl. undetect) -> NaN (transparent); fill -> 0 (blanked)
    @test isnan(b[1, 1]) && isnan(b[2, 1]) && isnan(b[2, 2])
    @test b[1, 2] == 0.0
    err = _plotext_err(() -> PLOTEXT.scanned_blanking(g, "NOSQI"))
    @test err isa ErrorException
    @test occursin("NOSQI", err.msg)
end

@testset "SparrowPlotExt: safe_contourf! and data_colorbar!" begin
    x = 1.0:5.0; y = 1.0:4.0
    fig = Figure()
    ax = CairoMakie.Axis(fig[1, 1])
    # All non-finite: skipped without plotting
    @test PLOTEXT.safe_contourf!(ax, x, y, fill(NaN, 5, 4); levels = 0:10) === nothing
    # Normal data draws
    z = [Float64(i + j) for i in 1:5, j in 1:4]
    plt = PLOTEXT.safe_contourf!(ax, x, y, z; levels = 0:2:10, colormap = :viridis)
    @test plt !== nothing
    cb = PLOTEXT.data_colorbar!(fig[1, 2], plt; colormap = :viridis,
        levels = 0:2:10, ticks = 0:2:10, label = "u")
    @test cb isa CairoMakie.Colorbar
    # Degenerate data never throws (either drawn or skipped with a warning)
    fig2 = Figure(); ax2 = CairoMakie.Axis(fig2[1, 1])
    zc = fill(NaN, 5, 4); zc[3, 2] = 5.0
    res = redirect_stdout(devnull) do
        PLOTEXT.safe_contourf!(ax2, x, y, zc; levels = 0:2:10)
    end
    @test res === nothing || res isa CairoMakie.Makie.AbstractPlot
    # Fallback colorbar built from colormap/levels when the panel is empty
    cb2 = PLOTEXT.data_colorbar!(fig2[1, 2], nothing; colormap = :viridis,
        levels = range(-4, 60, step = 4), ticks = 0:10:60, label = "dBZ")
    @test cb2 isa CairoMakie.Colorbar
    @test cb2.limits[] == (-4, 60)
    # A contourf failure is caught and reported, not propagated
    fig3 = Figure(); ax3 = CairoMakie.Axis(fig3[1, 1])
    res3 = redirect_stdout(devnull) do
        PLOTEXT.safe_contourf!(ax3, x, y, z; levels = 0:2:10,
                               colormap = :viridis, not_an_attribute = 1)
    end
    @test res3 === nothing
end

@testset "SparrowPlotExt: PlotDBZCompositeStep / PlotCompositeStep" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "comp_in"))
    _plotext_write_ppi(joinpath(indir, PLOTEXT_COMP_NAME))
    mkpath(joinpath(indir, "subdir_is_ignored"))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW...)
    for (step, sname) in ((PlotDBZCompositeStep, "plot_dbz_composite"),
                          (PlotCompositeStep, "plot_composite"))
        outdir = mkpath(joinpath(PLOTEXT_TMP, "work_$sname"))
        _plotext_run(wf, step, indir, outdir; step_name = sname)
        expected = joinpath(PLOTEXT_FIGS, sname, PLOTEXT_DATE, "TST_composite_$(PLOTEXT_DATE)_1200-1205.png")
        _plotext_check_png(expected)
        @test readdir(joinpath(PLOTEXT_FIGS, sname, PLOTEXT_DATE)) == [basename(expected)]
        @test isempty(readdir(outdir))   # base_plot_dir set: nothing in work dir
    end
end

@testset "SparrowPlotExt: fallback to output_dir without base_plot_dir" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "fb_in"))
    _plotext_write_ppi(joinpath(indir, PLOTEXT_COMP_NAME))
    outdir = mkpath(joinpath(PLOTEXT_TMP, "fb_out"))
    wf = PlotExtTestWorkflow(daisho_params = PLOTEXT_P_FULL, plot_width = 100,
                             plot_height = 100)
    _plotext_run(wf, PlotCompositeStep, indir, outdir; step_name = "plot_composite")
    # Default file_prefix "Sparrow"
    _plotext_check_png(joinpath(outdir, "Sparrow_composite_$(PLOTEXT_DATE)_1200-1205.png"))
end

@testset "SparrowPlotExt: PlotLargemapStep" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "lm_in"))
    _plotext_write_ppi(joinpath(indir, PLOTEXT_COMP_NAME))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., geo_xlims = (-45.0, -35.0),
                             geo_ylims = (5.0, 15.0))
    outdir = mkpath(joinpath(PLOTEXT_TMP, "lm_out"))
    _plotext_run(wf, PlotLargemapStep, indir, outdir; step_name = "plot_largemap")
    _plotext_check_png(joinpath(PLOTEXT_FIGS, "plot_largemap", PLOTEXT_DATE,
                                "TST_largemap_$(PLOTEXT_DATE)_1200-1205.png"))
end

@testset "SparrowPlotExt: PlotDBZVelStep" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "dv_in"))
    _plotext_write_ppi(joinpath(indir, PLOTEXT_PPI_NAME))
    _plotext_write_ppi(joinpath(indir, "gridded_ppi_20240101_120500_1.5.nc");
                       start_time = PLOTEXT_T1, stop_time = PLOTEXT_T1 + Minute(5))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., marker_lon = -40.0, marker_lat = 10.0)
    outdir = mkpath(joinpath(PLOTEXT_TMP, "dv_out"))
    _plotext_run(wf, PlotDBZVelStep, indir, outdir; step_name = "plot_dbz_vel")
    d = joinpath(PLOTEXT_FIGS, "plot_dbz_vel", PLOTEXT_DATE)
    _plotext_check_png(joinpath(d, "TST_PPI_$(PLOTEXT_DATE)_1200-1205_0.5_deg.png"))
    _plotext_check_png(joinpath(d, "TST_PPI_$(PLOTEXT_DATE)_1205-1210_1.5_deg.png"))
    @test length(readdir(d)) == 2
end

@testset "SparrowPlotExt: PlotDBZRainrateStep" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "rr_in"))
    _plotext_write_ppi(joinpath(indir, PLOTEXT_PPI_NAME))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., marker_lon = -40.0, marker_lat = 10.0)
    outdir = mkpath(joinpath(PLOTEXT_TMP, "rr_out"))
    _plotext_run(wf, PlotDBZRainrateStep, indir, outdir; step_name = "plot_dbz_rr")
    _plotext_check_png(joinpath(PLOTEXT_FIGS, "plot_dbz_rr", PLOTEXT_DATE,
                                "TST_PPI_$(PLOTEXT_DATE)_1200-1205_0.5_deg.png"))

    # rainrate_field override pointing at a field absent from the file
    wf_bad = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., rainrate_field = "RR_NOPE")
    err = _plotext_err(() -> _plotext_run(wf_bad, PlotDBZRainrateStep, indir, outdir;
        step_name = "plot_dbz_rr_bad"))
    @test err isa ErrorException
    @test occursin("RR_NOPE", err.msg)
    @test occursin("PPI DBZ/Rainrate plot", err.msg)
end

@testset "SparrowPlotExt: PlotRHIStep" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "rhi_in"))
    _plotext_write_rhi(joinpath(indir, PLOTEXT_RHI_NAME))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., rhi_plot_size = (500, 600),
                             rhi_range_max = 80.0, rhi_height_max = 10.0)
    outdir = mkpath(joinpath(PLOTEXT_TMP, "rhi_out"))
    _plotext_run(wf, PlotRHIStep, indir, outdir; step_name = "plot_rhi")
    _plotext_check_png(joinpath(PLOTEXT_FIGS, "plot_rhi", PLOTEXT_DATE,
                                "TST_RHI_$(PLOTEXT_DATE)_1200-1205_45.0_deg.png"))

    # Missing dual-pol field override names the plot and the field
    wf_bad = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., zdr_field = "ZDR_NOPE",
                                 rhi_plot_size = (500, 600))
    err = _plotext_err(() -> _plotext_run(wf_bad, PlotRHIStep, indir, outdir; step_name = "plot_rhi_bad"))
    @test err isa ErrorException
    @test occursin("RHI plot", err.msg) && occursin("ZDR_NOPE", err.msg)
end

@testset "SparrowPlotExt: PlotPPIVolStep" begin
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., ppi_vol_columns = 2,
                             marker_lon = -40.0, marker_lat = 10.0)

    # Empty input dir: returns early, writes nothing
    empty_in = mkpath(joinpath(PLOTEXT_TMP, "vol_empty"))
    outdir = mkpath(joinpath(PLOTEXT_TMP, "vol_out"))
    @test _plotext_run(wf, PlotPPIVolStep, empty_in, outdir;
                       step_name = "plot_vol_empty") === nothing
    @test !isdir(joinpath(PLOTEXT_FIGS, "plot_vol_empty"))

    # Single tilt (two-column layout)
    one_in = mkpath(joinpath(PLOTEXT_TMP, "vol_one"))
    _plotext_write_ppi(joinpath(one_in, PLOTEXT_PPI_NAME))
    _plotext_run(wf, PlotPPIVolStep, one_in, outdir; step_name = "plot_vol_one")
    _plotext_check_png(joinpath(PLOTEXT_FIGS, "plot_vol_one", PLOTEXT_DATE,
                                "TST_VOL_$(PLOTEXT_DATE)_1200-1205.png"))

    # Three tilts with 2 columns wraps to a second row; times span
    # first start .. last stop
    many_in = mkpath(joinpath(PLOTEXT_TMP, "vol_many"))
    for (k, ang) in enumerate(("0.5", "1.5", "2.5"))
        t = PLOTEXT_T0 + Minute(5 * (k - 1))
        _plotext_write_ppi(joinpath(many_in,
            "gridded_ppi_$(Dates.format(t, "YYYYmmdd_HHMMSS"))_$(ang).nc");
            start_time = t, stop_time = t + Minute(5))
    end
    _plotext_run(wf, PlotPPIVolStep, many_in, outdir; step_name = "plot_vol")
    vol = _plotext_check_png(joinpath(PLOTEXT_FIGS, "plot_vol", PLOTEXT_DATE,
                                      "TST_VOL_$(PLOTEXT_DATE)_1200-1215.png"))
    one = Images.load(joinpath(PLOTEXT_FIGS, "plot_vol_one", PLOTEXT_DATE,
                               "TST_VOL_$(PLOTEXT_DATE)_1200-1205.png"))
    # The wrapped layout is taller than the single-row one
    @test size(vol, 1) > size(one, 1)
    @test isempty(readdir(outdir))
end

@testset "SparrowPlotExt: all-NaN / degenerate grids still produce figures" begin
    n = 7
    nanf = Dict(k => fill(PLOTEXT_FILL, n, n) for k in keys(_plotext_fields(n, n)))
    # SQI fully un-scanned, all moments missing
    nan_in = mkpath(joinpath(PLOTEXT_TMP, "nan_in"))
    _plotext_write_ppi(joinpath(nan_in, PLOTEXT_PPI_NAME); fields = nanf)
    # Constant field (all scanned, single value): degenerate for contourf
    constf = Dict(k => fill(20.0f0, n, n) for k in keys(nanf))
    const_in = mkpath(joinpath(PLOTEXT_TMP, "const_in"))
    _plotext_write_ppi(joinpath(const_in, PLOTEXT_PPI_NAME); fields = constf)

    for (label, indir) in (("nan", nan_in), ("const", const_in))
        wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW...)
        outdir = mkpath(joinpath(PLOTEXT_TMP, "deg_out_$label"))
        for (step, sname, fname) in (
                (PlotDBZCompositeStep, "c", "TST_composite_$(PLOTEXT_DATE)_1200-1205.png"),
                (PlotDBZVelStep, "dv", "TST_PPI_$(PLOTEXT_DATE)_1200-1205_0.5_deg.png"),
                (PlotDBZRainrateStep, "rr", "TST_PPI_$(PLOTEXT_DATE)_1200-1205_0.5_deg.png"),
                (PlotPPIVolStep, "vol", "TST_VOL_$(PLOTEXT_DATE)_1200-1205.png"))
            sn = "deg_$(label)_$sname"
            _plotext_run(wf, step, indir, outdir; step_name = sn)
            _plotext_check_png(joinpath(PLOTEXT_FIGS, sn, PLOTEXT_DATE, fname))
        end
    end

    # All-NaN RHI
    rhi_in = mkpath(joinpath(PLOTEXT_TMP, "nan_rhi_in"))
    _plotext_write_rhi(joinpath(rhi_in, PLOTEXT_RHI_NAME);
        fields = Dict(k => fill(PLOTEXT_FILL, 9, 6) for k in keys(nanf)))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., rhi_plot_size = (500, 600))
    outdir = mkpath(joinpath(PLOTEXT_TMP, "nan_rhi_out"))
    _plotext_run(wf, PlotRHIStep, rhi_in, outdir; step_name = "deg_nan_rhi")
    _plotext_check_png(joinpath(PLOTEXT_FIGS, "deg_nan_rhi", PLOTEXT_DATE,
                                "TST_RHI_$(PLOTEXT_DATE)_1200-1205_45.0_deg.png"))
end

@testset "SparrowPlotExt: missing role tags error clearly for every step" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "norole_in"))
    _plotext_write_ppi(joinpath(indir, PLOTEXT_PPI_NAME);
        fields = Dict(k => v for (k, v) in _plotext_fields(7, 7) if k in ("DBZ", "VEL")))
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., daisho_params = PLOTEXT_P_NOROLE)
    outdir = mkpath(joinpath(PLOTEXT_TMP, "norole_out"))
    for step in (PlotLargemapStep, PlotDBZCompositeStep, PlotCompositeStep,
                 PlotDBZVelStep, PlotDBZRainrateStep, PlotRHIStep, PlotPPIVolStep)
        err = _plotext_err(() -> _plotext_run(wf, step, indir, outdir; step_name = "norole"))
        @test err isa ErrorException
        # PPI plots need define_scanned; RHI needs velocity
        @test occursin("define_scanned", err.msg) || occursin("velocity", err.msg)
        @test occursin("Daisho [fields] config", err.msg)
    end
    @test !isdir(joinpath(PLOTEXT_FIGS, "norole"))
end

@testset "SparrowPlotExt: hour-resolution base_plot_dir files each figure by its own time" begin
    indir = mkpath(joinpath(PLOTEXT_TMP, "hr_in"))
    t_a = DateTime(2024, 1, 1, 12, 50); t_b = DateTime(2024, 1, 1, 13, 10)
    for t in (t_a, t_b)
        _plotext_write_ppi(joinpath(indir,
            "gridded_composite_$(Dates.format(t, "YYYYmmdd_HHMMSS")).nc");
            start_time = t, stop_time = t + Minute(5))
    end
    hourly = joinpath(PLOTEXT_TMP, "hourly", "{YYYYMMDD}", "{hh}", "{step}")
    wf = PlotExtTestWorkflow(; PLOTEXT_WF_KW..., base_plot_dir = hourly)
    outdir = mkpath(joinpath(PLOTEXT_TMP, "hr_out"))
    _plotext_run(wf, PlotCompositeStep, indir, outdir;
                 step_name = "plot_composite", start_time = t_a)
    root = joinpath(PLOTEXT_TMP, "hourly", PLOTEXT_DATE)
    _plotext_check_png(joinpath(root, "12", "plot_composite",
                                "TST_composite_$(PLOTEXT_DATE)_1250-1255.png"))
    _plotext_check_png(joinpath(root, "13", "plot_composite",
                                "TST_composite_$(PLOTEXT_DATE)_1310-1315.png"))
end

@testset "SparrowPlotExt: even grid dimensions" begin
    # Daisho grid configs may use an even xdim/ydim. The map-style steps pick a
    # center index, which must be an integer for both even and odd sizes.
    figs = joinpath(PLOTEXT_TMP, "even_figs")
    wf = PlotExtTestWorkflow(; merge(PLOTEXT_WF_KW, (base_plot_dir = figs,))...)
    for (step, sname, fname) in ((PlotDBZCompositeStep, "even_dbz_composite", PLOTEXT_COMP_NAME),
                                 (PlotCompositeStep, "even_composite", PLOTEXT_COMP_NAME),
                                 (PlotLargemapStep, "even_largemap", PLOTEXT_COMP_NAME),
                                 (PlotDBZVelStep, "even_dbz_vel", PLOTEXT_PPI_NAME),
                                 (PlotDBZRainrateStep, "even_dbz_rr", PLOTEXT_PPI_NAME),
                                 (PlotPPIVolStep, "even_vol", PLOTEXT_PPI_NAME))
        indir = mkpath(joinpath(PLOTEXT_TMP, "in_$sname"))
        _plotext_write_ppi(joinpath(indir, fname); nx = 8, ny = 6)
        outdir = mkpath(joinpath(PLOTEXT_TMP, "work_$sname"))
        _plotext_run(wf, step, indir, outdir; step_name = sname)
        pngs = readdir(joinpath(figs, sname, PLOTEXT_DATE); join = true)
        @test length(pngs) == 1
        foreach(_plotext_check_png, pngs)
    end
end
