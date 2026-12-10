import IOErr
import Host

## Write text or raw bytes to standard output.
##
## Writes go directly to the operating system without line buffering. Writing to
## a closed pipe returns `Err(StdoutErr(BrokenPipe))`, and a pending caught
## signal returns `Err(Interrupted)`. When the process has no standard output
## handle, writes succeed without writing anything.
Stdout :: [].{

	## Write a string to standard output followed by `\n`.
	##
	## To write without a trailing newline, use [`Stdout.write!`](#Stdout.write!).
	line! : Str => Try({}, [Interrupted, StdoutErr(IOErr)])
	line! = |message| widen_stdout_err(Host.stdout_line!(message))

	## Write a string to standard output without adding a newline.
	##
	## To write with a trailing newline, use [`Stdout.line!`](#Stdout.line!).
	write! : Str => Try({}, [Interrupted, StdoutErr(IOErr)])
	write! = |message| widen_stdout_err(Host.stdout_write!(message))

	## Write raw bytes to standard output without adding a newline.
	##
	## Redirected handles receive the bytes unchanged. On a Windows console not
	## set to UTF-8 (code page 65001), bytes are decoded as UTF-8 across calls
	## and invalid UTF-8 fails with `StdoutErr(InvalidData)`.
	write_bytes! : List(U8) => Try({}, [Interrupted, StdoutErr(IOErr)])
	write_bytes! = |bytes| widen_stdout_err(Host.stdout_write_bytes!(bytes))
}

# Rebuild the error union so app authors get an open row.
#
# An error row that crosses the host boundary is closed by design, and a
# wrapper that forwards the hosted result keeps that closed row. Every public
# function here rebuilds the union instead, so its error combines with others
# in every call form, including `out! = Stdout.line!` followed by `out!(text)?`.
# `tests/error-rows.roc` covers that form.
widen_stdout_err : Try(v, [Interrupted, StdoutErr(IOErr)]) -> Try(v, [Interrupted, StdoutErr(IOErr)])
widen_stdout_err = |result|
	match result {
		Ok(value) => Ok(value)
		Err(Interrupted) => Err(Interrupted)
		Err(StdoutErr(err)) => Err(StdoutErr(err))
	}
