module socket_server

// Tcp is a TCP listener address. An empty host binds the IPv4 wildcard and a
// zero port asks the kernel for an ephemeral port.
pub struct Tcp {
pub:
	host string
	port int
}

// Unix is a Unix domain stream listener address.
pub struct Unix {
pub:
	path string
}

// Address is one listener address of the socket transport.
pub type Address = Tcp | Unix

// tcp returns a TCP listener address.
pub fn tcp(host string, port int) Address {
	return Tcp{
		host: host
		port: port
	}
}

// unix returns a Unix domain stream listener address.
pub fn unix(path string) Address {
	return Unix{
		path: path
	}
}
