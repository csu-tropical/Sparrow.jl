using Test
using Sparrow
using Distributed
using DistributedData

@testset "Realtime Helper Functions" begin

    @testset "poll_directory" begin
        # Create a temporary directory with test files
        tmp = mktempdir()

        # Empty directory
        @test poll_directory(tmp) == String[]

        # Add files
        touch(joinpath(tmp, "file_c.nc"))
        touch(joinpath(tmp, "file_a.nc"))
        touch(joinpath(tmp, "file_b.nc"))
        touch(joinpath(tmp, ".hidden"))
        mkdir(joinpath(tmp, "subdir"))

        files = poll_directory(tmp)
        @test length(files) == 3
        # Should be reversed (newest first by name)
        @test files[1] == "file_c.nc"
        @test files[2] == "file_b.nc"
        @test files[3] == "file_a.nc"

        # Hidden files excluded
        @test !(".hidden" in files)
        # Directories excluded
        @test !("subdir" in files)

        rm(tmp, recursive=true)
    end

    @testset "poll_directory non-existent" begin
        # Non-existent directory should return empty, not crash
        files = poll_directory("/nonexistent/path/that/does/not/exist")
        @test files == String[]
    end

    @testset "poll_directory with only hidden files" begin
        tmp = mktempdir()
        touch(joinpath(tmp, ".hidden1"))
        touch(joinpath(tmp, ".hidden2"))
        @test poll_directory(tmp) == String[]
        rm(tmp, recursive=true)
    end

    @testset "poll_directory with only directories" begin
        tmp = mktempdir()
        mkdir(joinpath(tmp, "dir1"))
        mkdir(joinpath(tmp, "dir2"))
        @test poll_directory(tmp) == String[]
        rm(tmp, recursive=true)
    end
end

@workflow_type RTHelperTestWorkflow

# Build a workflow that finishes immediately (the requested day has no data)
function rt_helper_workflow(tmp)
    return RTHelperTestWorkflow(
        base_data_dir = joinpath(tmp, "data"),
        base_working_dir = joinpath(tmp, "work"),
        base_archive_dir = joinpath(tmp, "archive"),
        force_reprocess = false,
        span_seconds = "1D",
        datetime = "20240101",
        steps = [("copy", PassThroughStep, "base_data", true)],
    )
end

# A future that is already complete
function rt_ready_future(value)
    f = Distributed.Future()
    put!(f, value)
    return f
end

# Run `f` with messages silenced, restoring the previous level
function rt_quiet(f)
    prev = Sparrow.MSG_LEVEL[]
    Sparrow.set_message_level(Sparrow.MSG_ERROR)
    try
        return f()
    finally
        Sparrow.set_message_level(prev)
    end
end

@testset "Realtime task-slot helpers" begin

    @testset "check_and_fetch_task!" begin
        rt_quiet() do
            mktempdir() do tmp
                wf = rt_helper_workflow(tmp)
                archive = Sparrow.archive_root_dir(wf)

                # Unassigned slot, and slot marked "none"
                tasks = Array{Distributed.Future}(undef, 2)
                filequeue = fill("none", 2)
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 1, wf, archive) == :open
                tasks[1] = rt_ready_future("done")
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 1, wf, archive) == :open

                # Completed task: slot is cleared
                filequeue[1] = "scan_a.nc"
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 1, wf, archive) == :ready
                @test filequeue[1] == "none"

                # Errored task (a local self-call returns the error rather than throwing;
                # the throwing case needs a remote worker, see test_distributed.jl)
                tasks[2] = remotecall(() -> error("boom"), myid())
                filequeue[2] = "scan_b.nc"
                @test_throws Exception wait(tasks[2])
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 2, wf, archive) == :ready
                @test filequeue[2] == "none"

                # Task still running, file not yet marked processed
                tasks[1] = Distributed.Future()
                filequeue[1] = "scan_c.nc"
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 1, wf, archive) == :running
                @test filequeue[1] == "scan_c.nc"

                # Running task whose file is already marked processed in the archive
                Sparrow.mark_processed(wf, ["scan_c.nc"], archive)
                finisher = @async (sleep(0.2); put!(tasks[1], "finished"))
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 1, wf, archive) == :processed
                @test filequeue[1] == "none"
                wait(finisher)

                # ... and when fetching that task fails
                tasks[1] = Distributed.Future()
                filequeue[1] = "scan_c.nc"
                finisher = @async (sleep(0.2); put!(tasks[1], Distributed.RemoteException(1, Base.CapturedException(ErrorException("boom"), Any[]))))
                @test Sparrow.check_and_fetch_task!(tasks, filequeue, 1, wf, archive) == :processed
                @test filequeue[1] == "none"
                wait(finisher)
            end
        end
    end

    @testset "assign_to_slot! runs the workflow on a worker" begin
        rt_quiet() do
            mktempdir() do tmp
                wf = rt_helper_workflow(tmp)
                tasks = Array{Distributed.Future}(undef, 2)
                filequeue = fill("none", 2)
                # With no extra workers, workers() is the main process
                slot = 1
                Sparrow.assign_to_slot!(tasks, filequeue, slot, "scan_a.nc", wf)
                @test filequeue[slot] == "scan_a.nc"
                @test fetch(tasks[slot]) == "not processed due to missing data"
            end
        end
    end

    @testset "find_open_slot!" begin
        rt_quiet() do
            mktempdir() do tmp
                wf = rt_helper_workflow(tmp)
                archive = Sparrow.archive_root_dir(wf)
                tasks = Array{Distributed.Future}(undef, 2)
                filequeue = fill("none", 2)

                # Empty queue: the first slot is taken
                @test Sparrow.find_open_slot!(tasks, filequeue, "scan_a.nc", wf, archive) == 1
                @test filequeue[1] == "scan_a.nc"
                wait(tasks[1])

                # Slot 1 holds a finished task, so it is reclaimed ahead of slot 2
                @test Sparrow.find_open_slot!(tasks, filequeue, "scan_b.nc", wf, archive) == 1
                @test filequeue[1] == "scan_b.nc"

                # Both slots busy with unfinished tasks: no slot available
                tasks[1] = Distributed.Future(); filequeue[1] = "run_1.nc"
                tasks[2] = Distributed.Future(); filequeue[2] = "run_2.nc"
                @test Sparrow.find_open_slot!(tasks, filequeue, "scan_c.nc", wf, archive) == -1
                @test filequeue == ["run_1.nc", "run_2.nc"]

                # A slot finishes: it is chosen (only slot 1 maps to a worker when
                # no extra workers exist, so free that one)
                put!(tasks[1], "done")
                @test Sparrow.find_open_slot!(tasks, filequeue, "scan_c.nc", wf, archive) == 1
                @test filequeue == ["scan_c.nc", "run_2.nc"]
            end
        end
    end

    @testset "wait_for_slot!" begin
        rt_quiet() do
            mktempdir() do tmp
                wf = rt_helper_workflow(tmp)
                archive = Sparrow.archive_root_dir(wf)
                tasks = Array{Distributed.Future}(undef, 2)
                filequeue = ["run_1.nc", "run_2.nc"]
                tasks[1] = Distributed.Future()
                tasks[2] = Distributed.Future()

                # Nothing frees up within the timeout
                t0 = time()
                @test Sparrow.wait_for_slot!(tasks, filequeue, "scan_a.nc", wf, archive, 1) == -1
                @test time() - t0 >= 1
                @test filequeue == ["run_1.nc", "run_2.nc"]

                # A zero timeout returns immediately
                @test Sparrow.wait_for_slot!(tasks, filequeue, "scan_a.nc", wf, archive, 0) == -1

                # A slot opens while waiting
                opener = @async (sleep(0.3); put!(tasks[1], "done"))
                @test Sparrow.wait_for_slot!(tasks, filequeue, "scan_a.nc", wf, archive, 30) == 1
                @test filequeue == ["scan_a.nc", "run_2.nc"]
                wait(opener)
                wait(tasks[1])
            end
        end
    end

    @testset "clear_finished_tasks!" begin
        rt_quiet() do
            mktempdir() do tmp
                wf = rt_helper_workflow(tmp)
                archive = Sparrow.archive_root_dir(wf)
                tasks = Array{Distributed.Future}(undef, 3)
                filequeue = ["done_1.nc", "run_2.nc", "none"]
                tasks[1] = rt_ready_future("done")
                tasks[2] = Distributed.Future()

                @test Sparrow.clear_finished_tasks!(tasks, filequeue, wf, archive) == 1
                @test filequeue == ["none", "run_2.nc", "none"]

                # Nothing left to clear
                @test Sparrow.clear_finished_tasks!(tasks, filequeue, wf, archive) == 0

                # A slot whose file is marked processed counts as cleared too
                Sparrow.mark_processed(wf, ["run_2.nc"], archive)
                put!(tasks[2], "done")
                @test Sparrow.clear_finished_tasks!(tasks, filequeue, wf, archive) == 1
                @test all(==("none"), filequeue)
            end
        end
    end
end
