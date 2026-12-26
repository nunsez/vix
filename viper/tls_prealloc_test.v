// vtest vflags: -prealloc
module viper

import net
import net.mbedtls
import strconv
import time
import vix
import vix.rt

// The `-prealloc` half of TLS: the session and its read-ahead buffer live on the
// ordinary heap, not in a request arena, and takeover moves ownership out of the
// loop without freeing the session twice.

@[heap]
struct TlsPreApp {}

const tls_pre_cert_path = 'viper/testdata/tls_cert.pem'
const tls_pre_key_path = 'viper/testdata/tls_key.pem'

fn tls_pre_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn tls_pre_app() !&vix.App {
	app := vix.new(&TlsPreApp{})
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn [app] (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('prealloc tls')
		})!
		r.get('/take', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'.bytes())!
		})!
		r.get('/detach', fn [app] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			rt.serve(app, conn, fn (mut conn vix.Conn) ! {
				conn.write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nrt'.bytes())!
			}) or {
				conn.close() or {}
				return err
			}
		})!
	})!
	return app
}

struct TlsPreClient {
mut:
	conn &mbedtls.SSLConn
	buf  []u8
}

fn tls_pre_dial(addr string) !TlsPreClient {
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { return error('bad port') })
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   2 * time.second
		write_timeout:  2 * time.second
		alpn_protocols: ['http/1.1']
	})!
	conn.dial(host, port)!
	return TlsPreClient{
		conn: conn
	}
}

fn (mut c TlsPreClient) send(text string) ! {
	c.conn.write_string(text)!
}

fn (mut c TlsPreClient) read_until_close() string {
	for {
		mut buf := []u8{len: 4096}
		n := c.conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		c.buf << buf[..n]
	}
	out := c.buf.bytestr()
	c.buf.clear()
	return out
}

fn test_tls_under_prealloc() ! {
	app := tls_pre_app()!
	mut s := &Server{
		opts: Options{
			addr:     tls_pre_addr()!
			tls_cert: tls_pre_cert_path
			tls_key:  tls_pre_key_path
		}.resolved()
	}
	addr := s.opts.addr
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
	mut c := tls_pre_dial(addr)!
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	resp := c.read_until_close()
	c.conn.close() or {}
	assert resp.contains('prealloc tls'), resp
	mut t := tls_pre_dial(addr)!
	t.send('GET /take HTTP/1.1\r\nHost: x\r\n\r\n')!
	taken := t.read_until_close()
	t.conn.close() or {}
	assert taken.ends_with('ok'), taken
	mut d := tls_pre_dial(addr)!
	d.send('GET /detach HTTP/1.1\r\nHost: x\r\n\r\n')!
	detached := d.read_until_close()
	d.conn.close() or {}
	assert detached.ends_with('rt'), detached
	s.shutdown(2 * time.second)!
	message := <-done
	worker.wait()
	assert message == '', message
}
