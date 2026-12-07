#!/usr/bin/env -S v run

import os
import x.imp

const module_path = '${os.dir(@VMODROOT)}|@vlib'

fn main() {
	os.chdir(@VMODROOT) or {
		eprintln('cannot enter ${@VMODROOT}: ${err}')
		exit(1)
	}
	mut ctx := imp.new()
	ctx.add_flow(
		id:   'fmt'
		help: 'fail if anything is unformatted'
		flow: cmd('v', 'fmt', '-verify', '.')
	)
	ctx.add_flow(
		id:   'vet'
		help: 'vet the whole module, warnings are errors'
		flow: cmd('v', 'vet', '-W', '.')
	)
	ctx.add_flow(
		id:   'test'
		help: 'run the root and the subpackage tests'
		flow: cmd('v', '-path', module_path, 'test', '.')
	)
	ctx.add_flow(
		id:   'check-md'
		help: 'check markdown code blocks and line lengths'
		flow: cmd('v', 'check-md', '.', '-hide-warnings')
	)
	ctx.add_flow(
		id:   'check'
		help: 'the fast gate: check-md, fmt, vet, test'
		pre:  [
			imp.FlowDep{ id: 'check-md' },
			imp.FlowDep{ id: 'fmt' },
			imp.FlowDep{ id: 'vet' },
			imp.FlowDep{ id: 'test' },
		]
		flow: fn (_ imp.Flow) ! {}
	)
	ctx.default(['check'])
	ctx.flow()
}

fn cmd(args ...string) imp.FlowFn {
	return fn [args] (_ imp.Flow) ! {
		imp.system_args(args)!
	}
}
