# Tests for the working-directory and processed-marker helpers.

using Test
using Sparrow
using Dates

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
