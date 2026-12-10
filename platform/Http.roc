import Duration
import Host
import InternalHttp
import Resource
import Tls
import Url
import http.Method
import http.Header
import http.Request
import http.Response

## Send HTTP and HTTPS requests using the shared
## [`roc-lang/http`](https://github.com/roc-lang/http) `Request` and `Response`
## types. This module provides the effectful send operations and JSON/UTF-8
## helpers; build and inspect `Request` and `Response` values with that package.
##
## [`Http.send!`](#Http.send!) and the helpers built on it buffer the entire
## response body in memory. [`Http.send_streaming!`](#Http.send_streaming!)
## returns once the status and headers arrive and exposes the body as a `Stream`
## of chunks, for responses larger than memory or when reporting progress.
##
## Requests default to `User-Agent: roc-basic-cli/0.28.1`. An explicit
## `User-Agent` is kept regardless of header-name casing. A non-empty body
## defaults to `Content-Type: text/plain`; an empty body adds no content type.
## Explicit `Content-Type` headers are always kept.
##
## Requests use HTTP/1 only, and request bodies are sent in full (not
## streamed). HTTPS validates server certificates using [Tls.Trust] defaults
## (bundled WebPKI roots, ignoring the OS trust store and `SSL_CERT_FILE`).
Http :: [].{

	## Failures while sending a request, reading its body, or following redirects.
	##
	## - `Timeout`: the request deadline or streaming `idle_timeout` expired.
	## - `BadBody`: the response body stream failed or ended prematurely.
	## - `Other(bytes)`: another transport or protocol error message (UTF-8).
	## - `RedirectLimitExceeded(max)`: more than `max` redirects were received.
	## - `InvalidRedirectUrl(err)`: a redirect `Location` could not be parsed.
	## - `AmbiguousRedirectLocation`: a redirect response sent multiple `Location` headers.
	## - `InsecureRedirect`: a redirect attempted to downgrade from HTTPS to HTTP.
	## - `TlsErr(err)`: a failed TLS handshake with the host in `err.host`, which
	##   may be a redirect hop.
	## - `BadPem(message)`: unusable `AddPem` trust roots, reported before any
	##   network activity.
	TransportErr : [Timeout, NetworkError, BadBody, Other(List(U8)), RedirectLimitExceeded(U64), InvalidRedirectUrl(Url.ParseErr), AmbiguousRedirectLocation, InsecureRedirect, TlsErr(Tls.Err), BadPem(Str)]

	## Options for [`Http.send!`](#Http.send!) and the buffered request helpers.
	## `{}` selects the defaults.
	##
	## Redirects are opt-in: `max_redirects` defaults to `0` and returns the first
	## response unchanged. A positive limit follows `301`, `302`, `303`, `307`,
	## and `308` responses that carry a single `Location` header (a redirect
	## without `Location` is returned as-is). `301` and `302` rewrite `POST` to
	## `GET` with an empty body; `303` rewrites any non-`HEAD` method to `GET`
	## with an empty body; `307` and `308` preserve method and body. One request
	## deadline covers every hop and the final body. Cross-origin hops strip
	## `Authorization`, `Cookie`, and `Proxy-Authorization`, and HTTPS-to-HTTP
	## downgrades are rejected with `InsecureRedirect`.
	##
	## `tls` chooses which server certificates HTTPS accepts on the first request
	## and on every redirect hop, including cross-origin hops; `{}` uses the
	## bundled WebPKI roots.
	SendOptions := { max_redirects : U64 ?? 0, tls : Tls.Options ?? {} }

	## Validate and send an HTTP request, buffering the full response body in memory.
	##
	## The request URI must be an absolute HTTP or HTTPS URL accepted by [Url].
	## Invalid URLs fail with `InvalidUrl` before any network activity. Fragments
	## are stripped because they are client-side identifiers and are not sent.
	##
	## Any HTTP status code (including 4xx and 5xx) returns `Ok`. The `Request`
	## timeout bounds the whole exchange, body included; `NoTimeout` (the default)
	## and `TimeoutMilliseconds(0)` both mean no deadline.
	##
	## ```roc
	## request = Request.from_method(GET).with_uri("https://www.roc-lang.org")
	## response = Http.send!(request, {})?
	## ```
	send! : Request, SendOptions => Try(Response, [Interrupted, InvalidUrl(Url.ParseErr), HttpErr(TransportErr)])
	send! = |request, options| {
		response = send_streaming!(request, { idle_timeout: NoTimeout, max_redirects: options.max_redirects, tls: options.tls })?
		body = match response.read_to_end!(NoLimit) {
			Ok(bytes) => bytes
			Err(ReadLimitExceeded(_)) => {
				return Err(HttpErr(BadBody))
			}
			Err(Interrupted) => {
				return Err(Interrupted)
			}
			Err(HttpErr(error)) => {
				return Err(HttpErr(error))
			}
		}
		Ok(Response.from_status(response.status).with_headers(response.headers).with_body(body))
	}

	## Encode a value as JSON, add `Content-Type: application/json`, and set it as
	## the request body.
	##
	## Uses Roc's builtin JSON encoder, so the value's type selects the encoder
	## through static dispatch.
	with_json_body : Request, _ -> Try(Request, [JsonErr(_)])
	with_json_body = |request, value| {
		body = Json.to_str_try(value) ? JsonErr

		Ok(
			request
				.add_header("Content-Type", "application/json")
				.with_body(Str.to_utf8(body)),
		)
	}

	## Encode a value as JSON, attach it to the request body, and send it.
	send_json! : Request, _, SendOptions => Try(Response, [Interrupted, JsonErr(_), InvalidUrl(Url.ParseErr), HttpErr(TransportErr)])
	send_json! = |request, value, options| {
		json_request = with_json_body(request, value)?

		send!(json_request, options)
	}

	## Send an HTTP `GET` request and decode the response body as a UTF-8 `Str`.
	##
	## The argument is a validated [Url]. Quoted literals work through
	## [Url.from_quote]; parse dynamic strings with [Url.parse]. Any HTTP status
	## code is accepted; invalid UTF-8 fails with `BadBody`.
	##
	## ```roc
	## hello_str = Http.get_utf8!("http://localhost:8000", {})?
	## ```
	get_utf8! : Url.Url, SendOptions => Try(Str, [Interrupted, BadBody(Str), InvalidUrl(Url.ParseErr), HttpErr(TransportErr)])
	get_utf8! = |url, options| {
		response = send!(Request.from_method(GET).with_uri(Url.to_str(url)), options)?
		body = Str.from_utf8(Response.body(response)) ? |_| BadBody("get_utf8!: response body was not valid UTF-8")

		Ok(body)
	}

	## Decode a response body as JSON.
	##
	## Uses Roc's builtin JSON parser, so the expected result type selects the
	## parser through static dispatch. Returns `BadBody` if the body is not valid
	## UTF-8 and `JsonErr` if JSON parsing fails.
	decode_json_response : Response -> Try(_, [BadBody(Str), JsonErr(_)])
	decode_json_response = |response| {
		body = Str.from_utf8(Response.body(response)) ? |_| BadBody("decode_json_response: response body was not valid UTF-8")
		decoded = Json.parse(body) ? JsonErr

		Ok(decoded)
	}

	## Send an HTTP `GET` request and decode the response body as JSON.
	##
	## The argument is a validated [Url]. Any HTTP status code is accepted;
	## invalid UTF-8 fails with `BadBody` and JSON parse failures return
	## `JsonErr(_)`.
	##
	## ```roc
	## payload : Try({ foo : Str }, _)
	## payload = Http.get!("http://localhost:8000", {})
	## ```
	get! : Url.Url, SendOptions => Try(_, [Interrupted, BadBody(Str), InvalidUrl(Url.ParseErr), HttpErr(TransportErr), JsonErr(_)])
	get! = |url, options| {
		response = send!(Request.from_method(GET).with_uri(Url.to_str(url)), options)?

		decode_json_response(response)
	}

	## Options for [`Http.send_streaming!`](#Http.send_streaming!). `{}` selects
	## the defaults.
	##
	## `idle_timeout` bounds each single wait: first for the status and headers,
	## then for each part of the body. A server that goes silent for that long
	## times out even if it has already sent data. It defaults to 30 seconds;
	## `After(Duration.zero)` expires at once before anything is sent, and
	## `NoTimeout` waits as long as the server takes.
	##
	## The `Request` timeout keeps its meaning: it is the deadline for the whole
	## exchange, body included. `NoTimeout` (its default) and
	## `TimeoutMilliseconds(0)` both mean no deadline. For a large download, leave
	## the request at `NoTimeout` and rely on `idle_timeout`.
	##
	## `max_redirects` and `tls` have the same meaning as in [SendOptions].
	##
	## A caught pending signal returns bare `Interrupted` from a wait. Body reads
	## preserve their cursor and collected bytes after interruption; acknowledge
	## the signal with `Signal.poll!()` before reading again. The request deadline
	## keeps running.
	StreamingOptions := { idle_timeout : [NoTimeout, After(Duration)] ?? After(Duration.seconds(30)), max_redirects : U64 ?? 0, tls : Tls.Options ?? {} }

	## Validate and send an HTTP request, returning once the status and headers
	## arrive. Read the body afterwards through the [StreamingResponse].
	##
	## The request is validated, built, and sent the same way as
	## [`Http.send!`](#Http.send!). Any HTTP status code returns `Ok`, so check
	## `status()` before reading the body. Either timeout expiring returns
	## `Err(HttpErr(Timeout))`.
	##
	## ```roc
	## request = Request.from_method(GET).with_uri(url.to_str())
	## response = Http.send_streaming!(request, {})?
	## if response.status() != 200 {
	##     return Err(UnexpectedStatus(response.status()))
	## }
	## File.with_writer!(destination, Truncate, {}, |writer| writer.write_stream!(response.chunks()))?
	## ```
	send_streaming! : Request, StreamingOptions => Try(StreamingResponse, [Interrupted, InvalidUrl(Url.ParseErr), HttpErr(TransportErr)])
	send_streaming! = |request, options| {
		url = Url.parse(Request.uri(request)) ? InvalidUrl
		canonical = Url.without_fragment(url)
		canonical_request = request_with_defaults(request.with_uri(canonical.to_str()))
		deadline = match Request.timeout(request) {
			NoTimeout | TimeoutMilliseconds(0) => NoTimeout
			TimeoutMilliseconds(ms) => At(Host.monotonic_now!().plus_saturated(ms.times_saturated(1_000_000)))
		}
		send_redirected!(canonical_request, canonical, options, options.max_redirects, deadline)
	}

	## The status and headers of a response whose body has not yet been read.
	##
	## The body arrives over the response's own connection as it is read.
	## [StreamingResponse.chunks] and [`read_to_end!`](#Http.StreamingResponse.read_to_end!)
	## share one cursor across the response and its copies, so each byte of the
	## body is returned once.
	##
	## The connection closes when the body ends, when a terminal failure ends it
	## (such as `BadBody` or the request deadline expiring), or when the last
	## reference to the response and its streams is released. An unwanted body
	## does not need to be read.
	StreamingResponse :: {
		status : U16,
		headers : List(Header.Header),
		content_length : [Known(U64), Unknown],
		host : Resource.HttpResponse,
	}.{

		## Render the status, headers, and content length for inspection.
		to_inspect : StreamingResponse -> Str
		to_inspect = |response|
			"Http.StreamingResponse({ status: ${response.status.to_str()}, headers: ${Str.inspect(response.headers)}, content_length: ${Str.inspect(response.content_length)} })"

		## The status code. Any status is a response: a 404 is `Ok` with
		## `status()` 404, and its body can be read or left alone.
		status : StreamingResponse -> U16
		status = |response| response.status

		## The response headers, in the order they arrived.
		headers : StreamingResponse -> List(Header.Header)
		headers = |response| response.headers

		## The declared length of the body in bytes from `Content-Length`, or
		## `Unknown` when absent, conflicting, or sent with a `Transfer-Encoding`
		## (such as chunked transfer). For a `HEAD` response this still reports the
		## declared length even though no body follows.
		content_length : StreamingResponse -> [Known(U64), Unknown]
		content_length = |response| response.content_length

		## Lazily read the body as non-empty chunks of at most 64 KiB. Chunk
		## boundaries are arbitrary and carry no meaning.
		##
		## Building the stream reads nothing; each item is one read from the
		## shared cursor. The stream ends at the end of the body, and any `Err`
		## item is the last item.
		##
		## After an idle timeout (`Err(HttpErr(Timeout))` before the request
		## deadline) or `Err(Interrupted)` (once acknowledged with `Signal.poll!()`),
		## the response stays usable and a new `chunks()` stream continues where
		## the last one stopped. Any other failure is final: a new stream yields
		## it again.
		##
		## ```roc
		## response = Http.send_streaming!(request, { idle_timeout: After(Duration.seconds(5)) })?
		## var $done = 0
		## for! item in response.chunks() {
		##     bytes = item?
		##     $done = $done + bytes.len()
		## }
		## ```
		##
		## Process chunks individually to bound memory; `Stream.collect!`
		## accumulates every chunk.
		chunks : StreamingResponse -> Stream(Try(List(U8), [Interrupted, HttpErr(TransportErr)]))
		chunks = |response|
			# Keep the response in the state, not the callback capture, so
			# Finished can release it even when the terminal continuation is
			# retained.
			Stream.custom(
				Reading(response),
				Err(Unknown),
				|state|
					match state {
						Finished => Err(NoMore)
						Reading(current) =>
							match Host.http_read_body!(current.host, Chunk) {
								Ok(bytes) => Ok((Ok(bytes), Reading(current)))
								Err(EndOfBody) => Err(NoMore)
								Err(HttpErr(err)) => Ok((Err(transport_error(err)), Finished))
								# Only a read to the end has a limit to exceed.
								Err(ReadLimitExceeded) => Ok((Err(HttpErr(Other("the host limited a chunk read".to_utf8()))), Finished))
							}
					},
			)

		## Read the rest of the body: everything [StreamingResponse.chunks] and
		## earlier reads have not returned. At the end of the body, returns `Ok([])`.
		##
		## `MaxBytes(max)` fails with `ReadLimitExceeded(max)` as soon as more than
		## `max` unread bytes arrive, without waiting for the rest. `NoLimit` holds
		## the entire remainder in memory.
		##
		## After `ReadLimitExceeded`, an idle timeout, or `Interrupted`, the bytes
		## that have arrived stay unread, so [StreamingResponse.chunks] or another
		## `read_to_end!` call continues from the same place.
		##
		## ```roc
		## body = response.read_to_end!(MaxBytes(1_048_576))?
		## ```
		read_to_end! : StreamingResponse, [NoLimit, MaxBytes(U64)] => Try(List(U8), [Interrupted, ReadLimitExceeded(U64), HttpErr(TransportErr)])
		read_to_end! = |response, limit| {
			max = match limit {
				NoLimit => U64.highest
				MaxBytes(max_bytes) => max_bytes
			}
			match Host.http_read_body!(response.host, ToEnd(max)) {
				Ok(bytes) => Ok(bytes)
				Err(ReadLimitExceeded) => Err(ReadLimitExceeded(max))
				Err(HttpErr(err)) => Err(transport_error(err))
				# A read to the end returns an empty remainder instead.
				Err(EndOfBody) => Ok([])
			}
		}
	}
}

# `{}` asks for the default idle timeout; a field given replaces it.
expect Http.StreamingOptions.{}.idle_timeout == After(Duration.seconds(30))
expect Http.StreamingOptions.{ idle_timeout: NoTimeout }.idle_timeout == NoTimeout
expect Http.StreamingOptions.{ idle_timeout: After(Duration.zero) }.idle_timeout == After(Duration.nanos(0))

## Convert raw transport errors to the public open error row.
transport_error : InternalHttp.TransportErr -> [Interrupted, HttpErr(Http.TransportErr)]
transport_error = |error|
	match error {
		Interrupted => Interrupted
		Timeout => HttpErr(Timeout)
		NetworkError => HttpErr(NetworkError)
		BadBody => HttpErr(BadBody)
		Other(message) => HttpErr(Other(message))
		TlsErr(err) => HttpErr(TlsErr(err))
		BadPem(message) => HttpErr(BadPem(message))
	}

## The same driver serves buffered and streamed responses. The deadline is
## captured once and is passed unchanged to every native hop and final body.
send_redirected! : Request, Url.Url, Http.StreamingOptions, U64, [NoTimeout, At(U64)] => Try(Http.StreamingResponse, [Interrupted, HttpErr(Http.TransportErr)])
send_redirected! = |request, url, options, remaining, deadline| {
	idle = match options.idle_timeout {
		NoTimeout => NoTimeout
		After(duration) => After(duration.to_nanos())
	}
	hop = request.with_headers(sanitize_headers(Request.headers(request), False, False))
	raw = match Host.http_send_streaming!(InternalHttp.to_host_request(hop), idle, deadline, options.tls.trust) {
		Ok(value) => value
		Err(error) => {
			return Err(transport_error(error))
		}
	}
	response = Http.StreamingResponse.{ status: raw.status, headers: InternalHttp.from_host_headers(raw.headers), content_length: raw.content_length, host: raw.body }
	status = response.status
	redirect = status == 301 or status == 302 or status == 303 or status == 307 or status == 308
	if options.max_redirects == 0 or !redirect {
		return Ok(response)
	}
	locations = response.headers.keep_if(|header| header.name.with_ascii_lowercased() == "location")
	location = match locations {
		[] => {
			return Ok(response)
		}
		[header] => header.value
		_ => {
			Host.http_close_body!(response.host)
			return Err(HttpErr(AmbiguousRedirectLocation))
		}
	}
	Host.http_close_body!(response.host)
	if remaining == 0 {
		return Err(HttpErr(RedirectLimitExceeded(options.max_redirects)))
	}
	match raw.invalid_location {
		Some(byte) => {
			return Err(HttpErr(InvalidRedirectUrl(InvalidCharacter(byte))))
		}
		None => {}
	}
	next_url = redirect_url(url, location) ? |error| HttpErr(InvalidRedirectUrl(error))
	if Url.scheme(url) == Https and Url.scheme(next_url) == Http {
		return Err(HttpErr(InsecureRedirect))
	}
	next = redirected_request(request, url, next_url, status)
	send_redirected!(next, next_url, options, remaining - 1, deadline)
}

## HTTP permits network-path references; Url.resolve deliberately does not.
redirect_url : Url.Url, Str -> Try(Url.Url, Url.ParseErr)
redirect_url = |base, location| {
	resolved = if location.starts_with("//") {
		scheme = match Url.scheme(base) {
			Http => "http:"
			Https => "https:"
		}
		Url.parse(Str.concat(scheme, location))
	} else {
		# A colon in the first path segment denotes a URI scheme, including
		# schemes we reject; do not reinterpret it as a relative pathname.
		absolute = match location.split_first(":") {
			Ok({ before, .. }) => !before.contains("/") and !before.contains("?") and !before.contains("#")
			Err(NotFound) => False
		}
		if absolute {
			Url.parse(location)
		} else {
			Url.resolve(base, location)
		}
	}
	resolved.map_ok(Url.without_fragment)
}

same_origin : Url.Url, Url.Url -> Bool
same_origin = |left, right|
	Url.scheme(left) == Url.scheme(right) and Url.host(left) == Url.host(right) and Url.port(left) == Url.port(right)

redirected_request : Request, Url.Url, Url.Url, U16 -> Request
redirected_request = |request, old_url, next_url, status| {
	method = Request.method(request)
	rewrite = ((status == 301 or status == 302) and method == POST) or (status == 303 and method != HEAD)
	headers = sanitize_headers(Request.headers(request), !same_origin(old_url, next_url), rewrite)
	prepared = request.with_uri(next_url.to_str()).with_headers(headers)
	if rewrite {
		prepared.with_method(GET).with_body([])
	} else {
		prepared
	}
}

## Recompute framing and authority. Connection-nominated fields are hop-local.
sanitize_headers : List(Header.Header), Bool, Bool -> List(Header.Header)
sanitize_headers = |headers, cross_origin, drop_body| {
	connection_values = headers.keep_if(|header| header.name.with_ascii_lowercased() == "connection").map(|header| header.value)
	connection_names = Str.join_with(connection_values, ",").split_on(",").map(|name| name.trim().with_ascii_lowercased())
	headers.keep_if(
		|header| {
			name = header.name.with_ascii_lowercased()
			hop = name == "host" or name == "content-length" or name == "connection" or name == "keep-alive" or name == "proxy-connection" or name == "te" or name == "trailer" or name == "transfer-encoding" or name == "upgrade" or connection_names.contains(name)
			secret = cross_origin and (name == "authorization" or name == "cookie" or name == "proxy-authorization")
			body = drop_body and (name.starts_with("content-") or name == "digest" or name == "expect")
			!hop and !secret and !body
		},
	)
}

expect Http.SendOptions.{}.max_redirects == 0
expect Http.StreamingOptions.{}.max_redirects == 0
expect Http.SendOptions.{}.tls.trust == Default
expect Http.StreamingOptions.{ tls: { trust: DangerAcceptInvalidCerts } }.tls.trust == DangerAcceptInvalidCerts
expect redirect_url("https://example.com/a/b", "../c#part") == Url.parse("https://example.com/c")
expect redirect_url("https://example.com/a", "//other.example/b") == Url.parse("https://other.example/b")
expect same_origin("https://EXAMPLE.com:443/a", "https://example.com/b")
expect !same_origin("http://example.com/", "https://example.com/")

expect {
	request = Request.from_method(POST).with_body([1, 2]).with_headers([
		{ name: "Authorization", value: "secret" },
		{ name: "Cookie", value: "secret" },
		{ name: "Content-Type", value: "application/json" },
		{ name: "Connection", value: "X-Private" },
		{ name: "X-Private", value: "hop" },
		{ name: "X-Public", value: "kept" },
	])
	next = redirected_request(request, "https://a.example/", "https://b.example/", 302)
	Request.method(next) == GET and Request.body(next) == [] and Request.headers(next) == [{ name: "X-Public", value: "kept" }]
}

## Apply request defaults once, before redirect rewriting can remove body headers.
request_with_defaults : Request -> Request
request_with_defaults = |request| {
	headers = Request.headers(request)
	with_agent = if headers.any(|header| header.name.with_ascii_lowercased() == "user-agent") {
		headers
	} else {
		headers.append({ name: "User-Agent", value: "roc-basic-cli/0.28.1" })
	}
	resolved = if !Request.body(request).is_empty() and !headers.any(|header| header.name.with_ascii_lowercased() == "content-type") {
		with_agent.append({ name: "Content-Type", value: "text/plain" })
	} else {
		with_agent
	}
	request.with_headers(resolved)
}

expect {
	request = request_with_defaults(Request.from_method(GET))
	request.headers() == [{ name: "User-Agent", value: "roc-basic-cli/0.28.1" }]
}
expect {
	request = request_with_defaults(Request.from_method(POST).with_body([1]))
	request.headers().contains({ name: "Content-Type", value: "text/plain" })
}
expect {
	headers = [{ name: "uSeR-aGeNt", value: "my-cli" }, { name: "content-TYPE", value: "application/custom" }]
	request_with_defaults(Request.from_method(GET).with_headers(headers)).headers() == headers
}
