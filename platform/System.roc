## Inspect the native target and obtain opaque OS witnesses for platform-specific APIs.
##
## Call [`target!`](#System.target!) once to query the host target. Methods on the
## returned [Target] and its witnesses are pure. Witnesses have no public
## constructors or codecs; obtain one from [`target!`](#System.target!) and pass
## it to APIs that require a specific operating system or OS family.
System :: [].{

	## Opaque witness that the running host is Linux.
	Linux :: { proof : U8 }.{

		## Derive a [Unix] witness from a [Linux] witness.
		unix : Linux -> Unix
		unix = |_| Unix.{ proof: 0 }
	}

	## Opaque witness that the running host is macOS.
	MacOS :: { proof : U8 }.{

		## Derive a [Unix] witness from a [MacOS] witness.
		unix : MacOS -> Unix
		unix = |_| Unix.{ proof: 0 }
	}

	## Opaque witness that the running host is Windows.
	Windows :: { proof : U8 }

	## Opaque witness that the running host supports Unix APIs.
	##
	## Derive one from a [Linux] or [MacOS] witness using `unix`.
	Unix :: { proof : U8 }

	## The CPU architecture of the native host.
	Architecture : [X64, Arm64]

	## The native host's CPU architecture and operating system, fixed by the
	## compiled host binary (independent of environment variables).
	Target :: {
		architecture : Architecture,
		operating_system : [Linux(Linux), MacOS(MacOS), Windows(Windows)],
	}.{

		## Return the host's CPU architecture.
		arch : Target -> Architecture
		arch = |target| target.architecture

		## Return the host's operating system along with its opaque witness.
		os : Target -> [Linux(Linux), MacOS(MacOS), Windows(Windows)]
		os = |target| target.operating_system
	}

	## Query the native host for its [Target] and operating-system witness.
	target! : () => Target
}
