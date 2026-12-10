module fast

import net
import vix.hub

// hub_fd is the compile-time bridge: a `ConnWrap` must satisfy `hub.Conn`, which
// is what a handler attaches to the reactor after it takes the connection away.
fn hub_fd(c hub.Conn) int {
	return c.fd()
}

fn test_conn_wrap_reports_the_descriptor() {
	mut c := &ConnWrap{
		conn: net.TcpConn{
			handle: 42
		}
	}
	assert hub_fd(c) == 42
}
