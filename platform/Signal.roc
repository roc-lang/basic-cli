import Host
import IOErr
import System

## Catch and handle OS signals cooperatively.
##
## Call [`catch!`](#Signal.catch!) before acquiring resources that need
## application-level cleanup. Once a signal is caught, blocking effects return
## `Err(Interrupted)` while any event is pending; call [`poll!`](#Signal.poll!)
## to acknowledge pending events before retrying an effect or running cleanup.
## Catching signals does not automatically clean up external resources.
##
## If `main!` returns `Err(Interrupted)`, the platform restores terminal raw
## mode and exits with `128 + signal` on Unix (defaulting to `130` if no signal
## is still pending) or `130` on Windows. When multiple signals are pending on
## Unix, exit-code precedence is `Terminate`, `Interrupt`, `User1`, `User2`,
## `WindowResize`. Forced termination (`SIGKILL` on Unix, `TerminateProcess` on
## Windows) cannot be caught.
Signal :: [].{

	## A signal kind reported by [`poll!`](#Signal.poll!).
	Kind : [Interrupt, Terminate, User1, User2, WindowResize]

	## A signal to catch with [`catch!`](#Signal.catch!).
	##
	## `Interrupt` is available on all supported platforms; the Unix-only
	## signals require a [System.Unix] witness.
	Request : [Interrupt, Terminate(System.Unix), User1(System.Unix), User2(System.Unix), WindowResize(System.Unix)]

	## Register signals to catch for the lifetime of this process.
	##
	## - `Interrupt` catches `SIGINT` on Unix and Ctrl-C on Windows.
	## - `Terminate(unix)` catches `SIGTERM` (including systemd's default stop signal).
	## - `User1(unix)` and `User2(unix)` catch `SIGUSR1` and `SIGUSR2`.
	## - `WindowResize(unix)` catches `SIGWINCH`.
	##
	## Passing an empty list or repeating an already-caught signal does nothing.
	## Repeated deliveries of the same signal coalesce into one pending event and
	## never force process exit.
	catch! : List(Request) => Try({}, [SignalErr(IOErr)])
	catch! = |requests|
		match Host.signal_catch!(requests) {
			Ok({}) => Ok({})
			Err(SignalErr(err)) => Err(SignalErr(err))
		}

	## Return and clear all pending signals.
	##
	## Each pending [Kind] appears at most once, ordered `Interrupt`, `Terminate`,
	## `User1`, `User2`, `WindowResize`. An effect returning `Err(Interrupted)`
	## does not clear pending signals on its own.
	poll! : () => List(Kind)
	poll! = || Host.signal_poll!()
}
