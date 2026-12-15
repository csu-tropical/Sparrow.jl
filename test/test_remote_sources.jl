# Tests for the remote data sources (S3BucketSource, HTTPDirSource) and the
# remote branch of `link_base_data`, run against a local HTTP.jl server that
# serves canned S3 ListObjectsV2 XML, an HTML directory index and file bodies.
# No real network access is used.

using Test
using Sparrow
using Dates
using HTTP
using Sockets
using Base64

@workflow_type RemoteSrcTestWorkflow

const RemoteSrcTestRequests = Vector{Any}()   # (path-with-query, headers Dict)

const RemoteSrcTestFiles = [
    "KEVX20181010_140000_V06",
    "KEVX20181010_143000_V06",
    "KEVX20181010_150000_V06",
]

function _remote_src_s3_xml(keys; truncated=false, token=nothing)
    contents = join(("<Contents><Key>$k</Key></Contents>" for k in keys), "\n")
    tail = truncated ? "<IsTruncated>true</IsTruncated>" *
                       (token === nothing ? "" : "<NextContinuationToken>$token</NextContinuationToken>") :
                       "<IsTruncated>false</IsTruncated>"
    return "<?xml version=\"1.0\"?><ListBucketResult>$contents$tail</ListBucketResult>"
end

function _remote_src_handler(req::HTTP.Request)
    hdrs = Dict(String(k) => String(v) for (k, v) in req.headers)
    push!(RemoteSrcTestRequests, (req.target, hdrs))
    target = req.target
    path, _, query = _remote_src_test_partition_target(target)
    xml(body) = HTTP.Response(200, ["Content-Type" => "application/xml"], body)

    if path == "/s3/" || path == "/s3"
        # Paginated listing for prefix "page/", single page otherwise
        if occursin("prefix=page/", query)
            if occursin("continuation-token=tok2", query)
                return xml(_remote_src_s3_xml(["page/c.nc"]))
            elseif occursin("continuation-token=tok1", query)
                return xml(_remote_src_s3_xml(["page/b.nc"]; truncated=true, token="tok2"))
            else
                return xml(_remote_src_s3_xml(["page/a.nc"]; truncated=true, token="tok1"))
            end
        elseif occursin("prefix=notoken/", query)
            # truncated but with no token: must terminate
            return xml(_remote_src_s3_xml(["notoken/a.nc"]; truncated=true))
        elseif occursin("prefix=boom/", query)
            return HTTP.Response(500, "boom")
        elseif occursin("prefix=empty/", query)
            return xml(_remote_src_s3_xml(String[]))
        elseif occursin("prefix=2018/10/10/", query)
            return xml(_remote_src_s3_xml(["2018/10/10/" * f for f in RemoteSrcTestFiles]))
        elseif occursin(r"prefix=hr/(\d\d)/", query)
            hh = match(r"prefix=hr/(\d\d)/", query).captures[1]
            return hh == "05" ? xml(_remote_src_s3_xml(["hr/05/only.grib2", "hr/05/skip.txt"])) :
                                xml(_remote_src_s3_xml(String[]))
        end
        return xml(_remote_src_s3_xml(String[]))
    elseif startswith(path, "/s3/")
        key = path[5:end]
        if endswith(key, "missing.nc") || startswith(key, "hr/") && key != "hr/05/only.grib2"
            return HTTP.Response(404, "not found")
        end
        return HTTP.Response(200, "S3BODY:" * key)
    elseif path == "/dir/2018/10/10/" || path == "/dir/plain/" || path == "/files/"
        links = join(("<a href=\"$f\">$f</a>" for f in RemoteSrcTestFiles), "\n")
        return HTTP.Response(200, "<html><body><a href=\"../\">Parent</a>\n<a href=\".hidden\">h</a>\n" *
                                  "<a href=\"readme.txt\">r</a>\n$links</body></html>")
    elseif path == "/auth/"
        ok = get(hdrs, "Authorization", "") == "Basic " * base64encode("user:pw") ||
             get(hdrs, "Authorization", "") == "Bearer tok123" ||
             get(hdrs, "X-Custom-Key", "") == "k456"
        return ok ? HTTP.Response(200, "<a href=\"secret.nc\">secret.nc</a>") :
                    HTTP.Response(401, "denied")
    elseif path == "/auth/secret.nc"
        get(hdrs, "Authorization", "") == "Bearer tok123" ||
            return HTTP.Response(401, "denied")
        return HTTP.Response(200, "SECRET")
    elseif startswith(path, "/dir/") || startswith(path, "/files/")
        name = basename(path)
        name == "missing.nc" && return HTTP.Response(404, "nope")
        name == "KEVX20181010_150000_V06" && startswith(path, "/files/") &&
            return HTTP.Response(500, "server error")
        return HTTP.Response(200, "HTTPBODY:" * name)
    end
    return HTTP.Response(404, "unknown path $path")
end

function _remote_src_test_partition_target(target)
    i = findfirst('?', target)
    i === nothing && return (target, "", "")
    return (target[1:i-1], "?", target[i+1:end])
end

function _remote_src_start()
    port, sock = Sockets.listenany(ip"127.0.0.1", 18080)
    close(sock)
    server = HTTP.serve!(_remote_src_handler, ip"127.0.0.1", Int(port))
    return server, Int(port)
end

@testset "Remote data sources (local HTTP server)" begin
    server, port = _remote_src_start()
    base = "http://127.0.0.1:$port"
    try
        @testset "S3BucketSource discover/has_data" begin
            empty!(RemoteSrcTestRequests)
            s3 = S3BucketSource(bucket="b", endpoint="$base/s3",
                                prefix_template="{YYYY}/{MM}/{DD}/")
            files = discover_files(s3, "20181010")
            @test sort(files) == sort(RemoteSrcTestFiles)
            @test has_data(s3, "20181010")
            @test occursin("list-type=2", first(RemoteSrcTestRequests)[1])

            # file_pattern filtering
            s3f = S3BucketSource(bucket="b", endpoint="$base/s3",
                                 file_pattern=r"_(143|150)\d+_V06$")
            @test sort(discover_files(s3f, "20181010")) == RemoteSrcTestFiles[2:3]

            # Empty listing
            s3e = S3BucketSource(bucket="b", endpoint="$base/s3", prefix_template="empty/")
            @test discover_files(s3e, "20181010") == String[]
            @test !has_data(s3e, "20181010")
        end

        @testset "S3 pagination, missing token, and errors" begin
            s3p = S3BucketSource(bucket="b", endpoint="$base/s3", prefix_template="page/")
            @test discover_files(s3p, "20181010") == ["a.nc", "b.nc", "c.nc"]

            s3n = S3BucketSource(bucket="b", endpoint="$base/s3", prefix_template="notoken/")
            @test discover_files(s3n, "20181010") == ["a.nc"]

            s3b = S3BucketSource(bucket="b", endpoint="$base/s3", prefix_template="boom/")
            @test discover_files(s3b, "20181010") == String[]
            @test !has_data(s3b, "20181010")

            # Credentials trigger the SigV4 warning but listing still proceeds
            s3k = S3BucketSource(bucket="b", endpoint="$base/s3", prefix_template="empty/",
                                 aws_access_key_id="AK", aws_secret_access_key="SK")
            @test discover_files(s3k, "20181010") == String[]

            # Unreachable endpoint -> warning + empty
            s3x = S3BucketSource(bucket="b", endpoint="http://127.0.0.1:1/s3",
                                 prefix_template="x/")
            @test discover_files(s3x, "20181010") == String[]
        end

        @testset "S3 hour iteration" begin
            s3h = S3BucketSource(bucket="b", endpoint="$base/s3", prefix_template="hr/{hh}/",
                                 file_pattern=r"\.grib2$")
            # Day-level date iterates over all 24 hours
            @test discover_files(s3h, "20181010") == ["only.grib2"]
            # Hour-level date selects one hour
            @test discover_files(s3h, "2018101005") == ["only.grib2"]
            @test discover_files(s3h, "2018101006") == String[]

            # fetch_file searches hours for the file
            dest = mktempdir()
            p = fetch_file(s3h, "only.grib2", dest, "20181010")
            @test read(p, String) == "S3BODY:hr/05/only.grib2"
            # cached on second call
            @test fetch_file(s3h, "only.grib2", dest, "20181010") == p
            @test_throws ErrorException fetch_file(s3h, "absent.grib2", mktempdir(), "20181010")
        end

        @testset "S3 fetch_file" begin
            s3 = S3BucketSource(bucket="b", endpoint="$base/s3")
            dest = joinpath(mktempdir(), "nested")
            p = fetch_file(s3, RemoteSrcTestFiles[1], dest, "20181010")
            @test isfile(p)
            @test read(p, String) == "S3BODY:2018/10/10/" * RemoteSrcTestFiles[1]
            # Existing file returned without re-download
            n = length(RemoteSrcTestRequests)
            @test fetch_file(s3, RemoteSrcTestFiles[1], dest, "20181010") == p
            @test length(RemoteSrcTestRequests) == n
            # 404 rethrows
            @test_throws Exception fetch_file(s3, "missing.nc", dest, "20181010")
        end

        @testset "HTTPDirSource headers" begin
            h = Sparrow._http_auth_headers
            @test h(HTTPDirSource(base_url="x")) == Pair{String,String}[]
            @test h(HTTPDirSource(base_url="x", auth_type=:basic, auth_username="user",
                                         auth_password="pw")) ==
                         ["Authorization" => "Basic " * base64encode("user:pw")]
            @test h(HTTPDirSource(base_url="x", auth_type=:bearer, api_key="tok123")) ==
                  ["Authorization" => "Bearer tok123"]
            @test h(HTTPDirSource(base_url="x", auth_type=:api_key, api_key="k456",
                                  api_key_header="X-Custom-Key")) == ["X-Custom-Key" => "k456"]
            @test h(HTTPDirSource(base_url="x", auth_type=:api_key, api_key="z")) ==
                  ["X-API-Key" => "z"]
        end

        @testset "HTTPDirSource discover_files / has_data" begin
            src = HTTPDirSource(base_url="$base/dir/{YYYY}/{MM}/{DD}/", file_pattern=r"_V06$")
            files = discover_files(src, "20181010")
            @test files == RemoteSrcTestFiles          # no parent link, hidden, or readme.txt
            @test has_data(src, "20181010")

            # missing directory -> 404 -> warning + empty
            src404 = HTTPDirSource(base_url="$base/dir/nothing/")
            @test discover_files(src404, "20181010") == String[]
            @test !has_data(src404, "20181010")

            # Unreachable server
            srcx = HTTPDirSource(base_url="http://127.0.0.1:1/dir/")
            @test discover_files(srcx, "20181010") == String[]
        end

        @testset "HTTPDirSource auth is sent" begin
            @test discover_files(HTTPDirSource(base_url="$base/auth/", auth_type=:basic,
                                        auth_username="user", auth_password="pw"),
                                        "20181010") == ["secret.nc"]
            for src in (HTTPDirSource(base_url="$base/auth/", auth_type=:bearer, api_key="tok123"),
                        HTTPDirSource(base_url="$base/auth/", auth_type=:api_key,
                                      api_key="k456", api_key_header="X-Custom-Key"))
                @test discover_files(src, "20181010") == ["secret.nc"]
            end
            @test discover_files(HTTPDirSource(base_url="$base/auth/"), "20181010") == String[]

            bearer = HTTPDirSource(base_url="$base/auth", auth_type=:bearer, api_key="tok123")
            p = fetch_file(bearer, "secret.nc", mktempdir(), "20181010")  # no trailing slash
            @test read(p, String) == "SECRET"
            @test_throws Exception fetch_file(HTTPDirSource(base_url="$base/auth/"),
                                              "secret.nc", mktempdir(), "20181010")
        end

        @testset "HTTPDirSource fetch_file" begin
            src = HTTPDirSource(base_url="$base/dir/{YYYYMMDD}/")
            dest = joinpath(mktempdir(), "d")
            p = fetch_file(src, "a.nc", dest, "20181010")
            @test read(p, String) == "HTTPBODY:a.nc"
            n = length(RemoteSrcTestRequests)
            @test fetch_file(src, "a.nc", dest, "20181010") == p
            @test length(RemoteSrcTestRequests) == n
            @test_throws Exception fetch_file(src, "missing.nc", dest, "20181010")
        end

        @testset "link_base_data remote branch" begin
            mkwf(tmp; kw...) = RemoteSrcTestWorkflow(
                data_source = HTTPDirSource(base_url="$base/files/", file_pattern=r"_V06$"),
                base_data_dir = joinpath(tmp, "cache"),
                base_archive_dir = joinpath(tmp, "archive"),
                steps = [("step", Sparrow.PassThroughStep, "base_data", true)],
                force_reprocess = false;
                kw...)

            # The listing at /files/ is not defined (404), so use /dir/plain/ for listing
            # and /dir/plain/ for fetching.
            mkwf2(tmp; kw...) = RemoteSrcTestWorkflow(
                data_source = HTTPDirSource(base_url="$base/dir/plain/", file_pattern=r"_V06$"),
                base_data_dir = joinpath(tmp, "cache"),
                base_archive_dir = joinpath(tmp, "archive"),
                steps = [("step", Sparrow.PassThroughStep, "base_data", true)],
                force_reprocess = false;
                kw...)

            cached(tmp) = sort([f for (r, _, fs) in walkdir(joinpath(tmp, "cache")) for f in fs])

            @testset "time window filtering, caching, symlinks" begin
                mktempdir() do tmp
                    wd = mkpath(joinpath(tmp, "work"))
                    wf = mkwf2(tmp)
                    Sparrow.link_base_data("20181010", wf, wd;
                        start_time=DateTime(2018,10,10,14), stop_time=DateTime(2018,10,10,15))
                    @test sort(readdir(wd)) == RemoteSrcTestFiles[1:2]
                    @test all(islink, joinpath.(wd, readdir(wd)))
                    @test cached(tmp) == RemoteSrcTestFiles[1:2]
                    @test read(joinpath(wd, RemoteSrcTestFiles[1]), String) ==
                          "HTTPBODY:" * RemoteSrcTestFiles[1]

                    # Second call: already cached and linked, no new downloads
                    n = length(RemoteSrcTestRequests)
                    Sparrow.link_base_data("20181010", wf, wd;
                        start_time=DateTime(2018,10,10,14), stop_time=DateTime(2018,10,10,15))
                    @test sort(readdir(wd)) == RemoteSrcTestFiles[1:2]
                    @test !any(r -> endswith(r[1], RemoteSrcTestFiles[1]), RemoteSrcTestRequests[n+1:end])
                end
            end

            @testset "no window -> whole day" begin
                mktempdir() do tmp
                    wd = mkpath(joinpath(tmp, "work"))
                    Sparrow.link_base_data("20181010", mkwf2(tmp), wd)
                    @test sort(readdir(wd)) == RemoteSrcTestFiles
                end
            end

            @testset "workflow file_pattern is applied" begin
                mktempdir() do tmp
                    wd = mkpath(joinpath(tmp, "work"))
                    wf = mkwf2(tmp; file_pattern="1430")
                    Sparrow.link_base_data("20181010", wf, wd)
                    @test readdir(wd) == [RemoteSrcTestFiles[2]]
                end
            end

            @testset "already-processed files are skipped" begin
                mktempdir() do tmp
                    wd = mkpath(joinpath(tmp, "work"))
                    wf = mkwf2(tmp)
                    Sparrow.mark_processed(wf, [RemoteSrcTestFiles[1]], Sparrow.archive_root_dir(wf))
                    Sparrow.link_base_data("20181010", wf, wd)
                    @test sort(readdir(wd)) == RemoteSrcTestFiles[2:3]

                    # force_reprocess ignores markers
                    wd2 = mkpath(joinpath(tmp, "work2"))
                    wff = mkwf2(tmp; force_reprocess=true)
                    Sparrow.link_base_data("20181010", wff, wd2)
                    @test sort(readdir(wd2)) == RemoteSrcTestFiles
                end
            end

            @testset "reconcile_markers" begin
                mktempdir() do tmp
                    wd = mkpath(joinpath(tmp, "work"))
                    wf = mkwf2(tmp; reconcile_markers=true)
                    # Existing archived product for the 14:30 scan
                    t = DateTime(2018,10,10,14,30)
                    sd = Sparrow.archive_step_dir(wf, "step", t)
                    mkpath(sd)
                    touch(joinpath(sd, "product_20181010_143000.nc"))
                    Sparrow.link_base_data("20181010", wf, wd)
                    @test sort(readdir(wd)) == [RemoteSrcTestFiles[1], RemoteSrcTestFiles[3]]
                    @test Sparrow.check_processed(wf, RemoteSrcTestFiles[2],
                                                  Sparrow.archive_root_dir(wf))
                    # not downloaded
                    @test !(RemoteSrcTestFiles[2] in cached(tmp))
                end
            end

            @testset "fetch failure warns and continues" begin
                mktempdir() do tmp
                    wd = mkpath(joinpath(tmp, "work"))
                    # /files/ lists all three scans but serves a 500 for the last one
                    wf = RemoteSrcTestWorkflow(
                        data_source = HTTPDirSource(base_url="$base/files/", file_pattern=r"_V06$"),
                        base_data_dir = joinpath(tmp, "cache"),
                        base_archive_dir = joinpath(tmp, "archive"),
                        steps = [("step", Sparrow.PassThroughStep, "base_data", true)],
                        force_reprocess = false)
                    Sparrow.link_base_data("20181010", wf, wd)
                    @test sort(readdir(wd)) == RemoteSrcTestFiles[1:2]
                    @test !(RemoteSrcTestFiles[3] in cached(tmp))
                end
            end
        end
    finally
        close(server)
    end
end
