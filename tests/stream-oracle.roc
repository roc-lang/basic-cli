## The client half of the stream correctness oracle, for `Tcp.Connection`
## over plain TCP and over TLS, and for `UnixSocket.Connection`.
##
## scripts/stream_oracle.py plays a misbehaving peer and checks every result
## against a model of the documented rules. This app only obeys: it connects
## to the oracle's control port, runs each command on its data connection,
## and replies with what the call returned. It asserts nothing itself, so a
## wrong answer can only come from the platform, never from the fixture.
##
## Arguments: the control port, and the transport the campaign uses (`tcp`,
## `tls` or `unix`). The first line sent is `hello <transport> <pid>`. On Unix
## the fixture catches SIGUSR1 and reports its process id, so the oracle can
## interrupt a waiting call; elsewhere the id is 0.
##
## Each reply is zero or more lines, then a line holding only `.`.
app [main!] { pf: platform "../platform/main.roc" }

import pf.Cmd
import pf.Duration
import pf.OsStr
import pf.Path
import pf.Signal
import pf.Stdout
import pf.System
import pf.Tcp
import pf.UnixSocket

main! : List(OsStr) => Try({}, _)
main! = |args| {
	words = args.map(OsStr.display)
	port = match words {
		[first, ..] => U16.from_str(first) ?? 8095
		_ => 8095
	}
	transport = match words {
		[_, second, ..] => second
		_ => "tcp"
	}
	pid = catch_user1!()
	control = Tcp.connect!("127.0.0.1", port, { connect_timeout: Duration.seconds(10), io_timeout: Duration.seconds(600) })?
	control.write_utf8!("hello ${transport} ${pid.to_str()}\n")?

	var $conn = Disconnected
	var $running = True
	var $passed = False
	while $running {
		command = control.read_line!()?
		parts = Str.split_on(command, " ")
		match parts {
			["connect", data_port, ms] => {
				result = Tcp.connect!("127.0.0.1", to_u16(data_port), { connect_timeout: millis(ms), io_timeout: Duration.seconds(5) })
				$conn = match result {
					Ok(conn) => TcpConn(conn)
					Err(_) => Disconnected
				}
				reply!(control, [Str.inspect(result.map_ok(|_| {}))])?
			}
			["connect_tls", host, data_port, ms, trust_name] => {
				trust = match trust_name {
					"default" => Default
					"danger" => DangerAcceptInvalidCerts
					path => AddPem(Path.read_bytes!(Path.unix(path)) ?? [])
				}
				result = Tcp.connect_tls!(host, to_u16(data_port), { connect_timeout: millis(ms), io_timeout: Duration.seconds(5), tls: { trust } })
				$conn = match result {
					Ok(conn) => TcpConn(conn)
					Err(_) => Disconnected
				}
				reply!(control, [Str.inspect(result.map_ok(|_| {}))])?
			}
			["connect_unix", path, ms] => {
				result = UnixSocket.connect!(Path.unix(path), { connect_timeout: millis(ms), io_timeout: Duration.seconds(5) })
				$conn = match result {
					Ok(conn) => UnixConn(conn)
					Err(_) => Disconnected
				}
				reply!(control, [Str.inspect(result.map_ok(|_| {}))])?
			}
			["drop"] => {
				$conn = Disconnected
				reply!(control, [])?
			}
			["say", ..] => {
				Stdout.line!(Str.join_with(List.drop_first(parts, 1), " "))?
				reply!(control, [])?
			}
			["finish", outcome] => {
				$passed = outcome == "ok"
				$running = False
			}
			["interruptible", ..] => {
				# The oracle signals while the first call waits. The event stays
				# pending until acknowledged, so the second call must be
				# interrupted at once. Acknowledge before replying, or the reply
				# would be interrupted too.
				call = List.drop_first(parts, 1)
				first = run_on!($conn, call)
				second = run_on!($conn, call)
				caught = Signal.poll!()
				reply!(control, first.concat(second).append(Str.inspect(caught)))?
			}
			_ => {
				reply!(control, run_on!($conn, parts))?
			}
		}
	}

	if $passed {
		Ok({})
	} else {
		Err(OracleFailed)
	}
}

## Catch SIGUSR1 and return this process's id, which a child shell reports as
## its parent. 0 where signals cannot be sent.
catch_user1! : () => U32
catch_user1! = || {
	unix = match System.target!().os() {
		Linux(os) => Ok(os.unix())
		MacOS(os) => Ok(os.unix())
		Windows(_) => Err(NotUnix)
	}
	match unix {
		Ok(evidence) =>
			match Signal.catch!([User1(evidence)]) {
				Ok({}) =>
					match Cmd.new(OsStr.from_str("sh")).args([OsStr.from_str("-c"), OsStr.from_str("echo $PPID")]).capture!() {
						Ok(text) => U32.from_str(text.trim()) ?? 0
						Err(_) => 0
					}
				Err(_) => 0
			}
		Err(NotUnix) => 0
	}
}

run_on! : [Disconnected, TcpConn(Tcp.Connection), UnixConn(UnixSocket.Connection)], List(Str) => List(Str)
run_on! = |conn, words|
	match conn {
		TcpConn(tcp) => run!(tcp, words)
		UnixConn(unix) => run!(unix, words)
		Disconnected => ["Err(NoConnection)"]
	}

## Run one command on the data connection and render each result with
## `Str.inspect`, which the oracle parses. The two connection types share
## every method used here.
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
