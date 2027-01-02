module vix

// TrustedNet is one parsed entry of `Options.trusted_proxy`: a network and the
// prefix length that bounds it. IPv4 is stored in the first four bytes of the
// same 16-byte array an IPv6 address uses, so one comparison serves both
// families and a rule costs 20 bytes with no allocation.
//
// The core parses this itself instead of using `net.subnet`, because `vix` never
// imports `net`: the adapter owns the socket, and the core owns the decision.
struct TrustedNet {
	family AddrFamily
	bytes  [16]u8
	prefix u8
}

// AddrFamily is the wire form of an address. `TrustedNet.contains` compares it
// before the bytes, so an IPv6 rule never matches an IPv4 peer that happens to
// share its low bytes.
enum AddrFamily {
	v4
	v6
}

// NetAddr is one parsed address in the same layout `TrustedNet` uses.
struct NetAddr {
	family AddrFamily
	bytes  [16]u8
}

// parse_trusted compiles the CIDR list of `Options.trusted_proxy`. The whole
// list is parsed when it is configured, so a typo is an error at startup rather
// than a silent "this proxy is not trusted" on every request.
fn parse_trusted(list []string) ![]TrustedNet {
	mut out := []TrustedNet{cap: list.len}
	for entry in list {
		out << parse_cidr(entry)!
	}
	return out
}

// parse_cidr parses `10.0.0.0/8` or `2001:db8::/32`. A bare address without a
// prefix is refused: `/32` and `/128` say what they mean, and a missing prefix
// is far more often a typo than an intent.
fn parse_cidr(entry string) !TrustedNet {
	slash := entry.index_u8(`/`)
	if slash <= 0 || slash == entry.len - 1 {
		return error('vix: trusted_proxy entry "${entry}" is not a CIDR')
	}
	addr := parse_ip(entry[..slash])!
	prefix := parse_prefix(entry[slash + 1..])!
	limit := if addr.family == .v4 { 32 } else { 128 }
	if int(prefix) > limit {
		return error('vix: trusted_proxy entry "${entry}" has a prefix over ${limit}')
	}
	return TrustedNet{
		family: addr.family
		bytes:  addr.bytes
		prefix: prefix
	}
}

// parse_prefix parses the digits after the slash. A sign, a space or an empty
// run is refused, so `10.0.0.0/+8` cannot become a prefix of 8.
fn parse_prefix(s string) !u8 {
	if s == '' || s.len > 3 {
		return error('vix: trusted_proxy prefix "${s}" is not a number')
	}
	mut n := 0
	for ch in s {
		if ch < `0` || ch > `9` {
			return error('vix: trusted_proxy prefix "${s}" is not a number')
		}
		n = n * 10 + int(ch - `0`)
	}
	if n > 128 {
		return error('vix: trusted_proxy prefix "${s}" is over 128')
	}
	return u8(n)
}

// parse_ip parses an address literal of either family. An IPv4-mapped IPv6
// address (`::ffff:10.0.0.1`) is reduced to IPv4, because a dual-stack listener
// reports an IPv4 peer that way and a rule written as IPv4 has to match it.
fn parse_ip(s string) !NetAddr {
	if s.contains(':') {
		return unmap_ipv4(parse_ip6(s)!)
	}
	return parse_ip4(s)!
}

// parse_ip4 parses a dotted quad. A part with a leading zero and more than one
// digit is refused: `010` is octal to some parsers and decimal to others, and a
// header value that two parsers read differently is a smuggling vector.
fn parse_ip4(s string) !NetAddr {
	parts := s.split('.')
	if parts.len != 4 {
		return error('vix: "${s}" is not an IPv4 address')
	}
	mut bytes := [16]u8{}
	for i, part in parts {
		bytes[i] = parse_octet(part)!
	}
	return NetAddr{
		family: .v4
		bytes:  bytes
	}
}

// parse_octet parses one decimal byte of an IPv4 address.
fn parse_octet(s string) !u8 {
	if s == '' || s.len > 3 {
		return error('vix: "${s}" is not an IPv4 octet')
	}
	if s.len > 1 && s[0] == `0` {
		return error('vix: "${s}" is not an IPv4 octet')
	}
	mut n := 0
	for ch in s {
		if ch < `0` || ch > `9` {
			return error('vix: "${s}" is not an IPv4 octet')
		}
		n = n * 10 + int(ch - `0`)
	}
	if n > 255 {
		return error('vix: "${s}" is not an IPv4 octet')
	}
	return u8(n)
}

// parse_ip6 parses an IPv6 address, with at most one `::` and an optional
// embedded IPv4 in the last group. Eight groups are required when there is no
// `::`, and at most seven when there is, because `::` stands for at least one.
fn parse_ip6(s string) !NetAddr {
	mut head := []u16{}
	mut tail := []u16{}
	sides := s.split('::')
	if sides.len > 2 {
		return error('vix: "${s}" has more than one "::"')
	}
	if sides.len == 2 {
		head = ip6_side(sides[0], false)!
		tail = ip6_side(sides[1], true)!
		if head.len + tail.len > 7 {
			return error('vix: "${s}" has too many groups for "::"')
		}
	} else {
		head = ip6_side(s, true)!
		if head.len != 8 {
			return error('vix: "${s}" is not an IPv6 address')
		}
	}
	mut bytes := [16]u8{}
	for i, group in head {
		bytes[i * 2] = u8(group >> 8)
		bytes[i * 2 + 1] = u8(group & 0xff)
	}
	mut at := 16 - tail.len * 2
	for group in tail {
		bytes[at] = u8(group >> 8)
		bytes[at + 1] = u8(group & 0xff)
		at += 2
	}
	return NetAddr{
		family: .v6
		bytes:  bytes
	}
}

// ip6_side parses the colon-separated groups of one side of `::`. `allow_v4`
// admits an embedded dotted quad in the last group, which is legal at the end of
// an address and nowhere else.
fn ip6_side(side string, allow_v4 bool) ![]u16 {
	mut out := []u16{}
	if side == '' {
		return out
	}
	parts := side.split(':')
	for i, part in parts {
		if part == '' {
			return error('vix: "${side}" has an empty group')
		}
		if part.contains('.') {
			if !allow_v4 || i != parts.len - 1 {
				return error('vix: "${side}" has an embedded IPv4 in the wrong place')
			}
			addr := parse_ip4(part)!
			out << (u16(addr.bytes[0]) << 8) | u16(addr.bytes[1])
			out << (u16(addr.bytes[2]) << 8) | u16(addr.bytes[3])
			continue
		}
		if part.len > 4 {
			return error('vix: "${side}" has a group over four digits')
		}
		out << hex_u16(part)!
	}
	return out
}

// hex_u16 parses one group of an IPv6 address.
fn hex_u16(s string) !u16 {
	mut value := u16(0)
	for ch in s {
		mut digit := 0
		if ch >= `0` && ch <= `9` {
			digit = int(ch - `0`)
		} else if ch >= `a` && ch <= `f` {
			digit = int(ch - `a`) + 10
		} else if ch >= `A` && ch <= `F` {
			digit = int(ch - `A`) + 10
		} else {
			return error('vix: "${s}" is not a hexadecimal group')
		}
		value = (value << 4) | u16(digit)
	}
	return value
}

// unmap_ipv4 reduces `::ffff:a.b.c.d` to the IPv4 address it carries. Every
// other address is returned unchanged.
fn unmap_ipv4(addr NetAddr) NetAddr {
	for i in 0 .. 10 {
		if addr.bytes[i] != 0 {
			return addr
		}
	}
	if addr.bytes[10] != 0xff || addr.bytes[11] != 0xff {
		return addr
	}
	mut bytes := [16]u8{}
	for i in 0 .. 4 {
		bytes[i] = addr.bytes[12 + i]
	}
	return NetAddr{
		family: .v4
		bytes:  bytes
	}
}

// contains reports whether `addr` belongs to the network. A prefix that is not a
// multiple of eight masks the last byte it covers, so `10.0.0.0/12` matches
// `10.16.1.1` and not `10.32.1.1`.
fn (n &TrustedNet) contains(addr NetAddr) bool {
	if addr.family != n.family {
		return false
	}
	full := int(n.prefix) / 8
	for i in 0 .. full {
		if addr.bytes[i] != n.bytes[i] {
			return false
		}
	}
	rest := int(n.prefix) % 8
	if rest == 0 {
		return true
	}
	mask := u8(0xff << (8 - rest))
	return (addr.bytes[full] & mask) == (n.bytes[full] & mask)
}

// trusts reports whether the peer is one of the proxies the deployment named.
// A peer the core cannot parse is not trusted, so a malformed forwarding header
// can never promote an unknown hop into one.
fn (a &App) trusts(peer string) bool {
	if a.trusted.len == 0 {
		return false
	}
	addr := parse_ip(peer) or { return false }
	for net in a.trusted {
		if net.contains(addr) {
			return true
		}
	}
	return false
}
