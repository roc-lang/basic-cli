## Exercise `Stdin.line_within!` and `Stdin.bytes_within!`: piped input, a line
## and keys typed more slowly than each wait, and a child that reads the same
## terminal after a wait has given up.
app [main!] { pf: platform "../platform/main.roc" }

import pf.Cmd
import pf.Duration
import pf.Env
import pf.OsStr
import pf.Stdin
import pf.Stdout
import pf.Tty

main! : List(OsStr) => Try({}, _)
main! = |args| {
	mode = match args {
		[arg, ..] => OsStr.display(arg)
		[] => ""
	}

	match mode {
		"lines" => lines!()
		"typed" => typed!()
		"keys" => keys!()
		"child" => child!()
		"read-key" => Stdout.write_bytes!(Stdin.bytes!()?)
		_ => Err(UnknownMode(mode))
	}
}

## Long enough for input that is on its way, even on a loaded machine.
patient : Duration
patient = Duration.seconds(10)

## Shorter than the time between two keys.
short : Duration
short = Duration.millis(20)

text : List(U8) -> Str
text = |bytes| Str.inspect(Str.from_utf8_lossy(bytes))

lines! : () => Try({}, _)
lines! = || {
	Stdout.line!("first: ${Str.inspect(Stdin.line_within!(patient))}")?
	Stdout.line!("no wait: ${Str.inspect(Stdin.line_within!(Duration.zero))}")?
	Stdout.line!("unterminated: ${Str.inspect(Stdin.line_within!(patient))}")?
	Stdout.line!("after the end: ${Str.inspect(Stdin.line_within!(patient))}")?
	Stdout.line!("bytes after the end: ${Str.inspect(Stdin.bytes_within!(patient))}")
}

## Waits that give up in the middle of a line must not lose what was typed.
typed! : () => Try({}, _)
typed! = || {
	var $gave_up = 0.U64
	while True {
		match Stdin.line_within!(short)? {
			Ready(line) => {
				Stdout.line!("line: ${Str.inspect(line)}, gave up several times: ${Str.inspect($gave_up > 3)}")?
				return Ok({})
			}
			NotReady => {
				$gave_up = $gave_up + 1
			}
		}
	}
}

keys! : () => Try({}, _)
keys! = || {
	# This wait starts in line mode. The keys after it must not need Enter.
	before = Stdin.bytes_within!(short)?
	Tty.enable_raw_mode!()?
	var $keys = []
	var $gave_up = 0.U64
	while $keys.last() != Ok('q') {
		match Stdin.bytes_within!(short)? {
			Ready(bytes) => {
				$keys = $keys.concat(bytes)
			}
			NotReady => {
				$gave_up = $gave_up + 1
			}
		}
	}
	Tty.disable_raw_mode!()?
	if before != NotReady {
		return Err(InputBeforeAnyKey)
	}
	Stdout.line!("keys: ${text($keys)}, gave up several times: ${Str.inspect($gave_up > 3)}")
}

## After a wait has given up, the next key belongs to the child.
child! : () => Try({}, _)
child! = || {
	Tty.enable_raw_mode!()?
	first = next_key!()?
	if Stdin.bytes_within!(short)? != NotReady {
		return Err(KeyCameTooEarly)
	}
	exe = Env.exe_path!()?
	output = Cmd.new(exe.to_os_str()).args(["read-key"]).stdin(Inherit).stdout(Capture).run!()?
	last = next_key!()?
	Tty.disable_raw_mode!()?
	Stdout.line!("parent: ${text(first)}, child: ${text(output.stdout_bytes)}, parent: ${text(last)}")
}

next_key! : () => Try(List(U8), _)
next_key! = || {
	while True {
		match Stdin.bytes_within!(short)? {
			Ready(bytes) => {
				return Ok(bytes)
			}
			NotReady => {}
		}
	}
}
