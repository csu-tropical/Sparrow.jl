# Tests for the message system: levels, filtering, prefixes and timestamps.

using Test
using Sparrow

# Run `f()` with stdout sent to a temporary file and return what was printed.
# A file, unlike a pipe, cannot block when nothing is reading it.
function _capture_messages(f)
    mktemp() do path, io
        redirect_stdout(io) do
            f()
        end
        flush(io)
        read(path, String)
    end
end

@testset "Messaging System" begin

    @testset "set_message_level" begin
        for level in (MSG_ERROR, MSG_WARNING, MSG_INFO, MSG_DEBUG, MSG_TRACE)
            set_message_level(level)
            @test Sparrow.MSG_LEVEL[] == level
        end
        @test (MSG_ERROR, MSG_WARNING, MSG_INFO, MSG_DEBUG, MSG_TRACE) == (0, 1, 2, 3, 4)
    end

    @testset "messages above the current level are hidden" begin
        set_message_level(MSG_INFO)
        output = _capture_messages() do
            Sparrow.msg_warning("warning text")
            Sparrow.msg_info("info text")
            Sparrow.msg_debug("debug text")
            Sparrow.msg_trace("trace text")
        end
        @test occursin("warning text", output)
        @test occursin("info text", output)
        @test !occursin("debug text", output)
        @test !occursin("trace text", output)

        set_message_level(MSG_DEBUG)
        output = _capture_messages() do
            Sparrow.msg_debug("debug text")
            Sparrow.msg_trace("trace text")
        end
        @test occursin("debug text", output)
        @test !occursin("trace text", output)

        set_message_level(MSG_WARNING)
        output = _capture_messages(() -> Sparrow.msg_info("info text"))
        @test isempty(output)
    end

    @testset "each level has its own prefix" begin
        set_message_level(MSG_TRACE)
        output = _capture_messages() do
            Sparrow.msg_warning("w")
            Sparrow.msg_info("i")
            Sparrow.msg_debug("d")
            Sparrow.msg_trace("t")
        end
        @test occursin("WARNING : w", output)
        @test occursin("𓅪 : i", output)
        @test occursin("DEBUG : d", output)
        @test occursin("TRACE : t", output)
    end

    @testset "messages start with a UTC timestamp" begin
        set_message_level(MSG_INFO)
        output = _capture_messages(() -> Sparrow.msg_info("stamped"))
        @test occursin(r"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] 𓅪 : stamped", output)
    end

    @testset "msg_error prints and then throws" begin
        set_message_level(MSG_INFO)
        output = _capture_messages() do
            @test_throws ErrorException("fatal problem") Sparrow.msg_error("fatal problem")
        end
        @test occursin("ERROR : fatal problem", output)

        # Errors throw even when the level hides everything else
        set_message_level(MSG_ERROR)
        output = _capture_messages() do
            @test_throws ErrorException Sparrow.msg_error("still fatal")
        end
        @test occursin("still fatal", output)
    end

    @testset "warnings do not throw" begin
        set_message_level(MSG_INFO)
        _capture_messages() do
            @test Sparrow.msg_warning("just a warning") === nothing
        end
    end

    # Leave the default level for the test files that follow
    set_message_level(MSG_INFO)
end
