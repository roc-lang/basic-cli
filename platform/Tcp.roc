import Duration
import Host
import IOErr
import Resource
import Tls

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

## Connect to TCP servers, accept TCP clients, and exchange bytes and lines.
##
## See the [host runtime behavior](https://github.com/roc-lang/basic-cli#host-runtime-behavior)
## for additional runtime details.
##
## Every network or OS failure is `TcpErr(IOErr)`, so results compare with `==`
## (for example, `result == Err(TcpErr(ConnectionRefused))`). A caught pending
## signal returns bare `Interrupted` from waits. An interrupted read keeps its
## unread bytes; a write may have sent a prefix. [`connect_tls!`](#Tcp.connect_tls!)
## adds `TlsErr(Tls.Err)` for a failed handshake and `BadPem(Str)` for unusable
## trust roots.
##
## Timeouts are [Duration] values. The wait to connect or accept bounds that one
## call; the resulting connection holds its own I/O timeout, which bounds each
## later read or write as a whole. `Duration.zero` expires immediately, and an
## expired timeout is always `TcpErr(TimedOut)`.
##
## ```roc
## conn = Tcp.connect!("example.com", 80, { connect_timeout: Duration.seconds(5), io_timeout: Duration.seconds(5) })?
## conn.write_utf8!("GET / HTTP/1.0\r\nHost: example.com\r\n\r\n")?
## status_line = conn.read_line!()?
## ```
##
## A server accepts connections from a [Listener]:
##
## ```roc
## listener = Tcp.listen!("127.0.0.1", 8085, Duration.seconds(5))?
## while True {
##     conn = listener.accept!({ accept_timeout: NoTimeout, io_timeout: Duration.seconds(30) })?
##     line = conn.read_line!()?
##     conn.write_utf8!("you said ${line}\n")?
## }
## ```
Tcp :: [].{

	# A tag union that crosses the host boundary is closed by design, so every
	# function below rebuilds the error it forwards from the host. That gives
	# callers an open union, which `?` can combine with other error types
	# however the function is called.

	## A listening socket.
	##
	## The socket closes when the last reference to the listener is released, or
	## earlier via [`close!`](#Tcp.Listener.close!). Copies of a listener share
	## one socket, so closing one closes them all.
	Listener :: { host : Resource.TcpListener }.{

		## Render an opaque representation of the listener for inspection.
		to_inspect : Listener -> Str
		to_inspect = |_| "Tcp.Listener(<opaque>)"

		## Return the port this listener is bound to. After `Tcp.listen!(host, 0, ...)`
		## this is the port the operating system chose. Returns `Closed` after
		## [`close!`](#Tcp.Listener.close!).
		local_port! : Listener => Try(U16, [Closed, TcpErr(IOErr)])
		local_port! = |listener|
			match Host.tcp_local_port!(listener.host) {
				Ok(port) => Ok(port)
				Err(Closed) => Err(Closed)
				Err(TcpErr(err)) => Err(TcpErr(err))
			}

		## Wait for a client to connect.
		##
		## `accept_timeout` bounds this call only: `NoTimeout` waits
		## indefinitely, and `After(duration)` gives up with
		## `Err(TcpErr(TimedOut))`, after which the listener can accept again.
		## `After(Duration.zero)` expires immediately even if a client is queued.
		## `io_timeout` is the timeout the new [Connection] holds for its reads
		## and writes; a connection never inherits the accept wait.
		##
		## Returns `Closed` after [`close!`](#Tcp.Listener.close!).
		##
		## ```roc
		## match listener.accept!({ accept_timeout: After(Duration.seconds(1)), io_timeout: Duration.seconds(30) }) {
		##     Ok(conn) => serve!(conn)?
		##     Err(TcpErr(TimedOut)) => {}
		##     Err(Closed) => { return Ok({}) }
		##     Err(TcpErr(err)) => { return Err(TcpErr(err)) }
		## }
		## ```
		accept! : Listener, { accept_timeout : [NoTimeout, After(Duration)], io_timeout : Duration } => Try(Connection, [Closed, Interrupted, TcpErr(IOErr)])
		accept! = |listener, options|
			match Host.tcp_accept!(listener.host, accept_wait(options.accept_timeout)) {
				Ok(host) => Ok(Connection.{ host, timeout: options.io_timeout, line_limit: default_line_limit })
				Err(Closed) => Err(Closed)
				Err(TcpErr(Interrupted)) => Err(Interrupted)
				Err(TcpErr(err)) => Err(TcpErr(err))
			}

		## Stop listening and release the port. Closing again succeeds.
		## Connections already accepted stay open.
		close! : Listener => Try({}, [TcpErr(IOErr)])
		close! = |listener|
			Host.tcp_listener_close!(listener.host)
				.map_err(|TcpErr(err)| TcpErr(err))
	}

	## Bind an address and listen for connections. Port `0` asks the operating
	## system for a free port, which [`Listener.local_port!`](#Tcp.Listener.local_port!)
	## reports. `timeout` covers hostname resolution and binding.
	##
	## On Unix, a restarted server can bind again while connections from its
	## previous listener are still in TCP `TIME_WAIT`.
	##
	## ```roc
	## listener = Tcp.listen!("127.0.0.1", 0, Duration.seconds(5))?
	## port = listener.local_port!()?
	## ```
	listen! : Str, U16, Duration => Try(Listener, [Interrupted, TcpErr(IOErr)])
	listen! = |host, port, timeout|
		match Host.tcp_listen!(host, port, timeout.to_nanos()) {
			Ok(handle) => Ok(Listener.{ host: handle })
			Err(TcpErr(Interrupted)) => Err(Interrupted)
			Err(TcpErr(err)) => Err(TcpErr(err))
		}

	## A buffered TCP connection holding the I/O timeout and line limit used by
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
	Connection :: { host : Resource.TcpConnection, timeout : Duration, line_limit : U64 }.{

		## Render an opaque representation of the connection for inspection.
		to_inspect : Connection -> Str
		to_inspect = |_| "Tcp.Connection(<opaque>)"

		## The same connection with another I/O timeout. Each read or write
		## through the result is bounded as a whole by `timeout`.
		##
		## ```roc
		## # Poll: is a line already here?
		## match conn.with_timeout(Duration.millis(10)).read_line!() {
		##     Ok(line) => handle!(line)?
		##     Err(TcpErr(TimedOut)) => {}
		##     Err(err) => { return Err(err) }
		## }
		## ```
		with_timeout : Connection, Duration -> Connection
		with_timeout = |conn, timeout| Connection.{ host: conn.host, timeout, line_limit: conn.line_limit }

		## The same connection with another limit, in bytes, on one record read by
		## [`read_until!`](#Tcp.Connection.read_until!),
		## [`read_line!`](#Tcp.Connection.read_line!), or [Connection.lines]. The
		## delimiter or line terminator counts toward the limit. The default is
		## 1,048,576 (1 MiB).
		with_line_limit : Connection, U64 -> Connection
		with_line_limit = |conn, max_bytes| Connection.{ host: conn.host, timeout: conn.timeout, line_limit: max_bytes }

		## Read at most `max_bytes` bytes, returning as soon as any have arrived.
		## Short reads are valid. Asking for zero bytes performs no network I/O and
		## returns `Ok([])` when the timeout is non-zero; otherwise the result is
		## never empty, and a closed peer returns `Err(EndOfInput)`.
		read_up_to! : Connection, U64 => Try(List(U8), [EndOfInput, Interrupted, TcpErr(IOErr)])
		read_up_to! = |conn, max_bytes|
			match Host.tcp_read_up_to!(conn.host, max_bytes, conn.timeout.to_nanos()) {
				Ok(bytes) => Ok(bytes)
				Err(EndOfInput) => Err(EndOfInput)
				Err(TcpErr(Interrupted)) => Err(Interrupted)
				Err(TcpErr(err)) => Err(TcpErr(err))
			}

		## Read exactly `count` bytes. Asking for zero bytes performs no network I/O
		## and returns `Ok([])` when the timeout is non-zero.
		##
		## If the peer closes before `count` bytes arrive, returns
		## `Err(UnexpectedEndOfInput)`. Bytes that did arrive are not consumed:
		## [`read_up_to!`](#Tcp.Connection.read_up_to!) returns them.
		read_exactly! : Connection, U64 => Try(List(U8), [UnexpectedEndOfInput, Interrupted, TcpErr(IOErr)])
		read_exactly! = |conn, count|
			match Host.tcp_read_exactly!(conn.host, count, conn.timeout.to_nanos()) {
				Ok(bytes) => Ok(bytes)
				Err(UnexpectedEndOfInput) => Err(UnexpectedEndOfInput)
				Err(TcpErr(Interrupted)) => Err(Interrupted)
				Err(TcpErr(err)) => Err(TcpErr(err))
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
		read_until! : Connection, U8 => Try(List(U8), [EndOfInput, Interrupted, ReadLimitExceeded(U64), TcpErr(IOErr)])
		read_until! = |conn, delimiter|
			match Host.tcp_read_until!(conn.host, delimiter, conn.line_limit, conn.timeout.to_nanos()) {
				Ok(bytes) => Ok(bytes)
				Err(EndOfInput) => Err(EndOfInput)
				Err(ReadLimitExceeded(limit)) => Err(ReadLimitExceeded(limit))
				Err(TcpErr(Interrupted)) => Err(Interrupted)
				Err(TcpErr(err)) => Err(TcpErr(err))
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
		read_line! : Connection => Try(Str, [EndOfInput, ReadLimitExceeded(U64), BadUtf8({ problem : Str.Utf8Problem, index : U64 }), Interrupted, TcpErr(IOErr)])
		read_line! = |conn|
			match Host.tcp_read_line!(conn.host, conn.line_limit, conn.timeout.to_nanos()) {
				Ok(bytes) => Str.from_utf8(bytes)
				Err(EndOfInput) => Err(EndOfInput)
				Err(ReadLimitExceeded(limit)) => Err(ReadLimitExceeded(limit))
				Err(TcpErr(Interrupted)) => Err(Interrupted)
				Err(TcpErr(err)) => Err(TcpErr(err))
			}

		## Write all of `bytes`. They are sent at once, not buffered.
		write_bytes! : Connection, List(U8) => Try({}, [Interrupted, TcpErr(IOErr)])
		write_bytes! = |conn, bytes|
			match Host.tcp_write!(conn.host, bytes, conn.timeout.to_nanos()) {
				Ok({}) => Ok({})
				Err(TcpErr(Interrupted)) => Err(Interrupted)
				Err(TcpErr(err)) => Err(TcpErr(err))
			}

		## Write a string as UTF-8. It is sent at once, not buffered.
		write_utf8! : Connection, Str => Try({}, [Interrupted, TcpErr(IOErr)])
		write_utf8! = |conn, str|
			write_bytes!(conn, Str.to_utf8(str))

		## Lazily read this connection as non-empty chunks of at most 64 KiB, each
		## returned as soon as it arrives. Chunk boundaries do not correspond to
		## the peer's writes, records, or text encoding boundaries. For a chosen
		## size, call [`read_up_to!`](#Tcp.Connection.read_up_to!) in a loop.
		##
		## Building the stream reads nothing; each item is one read with the
		## connection's timeout. The stream ends when the peer closes. A `TcpErr`
		## item (including `TcpErr(TimedOut)`) or `Interrupted` is the last item;
		## the connection stays usable and a new stream can be started (after
		## acknowledging any pending signal with `Signal.poll!()`).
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
		chunks : Connection -> Stream(Try(List(U8), [Interrupted, TcpErr(IOErr)]))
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
								Err(TcpErr(err)) => Ok((Err(TcpErr(err)), Finished))
							}
					},
			)

		## Lazily read this connection one line at a time, as
		## [`read_line!`](#Tcp.Connection.read_line!) does.
		##
		## Building the stream reads nothing; each item is one read with the
		## connection's timeout and line limit. The stream ends when the peer
		## closes. `BadUtf8` and `ReadLimitExceeded` items apply to one line, and
		## the stream continues with the next. A `TcpErr` item (including
		## `TcpErr(TimedOut)`) or `Interrupted` is the last item; the connection
		## stays usable, so a client that tolerates idle periods can call
		## `conn.lines()` again.
		##
		## ```roc
		## for! item in conn.lines() {
		##     match item {
		##         Ok(line) => Stdout.line!(line)?
		##         Err(BadUtf8(_)) => {}
		##         Err(ReadLimitExceeded(_)) => {}
		##         Err(Interrupted) => { return Err(Interrupted) }
		##         Err(TcpErr(err)) => { return Err(TcpErr(err)) }
		##     }
		## }
		## ```
		##
		## The stream holds no data of its own, so it can be mixed with the
		## other reads and with writes, and leaving the loop early loses
		## nothing. It keeps the connection open until it has finished or is
		## released.
		lines : Connection -> Stream(Try(Str, [ReadLimitExceeded(U64), BadUtf8({ problem : Str.Utf8Problem, index : U64 }), Interrupted, TcpErr(IOErr)]))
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
								Err(TcpErr(err)) => Ok((Err(TcpErr(err)), Finished))
							}
					},
			)
	}

	## Open a TCP connection.
	##
	## `connect_timeout` bounds this call, across hostname resolution and every
	## address the name resolves to. `io_timeout` is the timeout the new
	## [Connection] holds for its reads and writes.
	##
	## A port nobody listens on is `Err(TcpErr(ConnectionRefused))` once the
	## operating system reports it. Windows retries for about two seconds
	## first, so a shorter `connect_timeout` gives `Err(TcpErr(TimedOut))` there.
	##
	## ```roc
	## conn = Tcp.connect!("localhost", 8080, { connect_timeout: Duration.seconds(1), io_timeout: Duration.seconds(5) })?
	## ```
	##
	## Valid hostnames look like `127.0.0.1`, `::1`, `localhost`, or `roc-lang.org`.
	connect! : Str, U16, { connect_timeout : Duration, io_timeout : Duration } => Try(Connection, [Interrupted, TcpErr(IOErr)])
	connect! = |host, port, options|
		match Host.tcp_connect!(host, port, options.connect_timeout.to_nanos()) {
			Ok(handle) => Ok(Connection.{ host: handle, timeout: options.io_timeout, line_limit: default_line_limit })
			Err(TcpErr(Interrupted)) => Err(Interrupted)
			Err(TcpErr(err)) => Err(TcpErr(err))
		}

	## Options for [`connect_tls!`](#Tcp.connect_tls!): the two timeouts of
	## [`connect!`](#Tcp.connect!), plus TLS settings that default to `{}`.
	ConnectTlsOptions := { connect_timeout : Duration, io_timeout : Duration, tls : Tls.Options ?? {} }

	## Open a TLS client connection.
	##
	## The handshake verifies the server's certificate for `host`, which is also
	## sent as the server name (SNI) unless it is an IP address. An IP address is
	## verified against the certificate's IP address entries.
	##
	## `connect_timeout` bounds this call across hostname resolution, connecting,
	## and the handshake. `io_timeout` is the timeout the new [Connection] holds,
	## as for [`connect!`](#Tcp.connect!). Once connected, the connection behaves
	## like one from `connect!`: reads that time out or are interrupted consume
	## nothing, and the line limit applies.
	##
	## A failed handshake returns `TlsErr(err)`: [Tls.Err] holds `host`, a
	## matchable `reason`, and a diagnostic `detail`. Unusable `AddPem` trust
	## roots return `BadPem(message)` before any network activity. A TLS failure
	## later while reading or writing returns `TcpErr(Other(message))`. So does a
	## peer that closes without TLS `close_notify`, because data may have been
	## cut off. Releasing the connection sends `close_notify` without waiting.
	##
	## ```roc
	## conn = Tcp.connect_tls!("example.com", 443, { connect_timeout: Duration.seconds(5), io_timeout: Duration.seconds(30) })?
	## conn.write_utf8!("HEAD / HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n")?
	## status_line = conn.read_line!()?
	## ```
	connect_tls! : Str, U16, ConnectTlsOptions => Try(Connection, [Interrupted, TlsErr(Tls.Err), BadPem(Str), TcpErr(IOErr)])
	connect_tls! = |host, port, options|
		match Host.tcp_connect_tls!(host, port, options.connect_timeout.to_nanos(), options.tls.trust) {
			Ok(handle) => Ok(Connection.{ host: handle, timeout: options.io_timeout, line_limit: default_line_limit })
			Err(TcpErr(Interrupted)) => Err(Interrupted)
			Err(TcpErr(err)) => Err(TcpErr(err))
			Err(TlsErr(err)) => Err(TlsErr(err))
			Err(BadPem(message)) => Err(BadPem(message))
		}
}

expect default_line_limit == 1_048_576
expect accept_wait(NoTimeout) == NoTimeout
expect accept_wait(After(Duration.millis(250))) == After(250_000_000)
expect accept_wait(After(Duration.zero)) == After(0)
