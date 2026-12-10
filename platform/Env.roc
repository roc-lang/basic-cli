import Host
import IOErr
import OsStr
import Path

## Read and modify the process environment while preserving native OS strings.
##
## Variable names and values use [OsStr] because OS environment strings are not
## required to be valid Unicode. Use [`var_str!`](#Env.var_str!) when you need a
## UTF-8 `Str`. Filesystem paths use the byte-preserving [Path] type.
##
## ```roc
## path_value = Env.var_str!("PATH")?
## Stdout.line!("PATH: ${path_value}")?
## ```
Env :: [].{

	## Return all environment variables as native name/value pairs.
	##
	## Native non-Unicode values are preserved. Iteration order is unspecified
	## and may differ between calls or operating systems.
	dict! : () => List((OsStr, OsStr))
	dict! = ||
		List.map(Host.env_dict!(), |(name, value)| (OsStr.from_raw(name), OsStr.from_raw(value)))

	## Read an environment variable as a native [OsStr].
	##
	## Returns `Err(VarNotFound(name))` if the variable is not set, or
	## `Err(EnvErr(err))` if `name` is empty, contains NUL or `=`, or uses an
	## encoding from another operating system.
	var! : OsStr => Try(OsStr, [VarNotFound(OsStr), EnvErr(IOErr)])
	var! = |name|
		match Host.env_var!(OsStr.to_raw(name)) {
			Ok(raw) => Ok(OsStr.from_raw(raw))
			Err(VarNotFound(raw_name)) => Err(VarNotFound(OsStr.from_raw(raw_name)))
			Err(EnvErr(err)) => Err(EnvErr(err))
		}

	## Read an environment variable as a UTF-8 `Str`.
	##
	## Returns `Err(InvalidStr(index))` with the index of the first invalid byte
	## or UTF-16 code unit if the value is not valid Unicode.
	var_str! : OsStr => Try(Str, [VarNotFound(OsStr), EnvErr(IOErr), InvalidStr(U64)])
	var_str! = |name|
		var!(name)?.to_str_try()

	## Read the [current working directory](https://en.wikipedia.org/wiki/Working_directory)
	## of this process.
	##
	## Returns `Err(CwdUnavailable)` if the directory cannot be determined (for
	## example, if it was deleted or is inaccessible).
	cwd! : () => Try(Path.Path, [CwdUnavailable])
	cwd! = ||
		match Host.env_cwd!() {
			Ok(raw) => Ok(Path.from_raw(raw))
			# Hosted error rows are closed by design; rebuilding the tag gives app
			# authors an open row, as `get! = Env.cwd!` then `get!()?` needs
			# (`tests/error-rows.roc`).
			Err(CwdUnavailable) => Err(CwdUnavailable)
		}

	## Change the process current working directory.
	##
	## Returns `Err(InvalidCwd(err))` when the path cannot be used as a working
	## directory. The process-wide change remains in effect until changed again.
	set_cwd! : Path.Path => Try({}, [InvalidCwd(IOErr)])
	set_cwd! = |path|
		Host.env_set_cwd!(Path.to_raw(path))
			.map_err(|err| InvalidCwd(err))

	## Return the path to the currently running executable.
	##
	## Returns `Err(ExePathUnavailable)` if the path cannot be determined.
	exe_path! : () => Try(Path.Path, [ExePathUnavailable])
	exe_path! = ||
		match Host.env_exe_path!() {
			Ok(raw) => Ok(Path.from_raw(raw))
			# Hosted error rows are closed by design; rebuilding the tag gives app
			# authors an open row, as `get! = Env.exe_path!` then `get!()?` needs
			# (`tests/error-rows.roc`).
			Err(ExePathUnavailable) => Err(ExePathUnavailable)
		}

	## Return the program name supplied by the launcher as `argv[0]`.
	##
	## This is conventionally the executable name or path, though launchers may
	## pass another value. Unlike [`exe_path!`](#Env.exe_path!), it returns an
	## [OsStr] preserving the raw value without treating it as a path. Returns
	## `Err(ProgramNameUnavailable)` if the process started with no arguments.
	program_name! : () => Try(OsStr, [ProgramNameUnavailable])
	program_name! = ||
		match Host.env_program_name!() {
			Ok(raw) => Ok(OsStr.from_raw(raw))
			# Hosted error rows are closed by design; rebuilding the tag gives app
			# authors an open row, as `get! = Env.program_name!` then `get!()?` needs
			# (`tests/error-rows.roc`).
			Err(ProgramNameUnavailable) => Err(ProgramNameUnavailable)
		}

	## Atomically create a private directory in [`temp_dir!`](#Env.temp_dir!)
	## with the prefix `"roc-"`.
	##
	## The caller owns cleanup. On Unix, the directory has mode `0700`.
	create_temp_dir! : () => Try(Path.Path, [TempDirErr(IOErr)])
	create_temp_dir! = || create_temp_dir_with_prefix!("roc-")

	## Atomically create a private temporary directory in [`temp_dir!`](#Env.temp_dir!)
	## with a filename prefix.
	##
	## The caller owns cleanup. Prefixes cannot contain `/`, `\`, `:`, or NUL,
	## and cannot be `.` or `..`. On Unix, the directory has mode `0700`.
	create_temp_dir_with_prefix! : Str => Try(Path.Path, [TempDirErr(IOErr)])
	create_temp_dir_with_prefix! = |prefix| create_temp_dir_in!(temp_dir!(), prefix)

	## Atomically create a private temporary directory under an existing parent
	## directory with a filename prefix.
	##
	## The caller owns cleanup. Prefixes cannot contain `/`, `\`, `:`, or NUL,
	## and cannot be `.` or `..`. On Unix, the directory has mode `0700`.
	create_temp_dir_in! : Path.Path, Str => Try(Path.Path, [TempDirErr(IOErr)])
	create_temp_dir_in! = |parent, prefix|
		Host.env_create_temp_dir!(Path.to_raw(parent), prefix).map_ok(Path.from_raw).map_err(|err| TempDirErr(err))

	## Run a callback with a private directory and delete the directory afterward.
	## Cleanup is attempted after callback success and failure. If both fail, both errors are returned.
	##
	## ```roc
	## Env.with_temp_dir!(|directory| {
	## 	file = Path.join(directory, "result.txt")
	## 	Path.write_utf8!(file, "temporary data")?
	## 	Path.read_utf8!(file)
	## })?
	## ```
	with_temp_dir! : (Path.Path => Try(a, err)) => Try(a, [TempDirErr(IOErr), CallbackErr(err), CleanupErr(IOErr, Path.Path), CallbackAndCleanupErr(err, IOErr, Path.Path)])
	with_temp_dir! = |callback!| {
		path = create_temp_dir!()?
		result = callback!(path)
		cleanup = Path.delete_all!(path)
		match (result, cleanup) {
			(Ok(value), Ok(_)) => Ok(value)
			(Err(err), Ok(_)) => Err(CallbackErr(err))
			(Ok(_), Err(PathErr(err, failed_path))) => Err(CleanupErr(err, failed_path))
			(Err(callback_err), Err(PathErr(err, failed_path))) => Err(CallbackAndCleanupErr(callback_err, err, failed_path))
		}
	}

	## Return the system's default directory for temporary files.
	temp_dir! : () => Path.Path
	temp_dir! = || Path.from_raw(Host.env_temp_dir!())
}
