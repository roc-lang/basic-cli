## The client half of the HTTP correctness oracle.
##
## scripts/http_oracle.py runs HTTP servers that misbehave on purpose and
## checks every result against a model of `Http`'s documented rules. This app
## only obeys: it connects to the oracle's control port, sends each request it
## is given and replies with what came back. It asserts nothing itself.
##
## The first line sent is `hello http <pid>`. On Unix the fixture catches
## SIGUSR1 and reports its process id, so the oracle can interrupt a waiting
## call; elsewhere the id is 0. Each reply is zero or more lines, then `.`.
app [main!] {
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	pf: platform "../platform/main.roc",
}

import pf.Cmd
import pf.Duration
import pf.Http
import pf.OsStr
import pf.Signal
import pf.Stdout
import pf.System
import pf.Tcp
import http.Request
import http.Response

main! : List(OsStr) => Try({}, _)
main! = |args| {
	port = match args.map(OsStr.display) {
		[first, ..] => U16.from_str(first) ?? 8096
		_ => 8096
	}
	pid = catch_user1!()
	control = Tcp.connect!("127.0.0.1", port, { connect_timeout: Duration.seconds(10), io_timeout: Duration.seconds(600) })?
	control.write_utf8!("hello http ${pid.to_str()}\n")?

	var $running = True
	var $passed = False
	while $running {
		command = control.read_line!()?
		parts = Str.split_on(command, " ")
		match parts {
			["request", ..] => {
				reply!(control, request!(List.drop_first(parts, 1)))?
			}
			["interruptible", "request", ..] => {
				# The oracle signals while the request waits. Acknowledge before
				# replying, or the reply would be interrupted too.
				lines = request!(List.drop_first(parts, 2))
				caught = Signal.poll!()
				reply!(control, lines.append(Str.inspect(caught)))?
			}
			["say", ..] => {
				Stdout.line!(Str.join_with(List.drop_first(parts, 1), " "))?
				reply!(control, [])?
			}
			["finish", outcome] => {
				$passed = outcome == "ok"
				$running = False
			}
			_ => {
				reply!(control, ["Err(UnknownCommand)"])?
			}
		}
	}

	if $passed {
		Ok({})
	} else {
		Err(OracleFailed)
	}
}

## `<method> <url> <max_redirects> <idle_ms|none> <deadline_ms|0> <mode> <body> <headers>`.
## The mode is `send` (`Http.send!`), or a body read after
## `Http.send_streaming!`: `to_end`, `max-<bytes>`, `chunks` or `within`. With
## `start-` before it, the request is sent by `Http.start!` instead.
## The body and headers are comma-separated decimal bytes, or `-`; the headers
## are `name: value` lines.
request! : List(Str) => List(Str)
request! = |words|
	match words {
		[method, url, redirects, idle, deadline, mode, body, headers] => {
			timeout = if (deadline == "0") NoTimeout else TimeoutMilliseconds(to_u64(deadline))
			req = Request.from_method(to_method(method))
				.with_uri(url)
				.with_body(parse_bytes(body))
				.with_headers(parse_headers(headers))
				.with_timeout(timeout)
			if mode == "send" {
				match Http.send!(req, { max_redirects: to_u64(redirects) }) {
					Ok(response) =>
						[
							"status ${Response.status(response).to_str()}",
							"headers ${render_headers(Response.headers(response))}",
							"Ok(${Str.inspect(Response.body(response))})",
						]

					Err(err) => ["Err(${Str.inspect(err)})"]
				}
			} else {
				idle_timeout = if (idle == "none") NoTimeout else After(Duration.millis(to_u64(idle)))
				options : Http.StreamingOptions
				options = { idle_timeout, max_redirects: to_u64(redirects) }
				(sent, body_mode) = match mode.split_first("start-") {
					Ok({ before: "", after }) => (start_and_wait!(req, options), after)
					_ => (Http.send_streaming!(req, options).map_err(Str.inspect), mode)
				}
				match sent {
					Ok(response) => {
						head = [
							"status ${response.status().to_str()}",
							"length ${Str.inspect(response.content_length())}",
							"headers ${render_headers(response.headers())}",
						]
						head.concat(read_body!(response, body_mode))
					}

					Err(err) => ["Err(${err})"]
				}
			}
		}

		_ => ["Err(BadCommand)"]
	}

## Send with `Http.start!`, then wait in short steps.
start_and_wait! : Request, Http.StreamingOptions => Try(Http.StreamingResponse, Str)
start_and_wait! = |req, options| {
	pending = Http.start!(req, options).map_err(Str.inspect)?
	while True {
		match pending.wait_within!(Duration.millis(20)) {
			Ok(Ready(response)) => {
				return Ok(response)
			}
			Ok(NotReady) => {}
			Err(err) => {
				return Err(Str.inspect(err))
			}
		}
	}
}

read_body! : Http.StreamingResponse, Str => List(Str)
read_body! = |response, mode|
	match Str.split_on(mode, "-") {
		["to_end"] => [Str.inspect(response.read_to_end!(NoLimit))]
		["max", max] => [Str.inspect(response.read_to_end!(MaxBytes(to_u64(max))))]
		["chunks"] => {
			var $items = []
			for! item in response.chunks() {
				$items = $items.append(Str.inspect(item))
			}
			$items.append("end")
		}

		["within"] => {
			var $items = []
			while True {
				match response.read_within!(Duration.millis(20)) {
					Ok(Ready(bytes)) => {
						$items = $items.append("Ok(${Str.inspect(bytes)})")
					}
					Ok(NotReady) => {}
					Err(EndOfInput) => break
					Err(err) => {
						$items = $items.append("Err(${Str.inspect(err)})")
						break
					}
				}
			}
			$items.append("end")
		}

		_ => ["Err(BadMode)"]
	}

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

to_method = |name|
	match name {
		"GET" => GET
		"POST" => POST
		"PUT" => PUT
		"DELETE" => DELETE
		"HEAD" => HEAD
		other => Unknown(other)
	}

render_headers = |headers|
	Str.inspect(Str.to_utf8(Str.join_with(headers.map(|header| "${header.name}: ${header.value}"), "\n")))

parse_headers = |csv| {
	text = Str.from_utf8(parse_bytes(csv)) ?? ""
	if text == "" {
		[]
	} else {
		Str.split_on(text, "\n").map(
			|line|
				match line.split_first(": ") {
					Ok({ before, after }) => { name: before, value: after }
					Err(_) => { name: line, value: "" }
				},
		)
	}
}

reply! : Tcp.Connection, List(Str) => Try({}, [Interrupted, TcpErr(_)])
reply! = |control, lines| {
	text = Str.join_with(lines.append("."), "\n")
	control.write_utf8!("${text}\n")
}

to_u64 : Str -> U64
to_u64 = |text| U64.from_str(text) ?? 0

## `-` is no bytes; otherwise comma-separated decimal bytes.
parse_bytes : Str -> List(U8)
parse_bytes = |csv|
	if csv == "-" {
		[]
	} else {
		Str.split_on(csv, ",").map(|text| U8.from_str(text) ?? 0)
	}
