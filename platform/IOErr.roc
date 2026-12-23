## An I/O error returned by platform operations.
##
## - `AddrInUse` - A socket address is already bound.
## - `AddrNotAvailable` - The requested socket address does not exist or is not local.
## - `AlreadyExists` - An entity already exists, typically a file or directory.
## - `BrokenPipe` - The write failed because the receiving end of a pipe or socket closed.
## - `ConnectionRefused` - The remote host refused the connection.
## - `ConnectionReset` - The remote host reset the connection.
## - `Interrupted` - The OS call was interrupted and can typically be retried.
## - `IsADirectory` - A filesystem operation expected a non-directory path.
## - `NotFound` - The target entity was not found, typically a file or directory.
## - `NotADirectory` - A filesystem operation expected a directory path.
## - `Other(Str)` - An error that does not match another variant, carrying the host error message.
## - `OutOfMemory` - Memory allocation failed during the operation.
## - `PermissionDenied` - The process lacked privileges to complete the operation.
## - `TimedOut` - The operation did not finish before its deadline.
## - `Unsupported` - The operation is not supported on this platform.
IOErr := [
	AddrInUse,
	AddrNotAvailable,
	AlreadyExists,
	BrokenPipe,
	ConnectionRefused,
	ConnectionReset,
	Interrupted,
	IsADirectory,
	NotFound,
	NotADirectory,
	Other(Str),
	OutOfMemory,
	PermissionDenied,
	TimedOut,
	Unsupported,
].{

	## Compare two I/O errors for equality (`==` and `!=`).
	is_eq : _

	## Format an I/O error as a short lowercase message, returning the inner
	## message unchanged for `Other`.
	to_str : IOErr -> Str
	to_str = |err|
		match err {
			AddrInUse => "address is already in use"
			AddrNotAvailable => "address is not available"
			AlreadyExists => "entity already exists"
			BrokenPipe => "pipe is closed"
			ConnectionRefused => "connection was refused"
			ConnectionReset => "connection was reset"
			Interrupted => "operation was interrupted"
			IsADirectory => "expected a non-directory path, but found a directory"
			NotFound => "entity was not found"
			NotADirectory => "expected a directory, but found a non-directory path"
			Other(message) => message
			OutOfMemory => "operation could not allocate enough memory"
			PermissionDenied => "permission denied"
			TimedOut => "operation timed out"
			Unsupported => "operation is unsupported"
		}
}

expect IOErr.to_str(NotFound) == "entity was not found"
expect IOErr.to_str(Other("device unavailable")) == "device unavailable"

expect {
	result : Try({}, [FileErr(IOErr)])
	result = Err(FileErr(NotFound))
	result == Err(FileErr(NotFound))
}
expect {
	result : Try({}, [TcpErr(IOErr)])
	result = Err(TcpErr(TimedOut))
	result != Err(TcpErr(ConnectionReset))
}
expect {
	left : IOErr
	left = Other("a")
	left != Other("b")
}
