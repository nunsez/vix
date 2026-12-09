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
		id:   'no-thread-state'
		help: 'fail if a source declares thread-local or process-global state'
		flow: no_thread_state
	)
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
		help: 'the fast gate: no-thread-state, check-md, fmt, vet, test'
		pre:  [
			imp.FlowDep{ id: 'no-thread-state' },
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

// thread_state_markers are the ways a V source declares state that is not owned by
// a request or an application value: `__global` is thread-local unless
// `-enable-globals` is passed, and `@[thread_local]` is the same shortcut spelled
// out. Request behaviour must not key on thread identity, because a future M:N
// scheduler may move a request to another thread (D65). The scan is textual, not a
// parse: all three markers are spelled the same way everywhere.
const thread_state_markers = ['__global', '@[thread_local]', '-enable-globals']

// no_thread_state fails when a `.v` file in the tree declares thread-local or
// process-global state. Dot directories are skipped, so `.git` and the editor
// state under it are not read.
fn no_thread_state(_ imp.Flow) ! {
	mut offenders := []string{}
	for path in os.walk_ext(@VMODROOT, '.v') {
		text := os.read_file(path) or { continue }
		for marker in thread_state_markers {
			if text.contains(marker) {
				offenders << '${path}: ${marker}'
			}
		}
	}
	if offenders.len > 0 {
		eprintln(offenders.join('\n'))
		return error('${offenders.len} thread-local or global declaration(s) in the tree; request state belongs to a request or an application value (D65)')
	}
}
