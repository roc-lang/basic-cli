## The client half of the `Tcp.Connection` correctness oracle.
##
## scripts/tcp_oracle.py plays a misbehaving peer and checks every result
## against a model of the documented rules. This app only obeys: it connects
## to the oracle's control port, runs each command on its data connection,
## and replies with what the call returned. It asserts nothing itself, so a
## wrong answer can only come from the platform, never from the fixture.
##
## Each reply is zero or more lines, then a line holding only `.`.
app [main!] { pf: platform "../platform/main.roc" }

import pf.Duration
import pf.OsStr
import pf.Stdout
import pf.Tcp

main! : List(OsStr) => Try({}, _)
main! = |args| {
	port = match args {
		[arg] => U16.from_str(arg.display()) ?? 8095
		_ => 8095
	}
	control = Tcp.connect!("127.0.0.1", port, { connect_timeout: Duration.seconds(10), io_timeout: Duration.seconds(600) })?

	var $conn = Disconnected
	var $running = True
	var $passed = False
	while $running {
		command = control.read_line!()?
		words = Str.split_on(command, " ")
		match words {
			["connect", data_port, ms] => {
				result = Tcp.connect!("127.0.0.1", to_u16(data_port), { connect_timeout: millis(ms), io_timeout: Duration.seconds(5) })
				match result {
					Ok(conn) => {
						$conn = Connected(conn)
					}
					Err(_) => {
						$conn = Disconnected
					}
				}
				reply!(control, [Str.inspect(result.map_ok(|_| {}))])?
			}
			["drop"] => {
				$conn = Disconnected
				reply!(control, [])?
			}
			["say", ..] => {
				Stdout.line!(Str.join_with(List.drop_first(words, 1), " "))?
				reply!(control, [])?
			}
			["finish", outcome] => {
				$passed = outcome == "ok"
				$running = False
			}
			_ => {
				lines = match $conn {
					Connected(conn) => run!(conn, words)
					Disconnected => ["Err(NoConnection)"]
				}
				reply!(control, lines)?
			}
		}
	}

	if $passed {
		Ok({})
	} else {
		Err(OracleFailed)
	}
}

## Run one command on the data connection and render each result with
## `Str.inspect`, which the oracle parses.
run! : Tcp.Connection, List(Str) => List(Str)
run! = |conn, words|
	match words {
		["read_up_to", ms, count] =>
			[Str.inspect(conn.with_timeout(millis(ms)).read_up_to!(to_u64(count)))]

		["read_exactly", ms, count] =>
			[Str.inspect(conn.with_timeout(millis(ms)).read_exactly!(to_u64(count)))]

		["read_until", ms, limit, delimiter] =>
			[Str.inspect(conn.with_timeout(millis(ms)).with_line_limit(to_u64(limit)).read_until!(to_u8(delimiter)))]

		["read_line", ms, limit] =>
			[Str.inspect(conn.with_timeout(millis(ms)).with_line_limit(to_u64(limit)).read_line!().map_ok(Str.to_utf8))]

		["chunks", ms] => {
			var $items = []
			for! item in conn.with_timeout(millis(ms)).chunks() {
				$items = $items.append(Str.inspect(item))
			}
			$items.append("end")
		}

		["lines", ms, limit] => {
			var $items = []
			for! item in conn.with_timeout(millis(ms)).with_line_limit(to_u64(limit)).lines() {
				$items = $items.append(Str.inspect(item.map_ok(Str.to_utf8)))
			}
			$items.append("end")
		}

		["write", ms, csv] =>
			[Str.inspect(conn.with_timeout(millis(ms)).write_bytes!(parse_bytes(csv)))]

		["write_repeat", ms, byte, count] =>
			[Str.inspect(conn.with_timeout(millis(ms)).write_bytes!(List.repeat(to_u8(byte), to_u64(count))))]

		_ => ["Err(UnknownCommand)"]
	}

reply! : Tcp.Connection, List(Str) => Try({}, [Interrupted, TcpErr(_)])
reply! = |control, lines| {
	text = Str.join_with(lines.append("."), "\n")
	control.write_utf8!("${text}\n")
}

millis : Str -> Duration
millis = |text| Duration.millis(to_u64(text))

to_u64 : Str -> U64
to_u64 = |text| U64.from_str(text) ?? 0

to_u16 : Str -> U16
to_u16 = |text| U16.from_str(text) ?? 0

to_u8 : Str -> U8
to_u8 = |text| U8.from_str(text) ?? 0

## `-` is no bytes; otherwise comma-separated decimal bytes.
parse_bytes : Str -> List(U8)
parse_bytes = |csv|
	if csv == "-" {
		[]
	} else {
		Str.split_on(csv, ",").map(to_u8)
	}
