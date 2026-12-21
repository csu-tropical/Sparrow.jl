# End-to-end realtime tests: a file that lands in the data directory while the
# realtime loop is running must be carried through the workflow steps, archived
# and marked processed. Unlike the slot-helper tests in test_realtime.jl, these
# check the product of the run, not just that a task was dispatched.
#
# No workers are needed: with none added, `workers()` is the main process, which
# then serves as the single task slot.

using Test
using Sparrow
using Dates
using Distributed

@workflow_type RealtimeE2EWorkflow

# A step that always raises, to exercise the failed-attempt accounting
@workflow_step RealtimeE2EFailStep
function Sparrow.workflow_step(workflow::RealtimeE2EWorkflow, ::Type{RealtimeE2EFailStep},
                               input_dir::String, output_dir::String; kwargs...)
    error("deliberate failure")
end

# A stand-in for a remote source (S3, HTTP): files live in `dir`, are listed
# by name whatever the date, and are "downloaded" by copying. Records fetches.
struct RealtimeE2ERemoteSource <: Sparrow.DataSource
    dir::String
    fetched::Vector{String}
end
Sparrow.is_remote(::RealtimeE2ERemoteSource) = true
Sparrow.discover_files(source::RealtimeE2ERemoteSource, date::String) = sort(readdir(source.dir); rev = true)
function Sparrow.fetch_file(source::RealtimeE2ERemoteSource, filename::String, dest_dir::String, date::String)
    push!(source.fetched, filename)
    return cp(joinpath(source.dir, filename), joinpath(dest_dir, filename))
end

function rt_e2e_workflow(tmp; kwargs...)
    return RealtimeE2EWorkflow(;
        base_data_dir = joinpath(tmp, "data"),
        base_working_dir = joinpath(tmp, "work"),
        base_archive_dir = joinpath(tmp, "archive"),
        force_reprocess = false,
        realtime = true,
        datetime = "now",
        span_seconds = 60,
        poll_interval = 1,
        steps = [("copy", PassThroughStep, "base_data", true)],
        kwargs...)
end

function rt_e2e_wait_for(cond; timeout = 30)
    deadline = time() + timeout
    while time() < deadline
        cond() && return true
        sleep(0.1)
    end
    return false
end

# The loop swallows errors raised inside its body, so keep interrupting until
# one lands in the sleep between polls and ends it.
function rt_e2e_stop_loop(task::Task; timeout = 30)
    deadline = time() + timeout
    while !istaskdone(task) && time() < deadline
        try
            schedule(task, InterruptException(); error = true)
        catch
        end
        sleep(0.1)
    end
    return istaskdone(task)
end

function rt_e2e_archived(tmp)
    archive = joinpath(tmp, "archive")
    isdir(archive) || return String[]
    return sort([f for (root, _, files) in walkdir(archive)
                 for f in files if !occursin(".sparrow", root)])
end

"""
Run the realtime loop over `wf` with output captured, call `body()` while it
runs, then stop the loop. Returns the captured log text.
"""
function rt_e2e_run(body, wf)
    logfile = tempname()
    prev = Sparrow.MSG_LEVEL[]
    try
        open(logfile, "w") do io
            redirect_stdout(io) do
                redirect_stderr(io) do
                    Sparrow.set_message_level(Sparrow.MSG_DEBUG)
                    task = @async try
                        Sparrow.assign_workers(wf)
                    catch e
                        e
                    end
                    try
                        body()
                    finally
                        rt_e2e_stop_loop(task)
                    end
                end
            end
        end
    finally
        Sparrow.set_message_level(prev)
    end
    text = read(logfile, String)
    rm(logfile; force = true)
    return text
end

@testset "Realtime end to end" begin

    @testset "a file that just arrived is archived and marked" begin
        mktempdir() do tmp
            wf = rt_e2e_workflow(tmp)
            # Stamped a few seconds in the past, as a completed scan always is
            scan_time = now(UTC) - Dates.Second(10)
            name = "cfrad.$(Dates.format(scan_time, "YYYYmmdd_HHMMSS")).nc"
            day_dir = mkpath(joinpath(tmp, "data", Dates.format(now(UTC), "YYYYmmdd")))

            archived = false
            log = rt_e2e_run(wf) do
                write(joinpath(day_dir, name), "sweep")
                archived = rt_e2e_wait_for(() -> name in rt_e2e_archived(tmp))
            end
            archived || print(stderr, log)

            @test archived
            @test rt_e2e_archived(tmp) == [name]
            @test Sparrow.check_processed(wf, name, Sparrow.archive_root_dir(wf))
            # Once processed it is not dispatched again
            @test count("$name assigned to task slot", log) == 1
        end
    end

    @testset "files with an old or unreadable time are still processed" begin
        mktempdir() do tmp
            # A flat directory replaying an earlier flight: the name carries no
            # timestamp Sparrow recognizes, so only presence and markers matter
            wf = rt_e2e_workflow(tmp; date_subdir = false)
            data_dir = mkpath(joinpath(tmp, "data"))
            name = "nrm241007203300.RAWPK7G"

            archived = false
            log = rt_e2e_run(wf) do
                write(joinpath(data_dir, name), "sweep")
                archived = rt_e2e_wait_for(() -> name in rt_e2e_archived(tmp))
            end
            archived || print(stderr, log)

            @test archived
            @test Sparrow.check_processed(wf, name, Sparrow.archive_root_dir(wf))
            @test count("$name assigned to task slot", log) == 1
        end
    end

    @testset "a burst of files is processed once each" begin
        mktempdir() do tmp
            wf = rt_e2e_workflow(tmp; date_subdir = false)
            data_dir = mkpath(joinpath(tmp, "data"))
            names = ["sweep_$(i).raw" for i in 1:5]

            done = false
            log = rt_e2e_run(wf) do
                for name in names
                    write(joinpath(data_dir, name), name)
                end
                done = rt_e2e_wait_for(() -> rt_e2e_archived(tmp) == names)
                # Leave a few more polls for any wrongful re-dispatch to show up
                sleep(3)
            end
            done || print(stderr, log)

            @test done
            for name in names
                @test count("$name assigned to task slot", log) == 1
                # The archived copy is this file's content, not a neighbour's
                @test read(joinpath(tmp, "archive", "copy", name), String) == name
            end
            # Nothing is left behind in the working directory
            @test isempty(readdir(joinpath(tmp, "work")))
        end
    end

    @testset "a failing file is retried up to max_file_retries, then left alone" begin
        mktempdir() do tmp
            wf = rt_e2e_workflow(tmp; date_subdir = false, max_file_retries = 2,
                                 steps = [("bad", RealtimeE2EFailStep, "base_data", true)])
            data_dir = mkpath(joinpath(tmp, "data"))
            name = "broken.raw"
            root = Sparrow.archive_root_dir(wf)

            gave_up = false
            log = rt_e2e_run(wf) do
                write(joinpath(data_dir, name), "x")
                gave_up = rt_e2e_wait_for(() -> Sparrow.failure_count(wf, name, root) >= 2)
                sleep(3)
            end
            gave_up || print(stderr, log)

            @test gave_up
            @test Sparrow.failure_count(wf, name, root) == 2
            @test count("$name assigned to task slot", log) == 2
            @test occursin("Giving up on $name after 2 failed attempts", log)
            @test !Sparrow.check_processed(wf, name, root)
            @test isempty(rt_e2e_archived(tmp))
        end
    end

    @testset "a step that archives nothing counts as a failed attempt" begin
        mktempdir() do tmp
            # filterByTimeStep drops a file whose scan time cannot be read
            wf = rt_e2e_workflow(tmp; date_subdir = false, max_file_retries = 1,
                                 steps = [("filtered", filterByTimeStep, "base_data", true)])
            data_dir = mkpath(joinpath(tmp, "data"))
            name = "unreadable.raw"
            root = Sparrow.archive_root_dir(wf)

            counted = false
            log = rt_e2e_run(wf) do
                write(joinpath(data_dir, name), "x")
                counted = rt_e2e_wait_for(() -> Sparrow.failure_count(wf, name, root) >= 1)
            end
            counted || print(stderr, log)

            @test counted
            @test occursin("No products were archived for $name", log)
            @test !Sparrow.check_processed(wf, name, root)
        end
    end

    @testset "file_settle_seconds holds back a file that is still growing" begin
        mktempdir() do tmp
            wf = rt_e2e_workflow(tmp; date_subdir = false, file_settle_seconds = 3)
            data_dir = mkpath(joinpath(tmp, "data"))
            name = "growing.raw"
            path = joinpath(data_dir, name)

            archived = false
            log = rt_e2e_run(wf) do
                # Written in three pieces, each well inside the settle time
                for piece in ("a", "b", "c")
                    open(io -> write(io, piece), path, "a")
                    sleep(1.5)
                end
                archived = rt_e2e_wait_for(() -> name in rt_e2e_archived(tmp))
            end
            archived || print(stderr, log)

            @test archived
            @test read(joinpath(tmp, "archive", "copy", name), String) == "abc"
            @test count("$name assigned to task slot", log) == 1
        end
    end

    @testset "a file from a remote source is fetched and processed alone" begin
        mktempdir() do tmp
            remote = mkpath(joinpath(tmp, "remote"))
            source = RealtimeE2ERemoteSource(remote, String[])
            wf = rt_e2e_workflow(tmp; data_source = source)
            scan_time = now(UTC) - Dates.Second(10)
            name = "cfrad.$(Dates.format(scan_time, "YYYYmmdd_HHMMSS")).nc"
            # A neighbour inside the same window must not be pulled in with it
            other = "cfrad.$(Dates.format(scan_time + Dates.Second(5), "YYYYmmdd_HHMMSS")).nc"
            write(joinpath(remote, name), "sweep")
            write(joinpath(remote, other), "sweep")

            status = redirect_stdout(devnull) do
                Sparrow.process_realtime_file(wf, name)
            end

            @test status == "processed successfully"
            @test source.fetched == [name]
            @test rt_e2e_archived(tmp) == [name]
            @test Sparrow.check_processed(wf, name, Sparrow.archive_root_dir(wf))
            @test !Sparrow.check_processed(wf, other, Sparrow.archive_root_dir(wf))
        end
    end

    @testset "file_settled!" begin
        mktempdir() do tmp
            path = joinpath(tmp, "f")
            write(path, "12")
            seen = Dict{String,Tuple{Int,Float64}}()
            # First sighting starts the clock
            @test !Sparrow.file_settled!(seen, "f", path, 5; at = 100.0)
            @test !Sparrow.file_settled!(seen, "f", path, 5; at = 104.0)
            @test Sparrow.file_settled!(seen, "f", path, 5; at = 105.0)
            # A size change restarts it
            write(path, "1234")
            @test !Sparrow.file_settled!(seen, "f", path, 5; at = 106.0)
            @test !Sparrow.file_settled!(seen, "f", path, 5; at = 110.0)
            @test Sparrow.file_settled!(seen, "f", path, 5; at = 111.0)
            # No local path (remote source) is always settled; a vanished file never is
            @test Sparrow.file_settled!(seen, "g", nothing, 5; at = 0.0)
            @test !Sparrow.file_settled!(seen, "h", joinpath(tmp, "missing"), 5; at = 0.0)
            # A path that cannot be examined at all is not settled either
            @test !Sparrow.file_settled!(seen, "i", "bad\0path", 5; at = 0.0)
            @test !haskey(seen, "i")
        end
    end

    # Needs a real worker process, so it runs with the distributed tests
    if get(ENV, "SPARROW_RUN_DISTRIBUTED_TESTS", "0") == "1"
        @testset "checking a slot does not wait for a busy worker" begin
            pids = addprocs(1; exeflags = "--project=$(Base.active_project())")
            try
                # Two steps: the macro can only be expanded once Sparrow is loaded
                Distributed.remotecall_eval(Main, pids, :(using Sparrow))
                Distributed.remotecall_eval(Main, pids, :(@workflow_type RealtimeE2EWorkflow))
                mktempdir() do tmp
                    wf = rt_e2e_workflow(tmp; date_subdir = false)
                    data_dir = mkpath(joinpath(tmp, "data"))
                    name = "sweep.raw"
                    write(joinpath(data_dir, name), "x")
                    slot = findfirst(==(pids[1]), workers())

                    # Occupy the worker with work that never yields, as a long
                    # computation does, then queue a file behind it
                    busy = remotecall(pids[1]) do
                        t = time()
                        while time() - t < 8
                        end
                        return true
                    end
                    sleep(0.5)
                    tasks = Array{Distributed.Future}(undef, length(workers()))
                    filequeue = fill("none", length(workers()))
                    prev = Sparrow.MSG_LEVEL[]
                    Sparrow.set_message_level(Sparrow.MSG_ERROR)
                    try
                        Sparrow.assign_to_slot!(tasks, filequeue, slot, name, wf;
                                                path = joinpath(data_dir, name))
                        elapsed = @elapsed status = Sparrow.check_and_fetch_task!(
                            tasks, filequeue, slot, wf, Sparrow.archive_root_dir(wf))
                        @test status == :running
                        # The poller must be able to move on to other slots at once
                        @test elapsed < 2
                        @test fetch(busy)
                        @test fetch(tasks[slot]) == "processed successfully"
                    finally
                        Sparrow.set_message_level(prev)
                    end
                end
            finally
                rmprocs(pids)
            end
        end
    end
end
