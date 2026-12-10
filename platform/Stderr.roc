import IOErr
import Host

## Write text or raw bytes to standard error.
##
## Writes go directly to the operating system without line buffering. Writing to
## a closed pipe returns `Err(StderrErr(BrokenPipe))`, and a pending caught
## signal returns `Err(Interrupted)`. When the process has no standard error
## handle, writes succeed without writing anything.
Stderr :: [].{

	## Write a string to standard error followed by `\n`.
	##
	## To write without a trailing newline, use [`Stderr.write!`](#Stderr.write!).
	line! : Str => Try({}, [Interrupted, StderrErr(IOErr)])
	line! = |message| widen_stderr_err(Host.stderr_line!(message))

	## Write a string to standard error without adding a newline.
	##
	## To write with a trailing newline, use [`Stderr.line!`](#Stderr.line!).
	write! : Str => Try({}, [Interrupted, StderrErr(IOErr)])
	write! = |message| widen_stderr_err(Host.stderr_write!(message))

	## Write raw bytes to standard error without adding a newline.
	##
	## Redirected handles receive the bytes unchanged. On a Windows console not
	## set to UTF-8 (code page 65001), bytes are decoded as UTF-8 across calls
	## and invalid UTF-8 fails with `StderrErr(InvalidData)`.
	write_bytes! : List(U8) => Try({}, [Interrupted, StderrErr(IOErr)])
	write_bytes! = |bytes| widen_stderr_err(Host.stderr_write_bytes!(bytes))
}

# Rebuild the error union so app authors get an open row.
#
# An error row that crosses the host boundary is closed by design, and a
# wrapper that forwards the hosted result keeps that closed row. Every public
# function here rebuilds the union instead, so its error combines with others
# in every call form, including `err! = Stderr.line!` followed by `err!(text)?`.
# `tests/error-rows.roc` covers that form.
widen_stderr_err : Try(v, [Interrupted, StderrErr(IOErr)]) -> Try(v, [Interrupted, StderrErr(IOErr)])
widen_stderr_err = |result|
	match result {
		Ok(value) => Ok(value)
		Err(Interrupted) => Err(Interrupted)
		Err(StderrErr(err)) => Err(StderrErr(err))
	}
