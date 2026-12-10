## Create, inspect, and clean up a small directory tree.
app [main!] { pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import pf.OsStr
import pf.Stdout
import pf.Path

main! : List(OsStr) => Try({}, _)
main! = |_args| {
	# Best-effort cleanup from a previous interrupted run.
	workspace : Path
	workspace = "demo-workspace"

	workspace.delete_all!() ?? {}

	workspace.create_dir!()?

	# `create_all!` also creates any missing parent directories.
	components : Path
	components = "demo-workspace/src/components"

	components.create_all!()?

	assets : Path
	assets = "demo-workspace/assets"

	assets.create_dir!()?

	paths = workspace.list!()?

	displayed = paths.map(|path| path.display())

	expect paths.len() == 2
	expect displayed.contains("demo-workspace/src")
	expect displayed.contains("demo-workspace/assets")

	Stdout.line!("Workspace entries: ${Str.join_with(displayed, ", ")}")?

	# Remove the directory and everything inside it.
	workspace.delete_all!()?

	Stdout.line!("Workspace cleaned up.")?

	Ok({})
}
