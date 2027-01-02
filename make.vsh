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
		id:   'openssl'
		help: 'run the http1 TLS tests with the optional OpenSSL backend'
		flow: cmd('v', '-d', 'vix_openssl', 'test', 'src/http1/tls_test.v',
			'src/http1/tls_linux_test.v')
	)
	ctx.add_flow(
		id:   'check-md'
		help: 'check markdown code blocks and line lengths'
		flow: cmd('v', 'check-md', '.', '-hide-warnings')
	)
	ctx.add_flow(
		id:   'docs'
		help: 'fail if the API docs lose the root module'
		flow: docs
	)
	ctx.add_flow(
		id:   'check'
		help: 'the fast gate: no-thread-state, check-md, docs, fmt, vet, test'
		pre:  [
			imp.FlowDep{ id: 'no-thread-state' },
			imp.FlowDep{ id: 'check-md' },
			imp.FlowDep{ id: 'docs' },
			imp.FlowDep{ id: 'fmt' },
			imp.FlowDep{ id: 'vet' },
			imp.FlowDep{ id: 'test' },
		]
		flow: fn (_ imp.Flow) ! {}
	)
	ctx.add_flow(
		id:   'bench'
		help: 'run every benchmark: the benchmarks/ programs and the gated tests'
		flow: bench
	)
	ctx.add_flow(
		id:   'soak'
		help: 'run the 60 s fixed-rate soak, which gates the heap and the p99'
		flow: cmd('v', '-prod', 'run', 'benchmarks/soak.v', '--', '--seconds', '60')
	)
	ctx.default(['check'])
	ctx.flow()
}

fn cmd(args ...string) imp.FlowFn {
	return fn [args] (_ imp.Flow) ! {
		imp.system_args(args)!
	}
}

// bench_programs are the benchmark programs under `benchmarks/`: `module main`, public API
// only, each one the command an `E*` entry in `SPECIFICATION.md` cites. `soak` is not here:
// it runs for a minute and is its own flow.
const bench_programs = ['ctx', 'dispatch', 'middleware', 'links', 'scratch', 'e2e', 'rt_soak',
	'pool_loop', 'sse', 'jsondoc', 'jsonenc', 'html_render', 'clock', 'h2_e2e']

// bench_tests are the benchmarks of private internals. Each file lives in the module that
// owns the symbol it measures, so the `-path` mapping of the test flow is needed for the
// ones outside the root, and `VIX_BENCH` makes a plain `v test .` return without measuring.
const bench_tests = [
	'src/router_bench_test.v',
	'src/query_bench_test.v',
	'src/error_bench_test.v',
	'src/extract_bench_test.v',
	'src/json_bench_test.v',
	'src/multipart_bench_test.v',
	'src/hub/conn_bench_test.v',
	'src/adapter/kit/write_bench_test.v',
	'src/http1/parse_bench_test.v',
	'src/middleware/cors/cors_bench_test.v',
	'src/middleware/logger/logger_bench_test.v',
	'src/middleware/gzip/gzip_bench_test.v',
	'src/middleware/request_id/request_id_bench_test.v',
	'src/plugin/assets/assets_bench_test.v',
	'src/plugin/validate/validate_bench_test.v',
]

// bench runs every benchmark in the tree and stops at the first failure. The programs
// measure the public API; the gated tests measure a private symbol and print the heap
// numbers of their own loop through `-stats`.
fn bench(_ imp.Flow) ! {
	for name in bench_programs {
		imp.system_args(['v', '-prod', 'run', 'benchmarks/${name}.v'])!
	}
	os.setenv('VIX_BENCH', '1', true)
	for file in bench_tests {
		imp.system_args(['v', '-path', module_path, '-prod', '-stats', 'test', file])!
	}
}

// docs renders the API into `bin/docs` and fails when the root module's page is gone.
// The output directory is cleared first, so a page of a removed module is not left behind
// in the generated docs. `vix/alias.v` is `module vix` too and vdoc names a page after the
// module, so the alias overwrites `vix.md` unless `.vdocignore` excludes it; the anchors
// below are the cheap proof that the page is the root module's and not the alias's empty one.
fn docs(_ imp.Flow) ! {
	os.rmdir_all('bin/docs') or {}
	imp.system_args(['v', 'doc', '-m', '-f', 'md', '-o', 'bin/docs', '.'])!
	page := os.read_file('bin/docs/vix.md') or {
		return error('bin/docs/vix.md was not generated: ${err}')
	}
	for anchor in ['## Ctx', '## Request', '## Response', '## App.path_for'] {
		if !page.contains(anchor) {
			return error('bin/docs/vix.md has no `${anchor}`; the root module page is missing or its heading changed')
		}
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
