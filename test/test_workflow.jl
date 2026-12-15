# Tests for workflow types, parameter access and step dispatch.

using Test
using Sparrow
using Dates

@workflow_type WFTestWorkflow
@workflow_types WFTestWorkflowA WFTestWorkflowB
@workflow_step WFTestCustomStep
@workflow_step WFTestUnimplementedStep

# A user-defined step: records its arguments and copies its input to its output.
const WF_STEP_CALLS = Any[]
function Sparrow.workflow_step(workflow::WFTestWorkflow, ::Type{WFTestCustomStep},
                               input_dir::String, output_dir::String;
                               step_name::String, step_num::Int,
                               start_time::DateTime, stop_time::DateTime, kwargs...)
    push!(WF_STEP_CALLS, (; input_dir, output_dir, step_name, step_num, start_time, stop_time))
    for f in readdir(input_dir)
        cp(joinpath(input_dir, f), joinpath(output_dir, f))
    end
end

@testset "Workflow types" begin

    @testset "@workflow_type and @workflow_types" begin
        @test WFTestWorkflow <: Sparrow.SparrowWorkflow
        @test WFTestWorkflowA <: Sparrow.SparrowWorkflow
        @test WFTestWorkflowB <: Sparrow.SparrowWorkflow
        @test WFTestWorkflowA != WFTestWorkflowB

        # Defining a type again is a no-op rather than a redefinition error
        @test (@workflow_type WFTestWorkflow) === nothing
        @test (@workflow_step WFTestCustomStep) === nothing
    end

    @testset "keyword constructor stores string keys" begin
        wf = WFTestWorkflow(name = "test", count = 3, ratio = 0.5,
                            enabled = true, list = [1, 2], table = Dict("a" => 1))
        @test wf.params isa Dict{String,Any}
        @test sort(collect(keys(wf.params))) ==
              ["count", "enabled", "list", "name", "ratio", "table"]
        @test wf["name"] == "test"
        @test wf["count"] === 3
        @test wf["ratio"] === 0.5
        @test wf["enabled"] === true
        @test wf["list"] == [1, 2]
        @test wf["table"] == Dict("a" => 1)
    end

    @testset "setindex!, length and iteration" begin
        wf = WFTestWorkflow(a = 1, b = 2)
        @test length(wf) == 2
        wf["a"] = 10
        wf["c"] = 3
        @test wf["a"] == 10
        @test length(wf) == 3
        @test Dict(k => v for (k, v) in wf) == Dict("a" => 10, "b" => 2, "c" => 3)
    end

    @testset "a missing required parameter is an error that names it" begin
        wf = WFTestWorkflow(present = 1)
        err = try
            redirect_stdout(devnull) do
                wf["absent"]
            end
            nothing
        catch e
            e
        end
        @test err isa ErrorException
        @test occursin("'absent'", err.msg)
        @test occursin("WFTestWorkflow", err.msg)
        @test occursin("present", err.msg)
    end

    @testset "get_param returns the default only when the key is missing" begin
        wf = WFTestWorkflow(set = "value", falsy = false, nothing_value = nothing)
        @test Sparrow.get_param(wf, "set", "default") == "value"
        @test Sparrow.get_param(wf, "falsy", true) === false
        @test Sparrow.get_param(wf, "nothing_value", 1) === nothing
        @test Sparrow.get_param(wf, "missing", 99) == 99
    end

    @testset "typed get_param checks presence and type" begin
        wf = WFTestWorkflow(name = "radar", count = 3)
        @test Sparrow.get_param(wf, "name", String) == "radar"
        @test Sparrow.get_param(wf, "count", Integer) === 3
        redirect_stdout(devnull) do
            @test_throws ErrorException Sparrow.get_param(wf, "count", String)
            @test_throws ErrorException Sparrow.get_param(wf, "missing", String)
        end
    end
end

@testset "Step dispatch with run_workflow_step" begin
    date = "20240816"
    start_time = DateTime(2024, 8, 16, 12)
    stop_time = DateTime(2024, 8, 16, 13)

    mktempdir() do temp_dir
        input_dir = joinpath(temp_dir, "base_data", date)
        mkpath(input_dir)
        write(joinpath(input_dir, "scan1.nc"), "data")
        for step in ("custom", "passthrough", "unimplemented")
            mkpath(joinpath(temp_dir, step, date))
        end

        wf = WFTestWorkflow(steps = [
            ("custom", WFTestCustomStep, "base_data", false),
            ("passthrough", PassThroughStep, "custom", true),
            ("unimplemented", WFTestUnimplementedStep, "passthrough", false),
        ])

        @testset "a user-defined step gets the step's directories and times" begin
            empty!(WF_STEP_CALLS)
            redirect_stdout(devnull) do
                Sparrow.run_workflow_step(wf, 1, start_time, stop_time, temp_dir)
            end
            @test length(WF_STEP_CALLS) == 1
            call = only(WF_STEP_CALLS)
            @test call.input_dir == input_dir
            @test call.output_dir == joinpath(temp_dir, "custom", date)
            @test call.step_name == "custom"
            @test call.step_num == 1
            @test call.start_time == start_time
            @test call.stop_time == stop_time
            @test isfile(joinpath(temp_dir, "custom", date, "scan1.nc"))
        end

        @testset "a Sparrow-provided step reads the previous step's output" begin
            redirect_stdout(devnull) do
                Sparrow.run_workflow_step(wf, 2, start_time, stop_time, temp_dir)
            end
            @test read(joinpath(temp_dir, "passthrough", date, "scan1.nc"), String) == "data"
        end

        @testset "a step with no implementation is an error" begin
            err = try
                redirect_stdout(devnull) do
                    Sparrow.run_workflow_step(wf, 3, start_time, stop_time, temp_dir)
                end
                nothing
            catch e
                e
            end
            @test err isa ErrorException
            @test occursin("unimplemented is not implemented", err.msg)
        end
    end
end
