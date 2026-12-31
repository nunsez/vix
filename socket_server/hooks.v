module socket_server

import strconv
import sync.stdatomic
import time

$if test {
	// listen_for_test builds a one-address listener list from a host:port string,
	// so tests that already speak addresses stay readable.
	pub fn listen_for_test(addr string) []Address {
		host := addr.all_before_last(':')
		port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { return []Address{} })
		return [tcp(host, port)]
	}

	struct TestFactory {}

	fn (f TestFactory) new_worker(opts Options, body_buffer_max int) voidptr {
		_ = opts
		_ = body_buffer_max
		return unsafe { nil }
	}

	fn (f TestFactory) new_connection(worker voidptr, mut c Connection, alpn string) !Protocol {
		_ = worker
		_ = c
		_ = alpn
		return error('no protocol in a transport unit test')
	}

	fn (f TestFactory) free_worker(worker voidptr) {
		_ = worker
	}

	fn (f TestFactory) refuse(fd int, opts Options) {
		_ = opts
		close_fd(fd)
	}

	fn make_test_worker() &Worker {
		s := &Server{
			opts:    Options{}.resolved()
			factory: TestFactory{}
		}
		return &Worker{
			srv:       s
			read_pool: new_byte_pool()
			out_pool:  new_byte_pool()
		}
	}

	// TestConnSnapshot is the transport state a test reads from a live connection.
	pub struct TestConnSnapshot {
	pub:
		id        u64
		read_held bool
		out_held  bool
		read_len  int
		out_len   int
		filled    int
		sent      int
		proto_ptr voidptr
	}

	// test_stopping returns the server's stopping flag.
	pub fn (s &Server) test_stopping() u64 {
		return stdatomic.load_u64(&s.stopping)
	}

	// test_workers_len returns the number of worker loops the server started.
	pub fn (s &Server) test_workers_len() int {
		return s.workers.len
	}

	// test_server_listener_fd returns the first shared listener descriptor.
	pub fn (s &Server) test_server_listener_fd() int {
		if s.shared_listeners.len == 0 {
			return -1
		}
		return s.shared_listeners[0].fd
	}

	// test_worker_listener_fd returns one worker's first listener descriptor.
	pub fn (s &Server) test_worker_listener_fd(i int) int {
		if i < 0 || i >= s.workers.len || s.workers[i].listeners.len == 0 {
			return -1
		}
		return s.workers[i].listeners[0].fd
	}

	// test_worker_made returns how many connection objects one worker allocated.
	pub fn (s &Server) test_worker_made(i int) int {
		return s.workers[i].made
	}

	// test_worker_proto_worker returns the protocol's per-loop state pointer.
	pub fn (s &Server) test_worker_proto_worker(i int) voidptr {
		return s.workers[i].proto_worker
	}

	// test_worker_incoming_len returns how many accepted descriptors wait in the
	// fallback queue.
	pub fn (s &Server) test_worker_incoming_len(i int) int {
		w := s.workers[i]
		if w.incoming_off >= w.incoming.len {
			return 0
		}
		return w.incoming.len - w.incoming_off
	}

	// test_worker_conns returns snapshots of one worker's live connections.
	pub fn (s &Server) test_worker_conns(i int) []TestConnSnapshot {
		w := s.workers[i]
		mut out := []TestConnSnapshot{cap: w.conns.len}
		for id in w.conns.keys() {
			c := w.conns[id] or { continue }
			out << TestConnSnapshot{
				id:        c.id
				read_held: c.read_held
				out_held:  c.out_held
				read_len:  c.read.len
				out_len:   c.out.len
				filled:    c.filled
				sent:      c.sent
				proto_ptr: c.proto.state_ptr()
			}
		}
		return out
	}

	// test_next_accept_backoff exposes the accept backoff schedule.
	pub fn test_next_accept_backoff(d time.Duration) time.Duration {
		return next_accept_backoff(d)
	}
}
