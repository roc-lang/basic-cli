import Duration
import Host
import IOErr
import Resource
import Path

## The line limit a new connection holds: 1 MiB.
default_line_limit : U64
default_line_limit = 1_048_576

## The accept wait as the host takes it, in nanoseconds.
accept_wait : [NoTimeout, After(Duration)] -> [NoTimeout, After(U64)]
accept_wait = |accept_timeout|
	match accept_timeout {
		NoTimeout => NoTimeout
		After(duration) => After(duration.to_nanos())
	}

## Exchange bytes and lines over native pathname `AF_UNIX` stream sockets.
##
## Supported on Linux, macOS, and Windows 10 version 1803 (build 17134) or
## newer. Buffering, timeouts, and record limits match [Tcp]. Every OS or socket
## failure is `UnixSocketErr(IOErr)`; a caught pending signal returns bare
## `Interrupted` from waits. `Duration.zero` expires immediately with
## `UnixSocketErr(TimedOut)`.
##
## Unix path bytes are preserved; the native filesystem decides which names it
## accepts. Windows paths must be valid UTF-8. Native pathname length limits
## apply, and empty, abstract, or NUL-containing addresses are rejected. Socket
## pathnames are never removed implicitly when closing or releasing a listener.
##
## See the [host runtime behavior](https://github.com/roc-lang/basic-cli#host-runtime-behavior)
## for additional runtime details.
##
## ```roc
## listener = UnixSocket.listen!("/tmp/app.sock")?
## conn = listener.accept!({ accept_timeout: NoTimeout, io_timeout: Duration.seconds(30) })?
## line = conn.read_line!()?
## conn.write_utf8!("echo: ${line}\n")?
## ```
UnixSocket :: [].{

	# A tag union that crosses the host boundary is closed by design, so every
	# function below rebuilds the error it forwards from the host. That gives
	# callers an open union, which `?` can combine with other error types
	# however the function is called.

	## A listening socket.
	##
	## The socket closes when the last reference to the listener is released, or
	## earlier via [`close!`](#UnixSocket.Listener.close!). Copies of a listener
	## share one socket, so closing one closes them all.
	Listener :: { host : Resource.UnixSocketListener }.{

		## Render an opaque representation of the listener for inspection.
		to_inspect : Listener -> Str
		to_inspect = |_| "UnixSocket.Listener(<opaque>)"

		## Wait for a client to connect.
		##
		## `accept_timeout` bounds this call only: `NoTimeout` waits
		## indefinitely, and `After(duration)` gives up with
		## `Err(UnixSocketErr(TimedOut))`, after which the listener can accept again.
		## `After(Duration.zero)` expires immediately even if a client is queued.
		## `io_timeout` is the timeout the new [Connection] holds for its reads
		## and writes; a connection never inherits the accept wait.
		##
		## Returns `Closed` after [`close!`](#UnixSocket.Listener.close!).
		##
		## ```roc
		## match listener.accept!({ accept_timeout: After(Duration.seconds(1)), io_timeout: Duration.seconds(30) }) {
		##     Ok(conn) => serve!(conn)?
		##     Err(UnixSocketErr(TimedOut)) => {}
		##     Err(Closed) => { return Ok({}) }
		##     Err(UnixSocketErr(err)) => { return Err(UnixSocketErr(err)) }
		## }
		## ```
		accept! : Listener, { accept_timeout : [NoTimeout, After(Duration)], io_timeout : Duration } => Try(Connection, [Closed, Interrupted, UnixSocketErr(IOErr)])
		accept! = |listener, options|
			match Host.unix_socket_accept!(listener.host, accept_wait(options.accept_timeout)) {
				Ok(host) => Ok(Connection.{ host, timeout: options.io_timeout, line_limit: default_line_limit })
				Err(Closed) => Err(Closed)
				Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
				Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
			}

		## Stop listening. Closing again succeeds; the pathname remains.
		## Connections already accepted stay open.
		close! : Listener => Try({}, [UnixSocketErr(IOErr)])
		close! = |listener|
			Host.unix_socket_listener_close!(listener.host)
				.map_err(|UnixSocketErr(err)| UnixSocketErr(err))
	}

	## Bind a native pathname and listen for connections.
	##
	## Fails if the pathname already exists; existing files and sockets are never
	## removed implicitly. After closing the listener, call `path.delete!()`
	## explicitly before binding the same path again.
	listen! : Path.Path => Try(Listener, [Interrupted, UnixSocketErr(IOErr)])
	listen! = |path|
		match Host.unix_socket_listen!(Path.to_raw(path)) {
			Ok(handle) => Ok(Listener.{ host: handle })
			Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
			Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
		}

	## A buffered stream connection holding the I/O timeout and line limit used by
	## its reads and writes.
	##
	## The connection closes when the last reference to it is released. Copies of
	## a connection share one socket and one buffer, so every read (lines,
	## delimited bytes, or binary data) continues where the previous one stopped.
	## [Connection.with_timeout] and [Connection.with_line_limit] change the
	## settings on the copy they return, not on the shared socket.
	##
	## Every read ends the same way: once the peer closes its side and all data
	## has been returned, the next read returns `Err(EndOfInput)`. An empty `Ok`
	## is real data, such as an empty line.
	##
	## A read that times out or is interrupted consumes nothing: bytes that have
	## arrived stay buffered for the next read, so a caller can read again. A
	## write that times out or is interrupted may have sent any prefix of its
	## bytes; drop the connection unless the protocol can resynchronize.
	Connection :: { host : Resource.UnixSocketConnection, timeout : Duration, line_limit : U64 }.{

		## Render an opaque representation of the connection for inspection.
		to_inspect : Connection -> Str
		to_inspect = |_| "UnixSocket.Connection(<opaque>)"

		## The same connection with another I/O timeout. Each read or write
		## through the result is bounded as a whole by `timeout`.
		##
		## ```roc
		## # Poll: is a line already here?
		## match conn.with_timeout(Duration.millis(10)).read_line!() {
		##     Ok(line) => handle!(line)?
		##     Err(UnixSocketErr(TimedOut)) => {}
		##     Err(err) => { return Err(err) }
		## }
		## ```
		with_timeout : Connection, Duration -> Connection
		with_timeout = |conn, timeout| Connection.{ host: conn.host, timeout, line_limit: conn.line_limit }

		## The same connection with another limit, in bytes, on one record read by
		## [`read_until!`](#UnixSocket.Connection.read_until!),
		## [`read_line!`](#UnixSocket.Connection.read_line!), or [Connection.lines].
		## The delimiter or line terminator counts toward the limit. The default is
		## 1,048,576 (1 MiB).
		with_line_limit : Connection, U64 -> Connection
		with_line_limit = |conn, max_bytes| Connection.{ host: conn.host, timeout: conn.timeout, line_limit: max_bytes }

		## Read at most `max_bytes` bytes, returning as soon as any have arrived.
		## Short reads are valid. Asking for zero bytes performs no socket I/O and
		## returns `Ok([])` when the timeout is non-zero; otherwise the result is
		## never empty, and a closed peer returns `Err(EndOfInput)`.
		read_up_to! : Connection, U64 => Try(List(U8), [EndOfInput, Interrupted, UnixSocketErr(IOErr)])
		read_up_to! = |conn, max_bytes|
			match Host.unix_socket_read_up_to!(conn.host, max_bytes, conn.timeout.to_nanos()) {
				Ok(bytes) => Ok(bytes)
				Err(EndOfInput) => Err(EndOfInput)
				Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
				Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
			}

		## Read exactly `count` bytes. Asking for zero bytes performs no socket I/O
		## and returns `Ok([])` when the timeout is non-zero.
		##
		## If the peer closes before `count` bytes arrive, returns
		## `Err(UnexpectedEndOfInput)`. Bytes that did arrive are not consumed:
		## [`read_up_to!`](#UnixSocket.Connection.read_up_to!) returns them.
		read_exactly! : Connection, U64 => Try(List(U8), [UnexpectedEndOfInput, Interrupted, UnixSocketErr(IOErr)])
		read_exactly! = |conn, count|
			match Host.unix_socket_read_exactly!(conn.host, count, conn.timeout.to_nanos()) {
				Ok(bytes) => Ok(bytes)
				Err(UnexpectedEndOfInput) => Err(UnexpectedEndOfInput)
				Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
				Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
			}

		## Read bytes through and including the next `delimiter`.
		##
		## If the peer closes first, the bytes before the end are returned
		## without a delimiter, and the read after that is `Err(EndOfInput)`.
		## So the result is never empty, and its last byte shows whether the
		## delimiter arrived.
		##
		## A record longer than the connection's line limit is
		## `Err(ReadLimitExceeded(limit))`. The rest of that record, through
		## its delimiter, is then discarded before the next read returns, as
		## part of that read and within its timeout.
		##
		## ```roc
		## field = conn.read_until!('|')?
		## ```
		read_until! : Connection, U8 => Try(List(U8), [EndOfInput, Interrupted, ReadLimitExceeded(U64), UnixSocketErr(IOErr)])
		read_until! = |conn, delimiter|
			match Host.unix_socket_read_until!(conn.host, delimiter, conn.line_limit, conn.timeout.to_nanos()) {
				Ok(bytes) => Ok(bytes)
				Err(EndOfInput) => Err(EndOfInput)
				Err(ReadLimitExceeded(limit)) => Err(ReadLimitExceeded(limit))
				Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
				Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
			}

		## Read a line of text.
		##
		## A line ends at `\n`. The terminator is not returned, and one `\r`
		## before it is removed. If the peer closes without a final `\n` the
		## last line is still returned; after that the result is
		## `Err(EndOfInput)`. An empty line is `Ok("")`.
		##
		## A line longer than the connection's line limit is
		## `Err(ReadLimitExceeded(limit))`, and a line that is not valid UTF-8
		## is `BadUtf8`. Either way that line is skipped and the next call
		## reads the line after it. For the bytes of a line, use
		## `conn.read_until!('\n')`.
		read_line! : Connection => Try(Str, [EndOfInput, ReadLimitExceeded(U64), BadUtf8({ problem : Str.Utf8Problem, index : U64 }), Interrupted, UnixSocketErr(IOErr)])
		read_line! = |conn|
			match Host.unix_socket_read_line!(conn.host, conn.line_limit, conn.timeout.to_nanos()) {
				Ok(bytes) => Str.from_utf8(bytes)
				Err(EndOfInput) => Err(EndOfInput)
				Err(ReadLimitExceeded(limit)) => Err(ReadLimitExceeded(limit))
				Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
				Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
			}

		## Write all of `bytes`. They are sent at once, not buffered.
		write_bytes! : Connection, List(U8) => Try({}, [Interrupted, UnixSocketErr(IOErr)])
		write_bytes! = |conn, bytes|
			match Host.unix_socket_write!(conn.host, bytes, conn.timeout.to_nanos()) {
				Ok({}) => Ok({})
				Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
				Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
			}

		## Write a string as UTF-8. It is sent at once, not buffered.
		write_utf8! : Connection, Str => Try({}, [Interrupted, UnixSocketErr(IOErr)])
		write_utf8! = |conn, str|
			write_bytes!(conn, Str.to_utf8(str))

		## Lazily read this connection as non-empty chunks of at most 64 KiB, each
		## returned as soon as it arrives. Chunk boundaries do not correspond to
		## the peer's writes, records, or text encoding boundaries. For a chosen
		## size, call [`read_up_to!`](#UnixSocket.Connection.read_up_to!) in a loop.
		##
		## Building the stream reads nothing; each item is one read with the
		## connection's timeout. The stream ends when the peer closes. A
		## `UnixSocketErr` item (including `UnixSocketErr(TimedOut)`) or
		## `Interrupted` is the last item; the connection stays usable and a new
		## stream can be started (after acknowledging any pending signal with
		## `Signal.poll!()`).
		##
		## ```roc
		## for! item in conn.chunks() {
		##     bytes = item?
		##     $total = $total + bytes.len()
		## }
		## ```
		##
		## The stream holds no data of its own, so it can be mixed with the
		## other reads and with writes. It keeps the connection open until it
		## has finished or is released.
		chunks : Connection -> Stream(Try(List(U8), [Interrupted, UnixSocketErr(IOErr)]))
		chunks = |conn|
			# Keep the connection in the state, not the callback capture, so
			# Finished can release it even when the terminal continuation is
			# retained.
			Stream.custom(
				Reading(conn),
				Err(Unknown),
				|state|
					match state {
						Finished => Err(NoMore)
						Reading(current) =>
							match read_up_to!(current, 65_536) {
								Ok(bytes) => Ok((Ok(bytes), Reading(current)))
								Err(EndOfInput) => Err(NoMore)
								Err(Interrupted) => Ok((Err(Interrupted), Finished))
								Err(UnixSocketErr(err)) => Ok((Err(UnixSocketErr(err)), Finished))
							}
					},
			)

		## Lazily read this connection one line at a time, as
		## [`read_line!`](#UnixSocket.Connection.read_line!) does.
		##
		## Building the stream reads nothing; each item is one read with the
		## connection's timeout and line limit. The stream ends when the peer
		## closes. `BadUtf8` and `ReadLimitExceeded` items apply to one line, and
		## the stream continues with the next. A `UnixSocketErr` item (including
		## `UnixSocketErr(TimedOut)`) or `Interrupted` is the last item; the
		## connection stays usable, so a client that tolerates idle periods can
		## call `conn.lines()` again.
		##
		## ```roc
		## for! item in conn.lines() {
		##     match item {
		##         Ok(line) => Stdout.line!(line)?
		##         Err(BadUtf8(_)) => {}
		##         Err(ReadLimitExceeded(_)) => {}
		##         Err(Interrupted) => { return Err(Interrupted) }
		##         Err(UnixSocketErr(err)) => { return Err(UnixSocketErr(err)) }
		##     }
		## }
		## ```
		##
		## The stream holds no data of its own, so it can be mixed with the
		## other reads and with writes, and leaving the loop early loses
		## nothing. It keeps the connection open until it has finished or is
		## released.
		lines : Connection -> Stream(Try(Str, [ReadLimitExceeded(U64), BadUtf8({ problem : Str.Utf8Problem, index : U64 }), Interrupted, UnixSocketErr(IOErr)]))
		lines = |conn|
			# Keep the connection in the state, not the callback capture, so
			# Finished can release it even when the terminal continuation is
			# retained.
			Stream.custom(
				Reading(conn),
				Err(Unknown),
				|state|
					match state {
						Finished => Err(NoMore)
						Reading(current) =>
							match read_line!(current) {
								Ok(text) => Ok((Ok(text), Reading(current)))
								Err(EndOfInput) => Err(NoMore)
								Err(BadUtf8(problem)) => Ok((Err(BadUtf8(problem)), Reading(current)))
								Err(ReadLimitExceeded(limit)) => Ok((Err(ReadLimitExceeded(limit)), Reading(current)))
								Err(Interrupted) => Ok((Err(Interrupted), Finished))
								Err(UnixSocketErr(err)) => Ok((Err(UnixSocketErr(err)), Finished))
							}
					},
			)
	}

	## Connect to a native pathname stream socket.
	##
	## `connect_timeout` bounds this call, including waiting if the listener's
	## backlog is full. `io_timeout` is the timeout the new [Connection] holds
	## for its reads and writes. Unix paths preserve raw bytes; Windows 10 1803+
	## requires valid UTF-8 paths. Native pathname length limits apply.
	connect! : Path.Path, { connect_timeout : Duration, io_timeout : Duration } => Try(Connection, [Interrupted, UnixSocketErr(IOErr)])
	connect! = |path, options|
		match Host.unix_socket_connect!(Path.to_raw(path), options.connect_timeout.to_nanos()) {
			Ok(handle) => Ok(Connection.{ host: handle, timeout: options.io_timeout, line_limit: default_line_limit })
			Err(UnixSocketErr(Interrupted)) => Err(Interrupted)
			Err(UnixSocketErr(err)) => Err(UnixSocketErr(err))
		}

}

expect default_line_limit == 1_048_576
expect accept_wait(NoTimeout) == NoTimeout
expect accept_wait(After(Duration.millis(250))) == After(250_000_000)
expect accept_wait(After(Duration.zero)) == After(0)
