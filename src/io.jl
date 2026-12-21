# IO helper functions and workflow steps

function initialize_working_dirs(workflow::SparrowWorkflow, date;
                                  start_time::DateTime=DateTime(1970), stop_time::DateTime=DateTime(2100),
                                  only_files::Union{Nothing,Vector{String}}=nothing)

    # Set up the working directories
    base_working_dir = workflow["base_working_dir"]
    steps = length(workflow["steps"])
    temp_dir = joinpath(base_working_dir, randstring(6))
    mkpath(temp_dir)

    # This directory holds raw data from the base_data_dir, which may be in SIGMET format or already converted to CfRadial
    working_dir = joinpath(temp_dir, "base_data", date)
    mkpath(working_dir)
    link_base_data(date, workflow, working_dir; start_time=start_time, stop_time=stop_time,
                   only_files=only_files)

    for (step_name, step_type, input_name, archive) in workflow["steps"]
        step_dir = joinpath(temp_dir, step_name, date)
        mkpath(step_dir)
    end

    return temp_dir
end

"""
    archive_workflow(workflow, temp_dir, date; start_time=DateTime(1970)) → Vector{String}

Move each archived step's products out of the working tree and into
`base_archive_dir`. Every product is filed by the timestamp in its own filename
(gridded products are `gridded_<kind>_<YYYYMMDD_hhmmss>.nc`, CfRadial files
`cfrad.YYYYMMDD_hhmmss...`), so an hour- or minute-resolution archive layout
splits a chunk that spans a unit boundary across the directories its products
belong to. `start_time` (the chunk start) is the fallback for a name with no
recognizable timestamp.
"""
function archive_workflow(workflow::SparrowWorkflow, temp_dir, date;
                          start_time::DateTime=DateTime(1970))

    msg_info("Archiving the processed data...")
    flush(stdout)

    processed_files = String[]
    # The stable archive root never contains a placeholder, so this can never
    # create a literal "{YYYYMMDD}" directory; the dated per-step directories
    # are made below, once per distinct destination.
    mkpath(archive_root_dir(workflow))

    fallback_time = start_time > DateTime(1970) ? start_time : first(_date_window(_date_string(date)))

    force = workflow["force_reprocess"]
    for (step_name, step_type, input_name, archive) in workflow["steps"]
        if archive
            step_dir = joinpath(temp_dir, step_name, date)
            step_files = readdir(step_dir; join=true)
            filter!(!isdir,step_files)
            append!(processed_files, step_files)
            # Group by destination so each directory is created and moved into once
            groups = Dict{String,Vector{String}}()
            for file in step_files
                file_time = something(_parse_filename_time(basename(file)), fallback_time)
                dest = archive_step_dir(workflow, step_name, file_time)
                push!(get!(groups, dest, String[]), file)
            end
            for (step_archive_dir, files) in groups
                mkpath(step_archive_dir)
                msg_debug("Archiving $(files) to $(step_archive_dir)...")
                archive_files(files, step_archive_dir, force)
            end
        end
    end

    return processed_files
end

# `only_files` (realtime mode) names the exact inputs to link: full paths for a
# local source, file names for a remote one. The data source is then not listed
# and the time window is not applied, since the caller built the window from the
# files themselves.
function link_base_data(date, workflow, raw_working_dir;
                        start_time::DateTime=DateTime(1970), stop_time::DateTime=DateTime(2100),
                        only_files::Union{Nothing,Vector{String}}=nothing)

    # The processed-file markers live at the stable archive root, which does not
    # depend on the date or the directory unit.
    base_archive_dir = archive_root_dir(workflow)
    force_reprocess = workflow["force_reprocess"]
    # When set, a missing .sparrow marker is reconciled against existing archived
    # products (see `archived_output_exists`): if every archive step already has
    # output for this scan, write the marker and skip. Default false, consistent
    # with the conservative abort mode — recovers pre-marker broken runs without
    # reprocessing already-finished volumes.
    reconcile = get_param(workflow, "reconcile_markers", false)
    source = get_data_source(workflow)

    if is_remote(source)
        # Remote source: discover files, filter by time window, download into
        # base_data_dir as a local cache, then symlink into the working directory
        # The remote source owns its own layout, so discovery stays day-based;
        # only the local cache follows base_data_dir's unit directories.
        cache_fallback_time = start_time > DateTime(1970) ? start_time :
                              first(_date_window(_date_string(date)))
        made_cache_dirs = Set{String}()
        remote_files = discover_files(source, date)
        # The workflow's own file_pattern (if any) applies here too, on top of
        # whatever pattern the data source itself may already filter by, so a
        # data_source with no pattern of its own still honours the workflow's.
        remote_files = filter_by_file_pattern(resolve_file_pattern(workflow), remote_files)
        # Filter by time window to avoid downloading the entire day
        if only_files !== nothing
            wanted = Set(basename.(only_files))
            remote_files = filter(f -> basename(f) in wanted, remote_files)
        elseif start_time > DateTime(1970) && stop_time < DateTime(2100)
            remote_files = _filter_files_by_time(remote_files, start_time, stop_time)
            msg_info("Filtered to $(length(remote_files)) files in time window $(start_time) to $(stop_time)")
        end
        for filename in remote_files
            fname = basename(filename)
            if !force_reprocess
                if check_processed(workflow, fname, base_archive_dir)
                    msg_debug("File $fname already processed by $(typeof(workflow)), skipping...")
                    continue
                elseif reconcile
                    # File not downloaded yet; key reconcile off the filename time.
                    scan_start = _parse_filename_time(fname)
                    if scan_start !== nothing && archived_output_exists(workflow, scan_start)
                        mark_processed(workflow, [fname], base_archive_dir)
                        msg_info("Reconciled $fname: products already archived, marking processed and skipping")
                        continue
                    end
                end
            end
            # Cache each file under the unit directory its own time belongs to,
            # so the cache mirrors the layout a local source would have.
            file_time = something(_parse_filename_time(fname), cache_fallback_time)
            cache_dir = data_dir(workflow, file_time)
            if !(cache_dir in made_cache_dirs)
                mkpath(cache_dir)
                push!(made_cache_dirs, cache_dir)
            end
            cached_file = joinpath(cache_dir, fname)
            if !isfile(cached_file)
                try
                    fetch_file(source, fname, cache_dir, date)
                catch e
                    msg_warning("Failed to fetch $fname: $(safe_exception_string(e))")
                    continue
                end
            else
                msg_debug("File $fname already cached in $cache_dir")
            end
            # Symlink cached file into working directory
            link = joinpath(raw_working_dir, fname)
            if !islink(link) && !isfile(link)
                symlink(cached_file, link)
            end
        end
    else
        # Local source: read every unit directory the chunk overlaps, so a chunk
        # spanning a directory boundary (a rapid-scan volume crossing the top of
        # the hour, say) still sees all of its files.
        if start_time > DateTime(1970) && stop_time < DateTime(2100)
            window_start, window_stop = start_time, stop_time
        else
            window_start, window_stop = _date_window(_date_string(date))
        end
        if only_files !== nothing
            data_files, found_dir = filter(isfile, only_files), true
        else
            data_files, found_dir = _list_unit_files(source, window_start, window_stop)
        end
        # As above: apply the workflow's file_pattern on top of the source's own
        # (for the default LocalDirSource, get_data_source already gave it the
        # same pattern, so this is a harmless no-op second pass).
        data_files = filter_by_file_pattern(resolve_file_pattern(workflow), data_files)
        if !found_dir
            src_data_dirs = unit_dirs(source, window_start, window_stop)
            listed = length(src_data_dirs) == 1 ? first(src_data_dirs) :
                     "$(first(src_data_dirs)) ... $(last(src_data_dirs)) " *
                     "($(length(src_data_dirs)) directories)"
            msg_warning("Local data directory $listed does not exist")
            return
        end
        # Filter by time window so chunked runs only see their own files
        if only_files === nothing && start_time > DateTime(1970) && stop_time < DateTime(2100)
            data_files = _filter_files_by_time(data_files, start_time, stop_time)
        end
        for file in data_files
            if !force_reprocess
                if check_processed(workflow, file, base_archive_dir)
                    msg_debug("File $(basename(file)) already processed by $(typeof(workflow)), skipping...")
                    continue
                elseif reconcile
                    scan_start = get_scan_start(file)
                    if scan_start > DateTime(1970) && archived_output_exists(workflow, scan_start)
                        mark_processed(workflow, [file], base_archive_dir)
                        msg_info("Reconciled $(basename(file)): products already archived, marking processed and skipping")
                        continue
                    end
                end
            end
            link = joinpath(raw_working_dir, basename(file))
            # Two unit directories could hold the same basename; keep the first
            if !islink(link) && !isfile(link)
                symlink(file, link)
            end
        end
    end
end

"""
    archived_output_exists(workflow, scan_start::DateTime) -> Bool

True if **any** archive step already has an output product for the scan at
`scan_start` on `date`. Gridded products embed the scan time as
`..._<YYYYMMDD_hhmmss>...` (see `grid_output_name`), so a file in an archive
step's dir whose name contains that timestamp marks that scan as archived. The
step directory is resolved from `scan_start`, so an hour- or minute-resolution
`base_archive_dir` is searched at the unit the scan belongs to.

"Any" rather than "all" because a single scan only produces a subset of the
configured archive products (a PPI scan yields ppi/composite/volume/latlon but
no rhi; an RHI scan yields only rhi), so requiring every archive step would
almost never match. Archiving is per-chunk and atomic-ish — all of a completed
chunk's products move together at the end of `process_volume` — so the presence
of any product for a scan reliably means that scan's chunk finished. (The only
gap is a crash *during* the archive move itself, a narrow window; force-reprocess
a suspect date if needed.) Returns false if no archive step has matching output.
"""
function archived_output_exists(workflow::SparrowWorkflow, scan_start::DateTime)
    stamp = Dates.format(scan_start, "YYYYmmdd_HHMMSS")
    for (step_name, step_type, input_name, archive) in workflow["steps"]
        archive || continue
        step_dir = archive_step_dir(workflow, step_name, scan_start)
        isdir(step_dir) || continue
        any(f -> occursin(stamp, f), readdir(step_dir)) && return true
    end
    return false
end

"""
    _parse_filename_time(filename) → DateTime or nothing

Extract a datetime from common meteorological data filename patterns:
- NEXRAD: `KEVX20181010_142033_V06` → 2018-10-10T14:20:33
- MRMS:   `MRMS_..._20201014-210000.grib2.gz` → 2020-10-14T21:00:00
- CfRadial: `cfrad.20181010_142033...` → 2018-10-10T14:20:33
- Generic: any `YYYYMMDD_hhmmss` or `YYYYMMDD-hhmmss` pattern in the filename
"""
function _parse_filename_time(filename::String)
    # Try NEXRAD pattern: 4-letter station + YYYYMMDD_hhmmss
    m = match(r"[A-Z]{4}(\d{8})_(\d{6})", filename)
    if m !== nothing
        return DateTime(m.captures[1] * m.captures[2], dateformat"YYYYmmddHHMMSS")
    end
    # Try MRMS/generic pattern: YYYYMMDD-hhmmss
    m = match(r"(\d{8})-(\d{6})", filename)
    if m !== nothing
        return DateTime(m.captures[1] * m.captures[2], dateformat"YYYYmmddHHMMSS")
    end
    # Try CfRadial/generic pattern: YYYYMMDD_hhmmss
    m = match(r"(\d{8})_(\d{6})", filename)
    if m !== nothing
        return DateTime(m.captures[1] * m.captures[2], dateformat"YYYYmmddHHMMSS")
    end
    return nothing
end

"""
    _filter_files_by_time(files, start_time, stop_time) → Vector{String}

Filter a list of filenames to those whose embedded timestamp falls within
[start_time, stop_time). Files without a parseable timestamp are included
(to avoid silently dropping data with unexpected naming).
"""
function _filter_files_by_time(files::Vector{String}, start_time::DateTime, stop_time::DateTime)
    filtered = String[]
    for f in files
        t = _parse_filename_time(f)
        if t === nothing
            # Can't parse time — include to be safe
            push!(filtered, f)
        elseif t >= start_time && t < stop_time
            push!(filtered, f)
        end
    end
    return filtered
end

function clean_links(files)
   for file in files
       rm(file)
   end
end

function archive_files(files, archive_dir, force)
    for file in files
        newfile = joinpath(archive_dir, basename(file))
        msg_debug("Archiving $file -> $newfile")
        if force
            mv(file, newfile, force=true)
        elseif isfile(newfile)
            # Product already archived and we're not forcing: skip this one and
            # leave the existing copy in place (the un-moved temp file is removed
            # with the working dir). Continue archiving the rest rather than
            # aborting the whole step. Use '--force_reprocess' to overwrite, or
            # `reconcile_markers = true` to skip already-finished volumes entirely.
            msg_warning("Archived product already exists, skipping: $newfile " *
                        "(use '--force_reprocess' to overwrite)")
        else
            try
                mv(file, newfile)
            catch e
                msg_warning("Error archiving $file: $(safe_exception_string(e))")
            end
        end
    end
    return true
end

"""
    remove_working_dir(temp_dir)

Remove a disposable working directory. On networked/parallel filesystems
(Lustre/NFS) a recursive delete can transiently fail with `ENOTEMPTY` while
async unlinks settle, so retry a few times. A persistent failure is logged but
never aborts the run — the directory is scratch.
"""
function remove_working_dir(temp_dir)
    for attempt in 1:3
        try
            rm(temp_dir; recursive=true, force=true)
            return
        catch e
            if attempt < 3
                msg_debug("Cleanup of $temp_dir failed (attempt $attempt), retrying: " *
                          safe_exception_string(e))
                sleep(0.5)
            else
                msg_warning("Could not fully remove working dir $temp_dir: " *
                            safe_exception_string(e))
            end
        end
    end
end

function find_SeaPol_sigmet_data(date, time)

    file_expr = "SEA" * date * "_" * time
    sigmet_original = sigmet_base * "/" * date
    sigmet_file = filter(contains(file_expr),readdir(sigmet_original))
    if length(sigmet_file) > 0
        return sigmet_file[1]
    end
end

function find_SeaPol_sigmet_data(date)

    file_expr = "SEA" * date
    sigmet_original = sigmet_base * "/" * date
    sigmet_files = filter(contains(file_expr),readdir(sigmet_original))
    if length(sigmet_files) > 0
        file = sigmet_files[end]
        return file
    end
end

"""
    MSG_ERROR

Message severity level 0: Fatal errors that halt program execution.
"""
const MSG_ERROR = 0

"""
    MSG_WARNING

Message severity level 1: Warnings for non-fatal issues.
"""
const MSG_WARNING = 1

"""
    MSG_INFO

Message severity level 2: Informational messages (default level).
"""
const MSG_INFO = 2

"""
    MSG_DEBUG

Message severity level 3: Detailed debugging information.
"""
const MSG_DEBUG = 3

"""
    MSG_TRACE

Message severity level 4: Very verbose trace information.
"""
const MSG_TRACE = 4

# Global message level (can be set by user)
const DEFAULT_MSG_LEVEL = MSG_INFO
MSG_LEVEL = Ref(DEFAULT_MSG_LEVEL)

"""
    set_message_level(level::Int)

Set the global message verbosity level.

# Arguments
- `level`: Message level (0-4)

# Message Levels
- `0` (`MSG_ERROR`): Only errors
- `1` (`MSG_WARNING`): Errors and warnings
- `2` (`MSG_INFO`): Errors, warnings, and informational (default)
- `3` (`MSG_DEBUG`): Include debug messages
- `4` (`MSG_TRACE`): Include trace messages (very verbose)

# Example
```julia
set_message_level(MSG_DEBUG)  # Show debug messages
set_message_level(3)          # Same as above
```
"""
set_message_level(level::Int) = (MSG_LEVEL[] = level)

"""
    message(msg::String, level::Int=MSG_INFO; flush_output::Bool=true)

Output a message with the specified severity level.

Messages are only displayed if their severity is at or below the current message
level (set via [`set_message_level`](@ref)).

# Arguments
- `msg`: Message text to display
- `level`: Message severity level (0-4, default: MSG_INFO)
- `flush_output`: Whether to flush stdout/stderr after printing (default: true)

# Description
Messages at MSG_ERROR level will throw an error after printing.

# Example
```julia
message("Processing started", MSG_INFO)
message("Debug value: \$(x)", MSG_DEBUG)
```

# See Also
- [`msg_error`](@ref), [`msg_warning`](@ref), [`msg_info`](@ref), [`msg_debug`](@ref), [`msg_trace`](@ref)
"""
function message(msg::String, level::Int=MSG_INFO; flush_output::Bool=true)
    if level <= MSG_LEVEL[]
        prefix = if level == MSG_ERROR
            "⚠️ ERROR"
        elseif level == MSG_WARNING
            "WARNING"
        elseif level == MSG_INFO
            "𓅪"
        elseif level == MSG_DEBUG
            "DEBUG"
        else
            "TRACE"
        end

        timestamp = Dates.format(now(UTC), "yyyy-mm-dd HH:MM:SS")
        println("[$timestamp] $prefix : $msg")

        if flush_output
            flush(stdout)
            flush(stderr)
        end
    end

    # Halt on fatal error
    if level == MSG_ERROR
        error(msg)
    end
end

"""
    msg_error(msg::String)

Output an error message and halt program execution.

Equivalent to `message(msg, MSG_ERROR)`.
"""
msg_error(msg::String) = message(msg, MSG_ERROR)

"""
    msg_warning(msg::String)

Output a warning message.

Equivalent to `message(msg, MSG_WARNING)`.
"""
msg_warning(msg::String) = message(msg, MSG_WARNING)

"""
    msg_info(msg::String)

Output an informational message.

Equivalent to `message(msg, MSG_INFO)`.
"""
msg_info(msg::String) = message(msg, MSG_INFO)

"""
    msg_debug(msg::String)

Output a debug message (only shown when message level ≥ 3).

Equivalent to `message(msg, MSG_DEBUG)`.
"""
msg_debug(msg::String) = message(msg, MSG_DEBUG)

"""
    msg_trace(msg::String)

Output a trace message (only shown when message level = 4).

Equivalent to `message(msg, MSG_TRACE)`.
"""
msg_trace(msg::String) = message(msg, MSG_TRACE)
