module http1

import net
import net.mbedtls
import os
import strconv
import time
import vix
import vix.socket_server

// The Linux-only half of the TLS tests: the default path installs kTLS for TLS
// 1.3, and VIX_NO_KTLS=1 forces the mbedTLS fallback on the same binary.

@[heap]
struct TlsLinuxApp {}

const tls_linux_cert = 'src/socket_server/testdata/tls_cert.pem'
const tls_linux_key = 'src/socket_server/testdata/tls_key.pem'

fn tls_linux_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn tls_linux_app() !&vix.App {
	app := vix.new(&TlsLinuxApp{})
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello linux tls')
		})!
		r.get('/big', fn (mut c vix.Ctx) ! {
			c.resp.text('x'.repeat(100 * 1024))
		})!
	})!
	return app
}

fn tls_linux_request(addr string, path string) !string {
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { return error('bad port') })
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   5 * time.second
		write_timeout:  5 * time.second
		alpn_protocols: ['http/1.1']
	})!
	conn.dial(host, port)!
	conn.write_string('GET ${path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	mut out := []u8{}
	for {
		mut buf := []u8{len: 16 * 1024}
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	conn.close() or {}
	return out.bytestr()
}

fn tls_linux_round_trip() ! {
	app := tls_linux_app()!
	opts := socket_server.Options{
		listen: socket_server.listen_for_test(tls_linux_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_linux_cert
			key:  tls_linux_key
		}
	}
	mut s := new_server(opts.resolved())
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	}
	done := chan string{cap: 1}
	worker := spawn fn [s, app, app_opts, done] () {
		mut msg := ''
		s.run(app, app_opts) or { msg = err.msg() }
		done <- msg
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	addr := s.bound_addr()
	hello := tls_linux_request(addr, '/hello')!
	assert hello.contains('hello linux tls'), hello
	big := tls_linux_request(addr, '/big')!
	assert big.len >= 100 * 1024, 'expected the large TLS response, got ${big.len} bytes'
	s.shutdown(2 * time.second)!
	message := <-done
	worker.wait()
	assert message == '', message
}

fn test_linux_ktls_tls13_round_trip() ! {
	os.unsetenv('VIX_NO_KTLS')
	tls_linux_round_trip()!
}

fn test_linux_no_ktls_env_falls_back_to_mbedtls() ! {
	os.setenv('VIX_NO_KTLS', '1', true)
	defer {
		os.unsetenv('VIX_NO_KTLS')
	}
	tls_linux_round_trip()!
}

fn test_linux_ktls_receives_multiple_records_in_one_read() ! {
	os.unsetenv('VIX_NO_KTLS')
	app := tls_linux_app()!
	opts := socket_server.Options{
		listen: socket_server.listen_for_test(tls_linux_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_linux_cert
			key:  tls_linux_key
		}
	}
	mut s := new_server(opts.resolved())
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	}
	done := chan string{cap: 1}
	worker := spawn fn [s, app, app_opts, done] () {
		mut msg := ''
		s.run(app, app_opts) or { msg = err.msg() }
		done <- msg
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	addr := s.bound_addr()
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { return error('bad port') })
	// Write two separate TLS records back to back before reading a response, so
	// the server's kTLS receive path must decrypt both when one recv spans them.
	for _ in 0 .. 8 {
		mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
			validate:       false
			read_timeout:   5 * time.second
			write_timeout:  5 * time.second
			alpn_protocols: ['http/1.1']
		})!
		conn.dial(host, port)!
		conn.write_string('GET /hello HTTP/1.1\r\nHost: x\r\n\r\n')!
		conn.write_string('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
		mut out := []u8{}
		mut buf := []u8{len: 4096}
		for {
			n := conn.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			out << buf[..n]
		}
		conn.close() or {}
		text := out.bytestr()
		assert text.count('hello linux tls') == 2, text
	}
	s.shutdown(2 * time.second)!
	message := <-done
	worker.wait()
	assert message == '', message
}

fn tls_linux_stat(name string) u64 {
	// `/proc/net/tls_stat` is a procfs file with no seekable size, so read it
	// through a pipe rather than `os.read_file`, which calls fseek.
	res := os.exec(['cat', '/proc/net/tls_stat'])
	if res.exit_code != 0 {
		return 0
	}
	for line in res.output.split_into_lines() {
		parts := line.fields()
		if parts.len >= 2 && parts[0] == name {
			return strconv.parse_uint(parts[1], 10, 64) or { 0 }
		}
	}
	return 0
}

// tls_linux_kernel_takes_key_updates reports whether kTLS can move a socket to
// a second key: the kernel's tls module is available and the kernel is 6.14 or
// later, the first version that accepts a new key on an established socket.
fn tls_linux_kernel_takes_key_updates() bool {
	if !os.exists('/proc/net/tls_stat') {
		return false
	}
	parts := os.uname().release.split('.')
	if parts.len < 2 {
		return false
	}
	major := strconv.parse_int(parts[0], 10, 32) or { return false }
	minor := strconv.parse_int(parts[1], 10, 32) or { return false }
	return major > 6 || (major == 6 && minor >= 14)
}

fn tls_linux_key_update_run(openssl string, addr string, command string) (string, int) {
	mut p := os.new_process(openssl)
	p.set_args(['s_client', '-connect', addr, '-servername', 'localhost', '-tls1_3', '-alpn', 'http/1.1'])
	p.set_redirect_stdio_merged()
	p.run()
	mut out := ''
	for i, input in [
		'GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n',
		'${command}\n',
		'GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
	] {
		p.stdin_write(input)
		marker := if i == 1 { 'KEYUPDATE' } else { 'hello linux tls' }
		want := if i == 2 { 2 } else { 1 }
		deadline := time.sys_mono_now() + u64(5 * time.second)
		for out.count(marker) < want {
			chunk := p.stdout_read()
			if chunk.len > 0 {
				out += chunk.replace('\r', '')
				continue
			}
			if !p.is_alive() || time.sys_mono_now() >= deadline {
				break
			}
			time.sleep(5 * time.millisecond)
		}
	}
	out += p.stdout_slurp().replace('\r', '')
	p.wait()
	code := p.code
	p.close()
	return out, code
}

fn test_linux_ktls_tls13_key_update_rekey() ! {
	$if vix_openssl ? {
		return
	}
	os.unsetenv('VIX_NO_KTLS')
	openssl := os.find_abs_path_of_executable('openssl') or { return }
	if !tls_linux_kernel_takes_key_updates() {
		return
	}
	app := tls_linux_app()!
	opts := socket_server.Options{
		listen: socket_server.listen_for_test(tls_linux_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_linux_cert
			key:  tls_linux_key
		}
	}
	mut s := new_server(opts.resolved())
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	}
	done := chan string{cap: 1}
	worker := spawn fn [s, app, app_opts, done] () {
		mut msg := ''
		s.run(app, app_opts) or { msg = err.msg() }
		done <- msg
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	addr := s.bound_addr()
	rx_before := tls_linux_stat('TlsRxRekeyOk')
	tx_before := tls_linux_stat('TlsTxRekeyOk')
	rx_err_before := tls_linux_stat('TlsRxRekeyError')
	tx_err_before := tls_linux_stat('TlsTxRekeyError')
	// `k` sends a KeyUpdate with request_update=0: the server must rekey RX.
	out_k, code_k := tls_linux_key_update_run(openssl, addr, 'k')
	assert code_k == 0, out_k
	assert out_k.contains('hello linux tls'), out_k
	// `K` also sets request_update=1: the server must rekey both RX and TX.
	out_K, code_K := tls_linux_key_update_run(openssl, addr, 'K')
	assert code_K == 0, out_K
	assert out_K.contains('hello linux tls'), out_K
	rx_after := tls_linux_stat('TlsRxRekeyOk')
	tx_after := tls_linux_stat('TlsTxRekeyOk')
	assert rx_after >= rx_before + 2, 'expected two kTLS RX rekeys, got ${rx_after - rx_before}'
	assert tx_after >= tx_before + 1, 'expected one kTLS TX rekey, got ${tx_after - tx_before}'
	assert tls_linux_stat('TlsRxRekeyError') == rx_err_before, 'kTLS RX rekey failed'
	assert tls_linux_stat('TlsTxRekeyError') == tx_err_before, 'kTLS TX rekey failed'
	s.shutdown(2 * time.second)!
	message := <-done
	worker.wait()
	assert message == '', message
}
