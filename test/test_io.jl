# Tests for the working-directory and processed-marker helpers.

using Test
using Sparrow
using Dates
using Distributed

@workflow_type IOMarkerTestWorkflow
@workflow_type IOOtherMarkerTestWorkflow

@testset "Processed markers" begin

    @testset "check_processed and mark_processed agree" begin
        mktempdir() do archive_dir
            wf = IOMarkerTestWorkflow()
            file = "cfrad.20240816_120000.000_to_20240816_120500.000_SEAPOL_SUR.nc"

            @test !Sparrow.check_processed(wf, file, archive_dir)
            # check_processed creates the marker directory even when nothing is marked
            @test isdir(joinpath(archive_dir, ".sparrow"))

            Sparrow.mark_processed(wf, [file], archive_dir)
            @test Sparrow.check_processed(wf, file, archive_dir)
            @test isfile(joinpath(archive_dir, ".sparrow", "IOMarkerTestWorkflow_$(file)"))

            # Marking again is harmless
            Sparrow.mark_processed(wf, [file], archive_dir)
            @test Sparrow.check_processed(wf, file, archive_dir)
        end
    end

    @testset "markers are keyed by file name, not path" begin
        mktempdir() do archive_dir
            wf = IOMarkerTestWorkflow()
            Sparrow.mark_processed(wf, ["/some/working/dir/scan1.nc"], archive_dir)
            @test Sparrow.check_processed(wf, "scan1.nc", archive_dir)
            @test Sparrow.check_processed(wf, "/another/dir/scan1.nc", archive_dir)
            @test !Sparrow.check_processed(wf, "scan2.nc", archive_dir)
        end
    end

    @testset "markers are separate for each workflow type" begin
        mktempdir() do archive_dir
            Sparrow.mark_processed(IOMarkerTestWorkflow(), ["scan1.nc"], archive_dir)
            @test Sparrow.check_processed(IOMarkerTestWorkflow(), "scan1.nc", archive_dir)
            @test !Sparrow.check_processed(IOOtherMarkerTestWorkflow(), "scan1.nc", archive_dir)
        end
    end

    @testset "marking no files only creates the marker directory" begin
        mktempdir() do archive_dir
            Sparrow.mark_processed(IOMarkerTestWorkflow(), String[], archive_dir)
            @test isdir(joinpath(archive_dir, ".sparrow"))
            @test isempty(readdir(joinpath(archive_dir, ".sparrow")))
        end
    end
end

@testset "initialize_working_dirs" begin
    mktempdir() do tmp
        date = "20240816"
        data_root = joinpath(tmp, "data")
        mkpath(joinpath(data_root, date))
        scans = ["cfrad.20240816_120000.000_to_20240816_120500.000_SEAPOL_SUR.nc",
                 "cfrad.20240816_121000.000_to_20240816_121500.000_SEAPOL_SUR.nc"]
        for f in scans
            write(joinpath(data_root, date, f), "radar data")
        end
        working_root = joinpath(tmp, "working")

        wf = IOMarkerTestWorkflow(
            base_data_dir = data_root,
            base_working_dir = working_root,
            base_archive_dir = joinpath(tmp, "archive"),
            force_reprocess = true,
            steps = [("first", PassThroughStep, "base_data", false),
                     ("second", PassThroughStep, "first", true)],
        )

        temp_dir = Sparrow.initialize_working_dirs(wf, date;
                                                   start_time = DateTime(2024, 8, 16),
                                                   stop_time = DateTime(2024, 8, 17))

        # A fresh, randomly named directory under base_working_dir
        @test dirname(temp_dir) == working_root
        @test isdir(temp_dir)

        # The raw data is linked into base_data/<date>
        base_dir = joinpath(temp_dir, "base_data", date)
        @test sort(readdir(base_dir)) == sort(scans)
        @test all(f -> read(joinpath(base_dir, f), String) == "radar data", scans)

        # One directory per step, named <step>/<date>
        @test isdir(joinpath(temp_dir, "first", date))
        @test isdir(joinpath(temp_dir, "second", date))

        # Each call gets its own directory
        temp_dir2 = Sparrow.initialize_working_dirs(wf, date;
                                                    start_time = DateTime(2024, 8, 16),
                                                    stop_time = DateTime(2024, 8, 17))
        @test temp_dir2 != temp_dir
    end
end

@workflow_type IOArchiveTestWorkflow

struct IOBadShowError <: Exception end
Base.showerror(io::IO, ::IOBadShowError) = error("showerror itself fails")

@testset "archived_output_exists" begin
    mktempdir() do tmp
        scan = DateTime(2024, 8, 16, 12, 0, 0)
        wf = IOArchiveTestWorkflow(
            base_archive_dir = joinpath(tmp, "archive"),
            steps = [("ppi", PassThroughStep, "base_data", true),
                     ("scratch", PassThroughStep, "ppi", false),
                     ("vol", PassThroughStep, "ppi", true)],
        )

        # No archive directories at all
        @test !Sparrow.archived_output_exists(wf, scan)

        # A matching file in a non-archived step is ignored
        scratch_dir = Sparrow.archive_step_dir(wf, "scratch", scan)
        mkpath(scratch_dir)
        touch(joinpath(scratch_dir, "grid_20240816_120000.nc"))
        @test !Sparrow.archived_output_exists(wf, scan)

        # Archived step directory exists but holds a different scan
        ppi_dir = Sparrow.archive_step_dir(wf, "ppi", scan)
        mkpath(ppi_dir)
        touch(joinpath(ppi_dir, "grid_20240816_121000.nc"))
        @test !Sparrow.archived_output_exists(wf, scan)

        # Any archive step holding the timestamp is enough
        vol_dir = Sparrow.archive_step_dir(wf, "vol", scan)
        mkpath(vol_dir)
        touch(joinpath(vol_dir, "volume_20240816_120000.nc"))
        @test Sparrow.archived_output_exists(wf, scan)
        @test !Sparrow.archived_output_exists(wf, DateTime(2024, 8, 16, 13, 0, 0))
    end
end

@testset "clean_links, archive_files and remove_working_dir" begin
    mktempdir() do tmp
        # clean_links removes each listed file
        a = joinpath(tmp, "a.nc"); b = joinpath(tmp, "b.nc")
        write(a, "a"); write(b, "b")
        Sparrow.clean_links([a, b])
        @test !isfile(a) && !isfile(b)
        @test_throws Base.IOError Sparrow.clean_links([a])
        @test Sparrow.clean_links(String[]) === nothing

        # archive_files: move, skip existing, overwrite when forced, survive errors
        prev = Sparrow.MSG_LEVEL[]
        Sparrow.set_message_level(Sparrow.MSG_ERROR)
        try
            src_dir = joinpath(tmp, "src"); dest = joinpath(tmp, "dest")
            mkpath(src_dir); mkpath(dest)
            f1 = joinpath(src_dir, "f1.nc"); write(f1, "new")
            @test Sparrow.archive_files([f1], dest, false)
            @test read(joinpath(dest, "f1.nc"), String) == "new"
            @test !isfile(f1)

            write(f1, "newer")
            @test Sparrow.archive_files([f1], dest, false)   # exists: skipped
            @test read(joinpath(dest, "f1.nc"), String) == "new"
            @test isfile(f1)

            @test Sparrow.archive_files([f1], dest, true)    # forced overwrite
            @test read(joinpath(dest, "f1.nc"), String) == "newer"
            @test !isfile(f1)

            # A missing source file is logged, not thrown
            @test Sparrow.archive_files([joinpath(src_dir, "missing.nc")], dest, false)
        finally
            Sparrow.set_message_level(prev)
        end

        # remove_working_dir removes recursively and tolerates a missing dir
        wd = joinpath(tmp, "work"); mkpath(joinpath(wd, "sub"))
        write(joinpath(wd, "sub", "x"), "x")
        Sparrow.remove_working_dir(wd)
        @test !ispath(wd)
        @test Sparrow.remove_working_dir(wd) === nothing
    end
end

@testset "remove_working_dir logs persistent failures without throwing" begin
    # A regular file inside a read-only directory cannot be unlinked (skipped as root)
    if !Sys.iswindows() && Base.Libc.getuid() != 0
        mktempdir() do tmp
            wd = joinpath(tmp, "locked"); mkpath(wd)
            write(joinpath(wd, "x"), "x")
            chmod(wd, 0o500)
            prev = Sparrow.MSG_LEVEL[]
            Sparrow.set_message_level(Sparrow.MSG_ERROR)
            try
                @test Sparrow.remove_working_dir(wd) === nothing
                @test isfile(joinpath(wd, "x"))
            finally
                Sparrow.set_message_level(prev)
                chmod(wd, 0o700)
            end
        end
    end
end

@testset "find_SeaPol_sigmet_data" begin
    mktempdir() do tmp
        # sigmet_base is a global the caller must define in the Sparrow module
        if !isdefined(Sparrow, :sigmet_base)
            @test_throws UndefVarError Base.invokelatest(Sparrow.find_SeaPol_sigmet_data, "20240816", "1200")
        end

        Core.eval(Sparrow, :(sigmet_base = $tmp))
        try
            mkpath(joinpath(tmp, "20240816"))
            for f in ["SEA20240816_120000.RAW1", "SEA20240816_123000.RAW2", "SEA20240816_130000.RAW3", "other.txt"]
                touch(joinpath(tmp, "20240816", f))
            end
            @test Base.invokelatest(Sparrow.find_SeaPol_sigmet_data, "20240816", "1230") == "SEA20240816_123000.RAW2"
            @test Base.invokelatest(Sparrow.find_SeaPol_sigmet_data, "20240816", "1500") === nothing
            # Single-argument form returns the last file for that date
            @test Base.invokelatest(Sparrow.find_SeaPol_sigmet_data, "20240816") == "SEA20240816_130000.RAW3"
            mkpath(joinpath(tmp, "20240817"))
            @test Base.invokelatest(Sparrow.find_SeaPol_sigmet_data, "20240817") === nothing
        finally
            Core.eval(Sparrow, :(sigmet_base = nothing))
        end
    end
end

@testset "safe_exception_string" begin
    @test Sparrow.safe_exception_string(ErrorException("boom")) == "boom"
    @test occursin("DomainError", Sparrow.safe_exception_string(DomainError(-1, "bad")))

    @test Sparrow.safe_exception_string(IOBadShowError()) == "IOBadShowError"

    # RemoteException whose captured exception cannot be printed
    cap = Base.CapturedException(IOBadShowError(), Any[])
    re = Distributed.RemoteException(7, cap)
    out = Sparrow.safe_exception_string(re)
    @test out == "remote IOBadShowError on worker 7 (full message unprintable)"
end

@testset "main and julia_main error paths" begin
    prev_level = Sparrow.MSG_LEVEL[]
    try
        mktempdir() do tmp
            missing_file = joinpath(tmp, "no_such_workflow.jl")

            # main: verbosity from the arguments, then a clear error for a missing workflow file
            args = Sparrow.parse_arguments([missing_file, "--verbose", "0"])
            err = try; Sparrow.main(args); nothing; catch e; e; end
            @test err isa ErrorException
            @test occursin("does not exist", err.msg)
            @test Sparrow.MSG_LEVEL[] == 0

            # Default verbosity resets the level to INFO (silenced via devnull)
            args = Sparrow.parse_arguments([missing_file])
            err = redirect_stdout(devnull) do
                try; Sparrow.main(args); nothing; catch e; e; end
            end
            @test err isa ErrorException
            @test Sparrow.MSG_LEVEL[] == Sparrow.MSG_INFO

            # A workflow file that does not define `workflow` is rejected clearly
            if !isdefined(Sparrow, :workflow)
                empty_wf = joinpath(tmp, "empty_workflow.jl")
                write(empty_wf, "io_main_test_marker = 1\n")
                args = Sparrow.parse_arguments([empty_wf, "--verbose", "0"])
                err = try; Sparrow.main(args); nothing; catch e; e; end
                @test err isa ErrorException
                @test occursin("must define a `workflow` variable", err.msg)
            end

            # julia_main returns nonzero (and prints the error) instead of throwing
            saved_args = copy(ARGS)
            try
                empty!(ARGS); append!(ARGS, [missing_file, "--verbose", "0"])
                errfile = joinpath(tmp, "stderr.txt")
                code = open(errfile, "w") do io
                    redirect_stderr(io) do
                        Sparrow.julia_main()
                    end
                end
                @test code == 1
                @test occursin("does not exist", read(errfile, String))
            finally
                empty!(ARGS); append!(ARGS, saved_args)
            end
        end
    finally
        Sparrow.set_message_level(prev_level)
    end
end
