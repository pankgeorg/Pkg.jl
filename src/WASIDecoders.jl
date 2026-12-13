struct ArchiveDecodeError <: Exception
    message::String
end

Base.showerror(io::IO, err::ArchiveDecodeError) = print(io, err.message)

struct GzipStream
    next_in::Ptr{UInt8}
    avail_in::Cuint
    total_in::Culong
    next_out::Ptr{UInt8}
    avail_out::Cuint
    total_out::Culong
    msg::Ptr{Cchar}
    state::Ptr{Cvoid}
    zalloc::Ptr{Cvoid}
    zfree::Ptr{Cvoid}
    opaque::Ptr{Cvoid}
    data_type::Cint
    adler::Culong
    reserved::Culong
end

struct ZstdInput
    src::Ptr{Cvoid}
    size::Csize_t
    pos::Csize_t
end

struct ZstdOutput
    dst::Ptr{Cvoid}
    size::Csize_t
    pos::Csize_t
end

struct ZstdStream
    ctx::Ptr{Cvoid}
    input::Ref{ZstdInput}
    output::Ref{ZstdOutput}
end

function open_gzip(f)
    stream = Ref(GzipStream(C_NULL, 0, 0, C_NULL, 0, 0, C_NULL, C_NULL,
        C_NULL, C_NULL, C_NULL, 0, 0, 0))
    version = ccall((:zlibVersion, "libz"), Ptr{Cchar}, ())
    status = ccall((:inflateInit2_, "libz"), Cint,
        (Ref{GzipStream}, Cint, Ptr{Cchar}, Cint), stream, 15 + 16, version, sizeof(GzipStream))
    status == 0 || throw(ArchiveDecodeError("could not initialize gzip decompression (zlib status $status)"))
    try
        return f(stream)
    finally
        ccall((:inflateEnd, "libz"), Cint, (Ref{GzipStream},), stream)
    end
end

function open_zstd(f)
    input, output = Ref{ZstdInput}(), Ref{ZstdOutput}()
    ctx = ccall((:ZSTD_createDCtx, "libzstd"), Ptr{Cvoid}, ())
    ctx == C_NULL && throw(ArchiveDecodeError("could not initialize Zstandard decompression"))
    try
        return f(ZstdStream(ctx, input, output))
    finally
        ccall((:ZSTD_freeDCtx, "libzstd"), Csize_t, (Ptr{Cvoid},), ctx)
    end
end

function decode!(stream::Ref{GzipStream}, src, in_size, dst, out_size, new_frame)
    if new_frame
        status = ccall((:inflateReset, "libz"), Cint, (Ref{GzipStream},), stream)
        status == 0 || throw(ArchiveDecodeError("could not reset gzip decompression (zlib status $status)"))
    end
    s = stream[]
    stream[] = GzipStream(src, in_size, s.total_in, dst, out_size, s.total_out, s.msg,
        s.state, s.zalloc, s.zfree, s.opaque, s.data_type, s.adler, s.reserved)
    status = ccall((:inflate, "libz"), Cint, (Ref{GzipStream}, Cint), stream, 0)
    # Z_BUF_ERROR means no progress. The reader checks whether more input is available.
    status in (0, 1, -5) || throw(ArchiveDecodeError("invalid gzip stream (zlib status $status)"))
    return in_size - Int(stream[].avail_in), out_size - Int(stream[].avail_out), status == 1
end

function decode!(stream::ZstdStream, src, in_size, dst, out_size, new_frame)
    stream.input[] = ZstdInput(src, in_size, 0)
    stream.output[] = ZstdOutput(dst, out_size, 0)
    status = ccall((:ZSTD_decompressStream, "libzstd"), Csize_t,
        (Ptr{Cvoid}, Ref{ZstdOutput}, Ref{ZstdInput}), stream.ctx, stream.output, stream.input)
    if ccall((:ZSTD_isError, "libzstd"), Cuint, (Csize_t,), status) != 0
        message = unsafe_string(ccall((:ZSTD_getErrorName, "libzstd"), Ptr{Cchar}, (Csize_t,), status))
        throw(ArchiveDecodeError("invalid Zstandard stream ($message)"))
    end
    return Int(stream.input[].pos), Int(stream.output[].pos), status == 0
end

mutable struct ArchiveReader{D} <: IO
    source::IOStream
    decoder::D
    input::Vector{UInt8}
    output::Vector{UInt8}
    in_pos::Int
    in_end::Int
    out_pos::Int
    out_end::Int
    frame_done::Bool
end

function ArchiveReader(source::IOStream, decoder)
    return ArchiveReader(source, decoder, Vector{UInt8}(undef, 64 * 1024),
        Vector{UInt8}(undef, 128 * 1024), 0, 0, 0, 0, false)
end

function Base.eof(io::ArchiveReader)
    while io.out_pos == io.out_end
        if io.in_pos == io.in_end
            io.in_end = readbytes!(io.source, io.input)
            io.in_pos = 0
            io.in_end == 0 && io.frame_done && return true
        end
        input, output = io.input, io.output
        in_size = io.in_end - io.in_pos
        consumed, produced, done = GC.@preserve input output decode!(io.decoder,
            pointer(input) + io.in_pos, in_size, pointer(output), length(output), io.frame_done)
        if consumed == produced == 0 && !done
            throw(ArchiveDecodeError(in_size == 0 ? "truncated compressed archive" : "invalid compressed archive"))
        end
        io.frame_done = done
        io.in_pos += consumed
        io.out_pos = 0
        io.out_end = produced
    end
    return false
end

function read_decoded!(io::ArchiveReader, dest::Ptr{UInt8}, n::Int)
    total = 0
    while total < n && !eof(io)
        count = min(n - total, io.out_end - io.out_pos)
        output = io.output
        GC.@preserve output unsafe_copyto!(dest + total, pointer(output) + io.out_pos, count)
        io.out_pos += count
        total += count
    end
    return total
end

function Base.unsafe_read(io::ArchiveReader, dest::Ptr{UInt8}, n::UInt)
    read_decoded!(io, dest, Int(n)) == n || throw(EOFError())
    return nothing
end

function Base.readbytes!(io::ArchiveReader, dest::Vector{UInt8}, n = length(dest))
    if n > length(dest)
        return invoke(readbytes!, Tuple{IO, AbstractArray{UInt8}, Any}, io, dest, n)
    end
    return GC.@preserve dest read_decoded!(io, pointer(dest), Int(n))
end

function Base.read(io::ArchiveReader, ::Type{UInt8})
    eof(io) && throw(EOFError())
    io.out_pos += 1
    return io.output[io.out_pos]
end

function Base.skip(io::ArchiveReader, n::Integer)
    n < 0 && throw(ArgumentError("cannot skip backwards in a compressed archive"))
    while n > 0 && !eof(io)
        count = min(n, io.out_end - io.out_pos)
        io.out_pos += count
        n -= count
    end
    n == 0 || throw(EOFError())
    return io
end

function open_decoded(f, path, open_decoder)
    return open(path) do source
        open_decoder() do decoder
            io = ArchiveReader(source, decoder)
            result = f(io)
            # Tar can stop at its end marker before the decoder checks the final frame.
            while !eof(io)
                io.out_pos = io.out_end
            end
            return result
        end
    end
end
