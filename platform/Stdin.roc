import Duration
import IOErr
import Host

## Read lines, chunks, or all remaining bytes from standard input.
##
## [`line!`](#Stdin.line!) and [`bytes!`](#Stdin.bytes!) report the end of input
## as `Err(EndOfInput)`, so an empty `Ok` from [`line!`](#Stdin.line!) is a real
## empty line. [`read_to_end!`](#Stdin.read_to_end!) returns `Ok([])` once no
## bytes remain. All reads share one buffer and can be mixed freely: reading a
## few lines and then calling [`read_to_end!`](#Stdin.read_to_end!) loses
## nothing.
##
## Interrupted reads (`Err(Interrupted)`) keep any bytes already buffered for
## later reads. A terminal may discard an unsubmitted input line on Ctrl+C
## before delivering any bytes.
Stdin :: [].{

	## Read one line of UTF-8 text from standard input.
	##
	## A line ends at `\n`. The terminator is stripped along with one `\r`
	## immediately before it. Input that ends without `\n` still yields its last
	## line; the next call returns `Err(EndOfInput)`. An empty line is `Ok("")`.
	## Lines have no length limit.
	##
	## A line containing invalid UTF-8 is consumed and reported as `BadUtf8`;
	## the next call reads the line after it.
	##
	## Blocks until standard input receives a newline or reaches EOF, so print a
	## prompt first when reading interactively from a terminal.
	line! : () => Try(Str, [EndOfInput, Interrupted, BadUtf8({ problem : Str.Utf8Problem, index : U64 }), StdinErr(IOErr)])
	line! = ||
		match Host.stdin_line!() {
			Ok(bytes) => Str.from_utf8(bytes)
			Err(EndOfInput) => Err(EndOfInput)
			Err(Interrupted) => Err(Interrupted)
			Err(StdinErr(err)) => Err(StdinErr(err))
		}

	## Read bytes from standard input.
	##
	## Returns between 1 and 16,384 bytes, or `Err(EndOfInput)` once input has
	## ended. Use [chunks] to process all input incrementally, or
	## [`read_to_end!`](#Stdin.read_to_end!) to collect it all at once.
	##
	## Often paired with [`Tty.enable_raw_mode!`](../Tty/#Tty.enable_raw_mode!)
	## to read keystrokes immediately instead of waiting for Enter.
	bytes! : () => Try(List(U8), [EndOfInput, Interrupted, StdinErr(IOErr)])
	bytes! = || widen_stdin_end_err(Host.stdin_bytes!())

	## Read one line like [`line!`](#Stdin.line!), waiting up to `wait` for it:
	## `Ready(line)`, or `NotReady` if no whole line arrived in time. Nothing is
	## lost then: the part that has arrived stays buffered for later reads.
	##
	## Use this to do other work while waiting for a line. `Duration.zero`
	## returns only a line that has already arrived.
	##
	## ```roc
	## match Stdin.line_within!(Duration.millis(100)) {
	##     Ok(Ready(line)) => handle!(line)?
	##     Ok(NotReady) => show_progress!()?
	##     Err(EndOfInput) => break
	##     Err(err) => { return Err(err) }
	## }
	## ```
	##
	## In a Windows console, starting a command that inherits standard input, or
	## changing raw mode, discards a line that is only partly typed.
	line_within! : Duration => Try([Ready(Str), NotReady], [EndOfInput, Interrupted, BadUtf8({ problem : Str.Utf8Problem, index : U64 }), StdinErr(IOErr)])
	line_within! = |wait|
		match Host.stdin_read_within!(Line, wait.to_nanos()) {
			Ok(bytes) => {
				line = Str.from_utf8(bytes)?
				Ok(Ready(line))
			}
			Err(NotReady) => Ok(NotReady)
			Err(EndOfInput) => Err(EndOfInput)
			Err(Interrupted) => Err(Interrupted)
			Err(StdinErr(err)) => Err(StdinErr(err))
		}

	## Read bytes like [`bytes!`](#Stdin.bytes!), waiting up to `wait` for them:
	## `Ready(bytes)` with 1 to 16,384 bytes, or `NotReady` if none arrived in
	## time.
	##
	## With [`Tty.enable_raw_mode!`](../Tty/#Tty.enable_raw_mode!), this reads
	## keystrokes in an app that also has to redraw or wait for something else.
	## `Duration.zero` returns only bytes that have already arrived.
	bytes_within! : Duration => Try([Ready(List(U8)), NotReady], [EndOfInput, Interrupted, StdinErr(IOErr)])
	bytes_within! = |wait|
		match Host.stdin_read_within!(Chunk, wait.to_nanos()) {
			Ok(bytes) => Ok(Ready(bytes))
			Err(NotReady) => Ok(NotReady)
			Err(EndOfInput) => Err(EndOfInput)
			Err(Interrupted) => Err(Interrupted)
			Err(StdinErr(err)) => Err(StdinErr(err))
		}

	## Read all remaining bytes from standard input until EOF.
	##
	## Returns `Ok([])` if standard input is already at EOF. If interrupted
	## (`Err(Interrupted)`), bytes read so far remain buffered for later reads.
	read_to_end! : () => Try(List(U8), [Interrupted, StdinErr(IOErr)])
	read_to_end! = || widen_stdin_err(Host.stdin_read_to_end!())

	## Lazily read standard input one line at a time, using [`line!`](#Stdin.line!).
	##
	## Building the stream reads nothing. The stream ends at EOF. A `BadUtf8`
	## item applies to one line and the stream continues with the next;
	## `Interrupted` and `StdinErr` end the stream.
	##
	## Each item performs one read and the stream holds no buffer of its own, so
	## leaving the loop early loses nothing: the next read, including a second
	## `Stdin.lines()`, starts at the following line.
	##
	## ```roc
	## for! item in Stdin.lines() {
	##     match item {
	##         Ok(line) => Stdout.line!(line)?
	##         Err(BadUtf8(_)) => {}
	##         Err(Interrupted) => { return Err(Interrupted) }
	##         Err(StdinErr(err)) => { return Err(StdinErr(err)) }
	##     }
	## }
	## ```
	lines : () -> Stream(Try(Str, [Interrupted, BadUtf8({ problem : Str.Utf8Problem, index : U64 }), StdinErr(IOErr)]))
	lines = ||
		Stream.custom(
			Reading,
			Err(Unknown),
			|state|
				match state {
					Finished => Err(NoMore)
					Reading =>
						match line!() {
							Ok(text) => Ok((Ok(text), Reading))
							Err(EndOfInput) => Err(NoMore)
							Err(BadUtf8(problem)) => Ok((Err(BadUtf8(problem)), Reading))
							Err(Interrupted) => Ok((Err(Interrupted), Finished))
							Err(StdinErr(err)) => Ok((Err(StdinErr(err)), Finished))
						}
				},
		)

	## Lazily read standard input as non-empty byte chunks of at most 16,384
	## bytes, using [`bytes!`](#Stdin.bytes!). Chunk boundaries do not align
	## with lines or UTF-8 character boundaries.
	##
	## Building the stream reads nothing. The stream ends at EOF, or after an
	## `Interrupted` or `StdinErr` item. Each item performs one read and the
	## stream holds no buffer of its own, so it can follow [`line!`](#Stdin.line!)
	## or [lines] without losing a byte.
	##
	## ```roc
	## for! item in Stdin.chunks() {
	##     Stdout.write_bytes!(item?)?
	## }
	## ```
	chunks : () -> Stream(Try(List(U8), [Interrupted, StdinErr(IOErr)]))
	chunks = ||
		Stream.custom(
			Reading,
			Err(Unknown),
			|state|
				match state {
					Finished => Err(NoMore)
					Reading =>
						match bytes!() {
							Ok(chunk) => Ok((Ok(chunk), Reading))
							Err(EndOfInput) => Err(NoMore)
							Err(Interrupted) => Ok((Err(Interrupted), Finished))
							Err(StdinErr(err)) => Ok((Err(StdinErr(err)), Finished))
						}
				},
		)
}

# A tag union that crosses the host boundary is closed by design, so each
# public function rebuilds the error it forwards. That gives callers an open
# union, which `?` can combine with other error types however the function is
# called: directly, as a method, or through a function value.
widen_stdin_end_err : Try(v, [EndOfInput, Interrupted, StdinErr(IOErr)]) -> Try(v, [EndOfInput, Interrupted, StdinErr(IOErr)])
widen_stdin_end_err = |result|
	match result {
		Ok(value) => Ok(value)
		Err(EndOfInput) => Err(EndOfInput)
		Err(Interrupted) => Err(Interrupted)
		Err(StdinErr(err)) => Err(StdinErr(err))
	}

widen_stdin_err : Try(v, [Interrupted, StdinErr(IOErr)]) -> Try(v, [Interrupted, StdinErr(IOErr)])
widen_stdin_err = |result|
	match result {
		Ok(value) => Ok(value)
		Err(Interrupted) => Err(Interrupted)
		Err(StdinErr(err)) => Err(StdinErr(err))
	}

# Building a stream is pure: it reads nothing and its length is not known.
expect Stream.len_if_known(Stdin.lines()) == Err(Unknown)
expect Stream.len_if_known(Stdin.chunks()) == Err(Unknown)
