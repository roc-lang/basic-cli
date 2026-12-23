import IOErr
import Host

## Switch the terminal into raw mode and restore it automatically on exit.
##
## Useful for interactive terminal programs such as editors and games. The
## platform tracks whether it enabled raw mode and restores the saved mode when
## `main!` returns `Ok` or `Err`, exits with an explicit code, or hits a
## `crash`. The terminal is always returned to the mode it was in when
## [`Tty.enable_raw_mode!`](#Tty.enable_raw_mode!) was called.
##
## While raw mode is enabled, the platform also restores the terminal when the
## process is terminated externally:
## - On Unix, by `SIGHUP`, `SIGINT`, `SIGQUIT`, or `SIGTERM`. The process still
##   terminates from that signal. Signals that were already ignored or caught
##   when raw mode was enabled are left unchanged.
## - On Windows, by Ctrl+C (when not caught by the app), Ctrl+Break, or the
##   console window closing.
##
## Restoration cannot run when the process is killed without running cleanup
## code, including `SIGKILL` and `SIGSTOP` on Unix and `TerminateProcess` (for
## example "End task") on Windows. On Unix, run `reset` or `stty sane` to
## recover the terminal.
##
## Pressing Ctrl+C does not interrupt the app while raw mode is enabled; the
## key press is delivered to the app as input.
Tty :: [].{

	## Switch the terminal into [raw mode](https://en.wikipedia.org/wiki/Terminal_mode).
	##
	## In raw mode:
	## - Input is not echoed to the screen.
	## - Input arrives immediately instead of waiting for Enter.
	## - Special keys such as Backspace and Ctrl+C are passed directly to the
	##   program instead of being processed by the terminal driver.
	## - On Unix, output post-processing (such as translating `\n` to `\r\n`) is
	##   also disabled.
	##
	## Configures standard input when it is a terminal, or the controlling
	## terminal (`/dev/tty` on Unix, `CONIN$` on Windows) when standard input is
	## redirected.
	##
	## Calling this when raw mode is already enabled does nothing and returns
	## `Ok({})`. Calls are not counted, so a single
	## [`Tty.disable_raw_mode!`](#Tty.disable_raw_mode!) undoes any number of
	## calls to this function.
	##
	## Returns `Err(TtyErr(IOErr))` when the process has no terminal to
	## configure or when the operating system rejects the change, leaving the
	## terminal mode unchanged.
	enable_raw_mode! : () => Try({}, [TtyErr(IOErr)])
	enable_raw_mode! = ||
		Host.tty_enable_raw_mode!()
			.map_err(|err| TtyErr(err))

	## Revert the terminal to the mode saved before [`Tty.enable_raw_mode!`](#Tty.enable_raw_mode!) was called.
	##
	## Calling this when raw mode is not enabled does nothing and returns
	## `Ok({})`; the platform only reverts a mode that it enabled itself.
	##
	## Returns `Err(TtyErr(IOErr))` when the operating system rejects the
	## change. Raw mode remains marked enabled in that case, so you can call
	## this again and the platform will retry on exit.
	disable_raw_mode! : () => Try({}, [TtyErr(IOErr)])
	disable_raw_mode! = ||
		Host.tty_disable_raw_mode!()
			.map_err(|err| TtyErr(err))
}
