module vix

import time

// The CIDR parser and the forwarding-header walk are pure, so they are tested
// directly; `client_ip` is tested through the context, because the trust decision
// is the part that must not be got wrong.

fn test_parse_ip4() {
	valid := {
		'0.0.0.0':         [u8(0), 0, 0, 0]
		'127.0.0.1':       [u8(127), 0, 0, 1]
		'10.16.1.255':     [u8(10), 16, 1, 255]
		'255.255.255.255': [u8(255), 255, 255, 255]
	}
	for text, want in valid {
		addr := parse_ip(text) or { panic('${text} should parse: ${err}') }
		assert addr.family == .v4, '${text} is IPv4'
		for i in 0 .. 4 {
			assert addr.bytes[i] == want[i], '${text} byte ${i}'
		}
	}
	invalid := ['', '1.2.3', '1.2.3.4.5', '1.2.3.256', '1.2.3.-1', '1.2.3.+4', '01.2.3.4', '1.2.3.4 ',
		' 1.2.3.4', 'a.b.c.d', '1..3.4']
	for text in invalid {
		parse_ip(text) or { continue }
		assert false, '"${text}" must not parse as an address'
	}
}

fn test_parse_ip6() {
	// `::ffff:a.b.c.d` is the form a dual-stack listener reports an IPv4 peer in,
	// so it is reduced to IPv4 and compared as one.
	mapped := parse_ip('::ffff:10.16.1.7') or { panic('mapped should parse: ${err}') }
	assert mapped.family == .v4, 'an IPv4-mapped address is an IPv4 address'
	assert mapped.bytes[0] == 10 && mapped.bytes[1] == 16 && mapped.bytes[2] == 1 && mapped.bytes[3] == 7

	loopback := parse_ip('::1') or { panic('::1 should parse: ${err}') }
	assert loopback.family == .v6
	assert loopback.bytes[15] == 1
	for i in 0 .. 15 {
		assert loopback.bytes[i] == 0, '::1 byte ${i} must be zero'
	}

	full := parse_ip('2001:db8:0:0:0:0:0:1') or { panic('full form should parse: ${err}') }
	compressed := parse_ip('2001:db8::1') or { panic('compressed form should parse: ${err}') }
	for i in 0 .. 16 {
		assert full.bytes[i] == compressed.bytes[i], 'byte ${i} of the two spellings'
	}
	assert compressed.bytes[0] == 0x20 && compressed.bytes[1] == 0x01
	assert compressed.bytes[2] == 0x0d && compressed.bytes[3] == 0xb8

	all_zero := parse_ip('::') or { panic(':: should parse: ${err}') }
	for i in 0 .. 16 {
		assert all_zero.bytes[i] == 0, ':: byte ${i} must be zero'
	}

	invalid := [':::', '1::2::3', '1:2:3:4:5:6:7:8:9', '1:2:3:4:5:6:7', ':1', '1:', '1::2:', 'gggg::1',
		'1:2:3:4:5:6:7:8::', '::ffff:1.2.3', '1.2.3.4::']
	for text in invalid {
		parse_ip(text) or { continue }
		assert false, '"${text}" must not parse as an address'
	}
}

fn test_parse_cidr() {
	net := parse_cidr('10.0.0.0/8') or { panic('10/8 should parse: ${err}') }
	assert net.family == .v4
	assert net.prefix == 8
	assert net.bytes[0] == 10

	v6 := parse_cidr('2001:db8::/32') or { panic('2001:db8::/32 should parse: ${err}') }
	assert v6.family == .v6
	assert v6.prefix == 32

	invalid := ['10.0.0.0', '/8', '10.0.0.0/', '10.0.0.0/33', '2001:db8::/129', '10.0.0.0/+8',
		'10.0.0.0/-8', '10.0.0.0/ 8', '10.0.0.0/8x', 'garbage/8']
	for text in invalid {
		parse_cidr(text) or { continue }
		assert false, '"${text}" must not parse as a CIDR'
	}
}

fn test_contains() {
	ten := parse_cidr('10.0.0.0/8')!
	assert ten.contains(parse_ip('10.255.1.1')!)
	assert !ten.contains(parse_ip('11.0.0.1')!)
	assert !ten.contains(parse_ip('::1')!), 'a family mismatch is never a match'

	// A prefix that is not a multiple of eight masks the last byte it covers.
	twelve := parse_cidr('10.16.0.0/12')!
	assert twelve.contains(parse_ip('10.16.1.1')!)
	assert twelve.contains(parse_ip('10.31.255.255')!)
	assert !twelve.contains(parse_ip('10.32.0.1')!)
	assert !twelve.contains(parse_ip('10.15.255.255')!)

	every := parse_cidr('0.0.0.0/0')!
	assert every.contains(parse_ip('1.2.3.4')!)
	assert every.contains(parse_ip('255.255.255.255')!)
	assert !every.contains(parse_ip('::1')!)

	one := parse_cidr('127.0.0.1/32')!
	assert one.contains(parse_ip('127.0.0.1')!)
	assert !one.contains(parse_ip('127.0.0.2')!)

	doc := parse_cidr('2001:db8::/32')!
	assert doc.contains(parse_ip('2001:db8:1::5')!)
	assert !doc.contains(parse_ip('2001:db9::1')!)
}

fn test_forwarded_client_walks_from_the_right() {
	trusted := parse_trusted(['10.0.0.0/8', '192.168.0.0/16'])!
	// The right of the chain is what the nearest proxy appended.
	behind_one := forwarded_client('203.0.113.7, 10.0.0.1'.bytes(), trusted) or {
		panic('the client is in the chain')
	}
	assert behind_one == '203.0.113.7'
	// Two of our own hops are skipped, and the client is what is left.
	behind_two := forwarded_client('203.0.113.7, 10.0.0.2, 192.168.1.1'.bytes(), trusted) or {
		panic('the client is behind two hops')
	}
	assert behind_two == '203.0.113.7'
	// The optional whitespace after a comma is not part of the address.
	spaced := forwarded_client('203.0.113.7 ,  10.0.0.1 '.bytes(), trusted) or {
		panic('whitespace must be trimmed')
	}
	assert spaced == '203.0.113.7'
	// A chain of our own hops names no client.
	assert forwarded_client('10.0.0.1, 192.168.1.1'.bytes(), trusted) == none
	assert forwarded_client(''.bytes(), trusted) == none
	// A value that is not an address ends the walk: the left of the chain is what
	// the client wrote, and nothing there can be trusted.
	assert forwarded_client('unknown, 10.0.0.1'.bytes(), trusted) == none
	assert forwarded_client('203.0.113.7, 10.0.0.1, garbage'.bytes(), trusted) == none
}

// IpState is the user struct of this file: `vix.new` needs one and these tests
// only need an app to reach `configure` and `trusts`.
@[heap]
struct IpState {}

// ip_ctx builds a request with a peer, a forwarding header and the networks the
// deployment trusts. The app is real, so the compiled list is the one
// `configure` produced.
fn ip_ctx(peer string, trusted []string, headers string) Ctx {
	app := new(&IpState{})
	if trusted.len > 0 {
		app.configure(trusted_proxy: trusted)
	}
	raw := &RawRequest{
		method:      'GET'.bytes()
		path:        '/'.bytes()
		headers:     headers.bytes()
		remote_addr: peer
		source:      BodySource(Buffered{
			data: []u8{}
		})
	}
	return Ctx{
		req: Request{
			raw:     raw
			app_ptr: app
		}
	}
}

fn test_client_ip_is_the_peer_without_a_proxy() {
	mut c := ip_ctx('203.0.113.7', [], 'X-Forwarded-For: 1.2.3.4\r\n')
	assert c.req.client_ip() or { panic('a peer is an answer') } == '203.0.113.7'
	// A forwarding header from an untrusted peer is ignored, because anyone can
	// write one.
	mut real := ip_ctx('203.0.113.7', [], 'X-Real-IP: 1.2.3.4\r\n')
	assert real.req.client_ip() or { panic('a peer is an answer') } == '203.0.113.7'
}

fn test_client_ip_reads_the_chain_of_a_trusted_proxy() {
	mut c := ip_ctx('10.0.0.5', ['10.0.0.0/8'], 'X-Forwarded-For: 203.0.113.7, 10.0.0.5\r\n')
	assert c.req.client_ip() or { panic('the chain names the client') } == '203.0.113.7'

	mut v6 := ip_ctx('::1', ['::1/128'], 'X-Forwarded-For: 2001:db8::7\r\n')
	assert v6.req.client_ip() or { panic('an IPv6 client is an answer') } == '2001:db8::7'

	// A trusted peer that forwarded no chain is the client itself.
	mut bare := ip_ctx('10.0.0.5', ['10.0.0.0/8'], '')
	assert bare.req.client_ip() or { panic('a peer is an answer') } == '10.0.0.5'
}

fn test_client_ip_falls_back_to_x_real_ip() {
	mut c := ip_ctx('10.0.0.5', ['10.0.0.0/8'], 'X-Real-IP: 203.0.113.7\r\n')
	assert c.req.client_ip() or { panic('X-Real-IP names the client') } == '203.0.113.7'

	// A value that is not an address is not a client.
	mut junk := ip_ctx('10.0.0.5', ['10.0.0.0/8'], 'X-Real-IP: not-an-ip\r\n')
	assert junk.req.client_ip() or { panic('the peer is the fallback') } == '10.0.0.5'
}

fn test_client_ip_without_a_peer_is_none() {
	mut c := ip_ctx('', ['10.0.0.0/8'], 'X-Forwarded-For: 203.0.113.7\r\n')
	assert c.req.client_ip() == none, 'a request that never crossed a socket has no peer'
}

fn test_an_empty_trusted_proxy_list_clears_the_previous_one() {
	mut app := new(&IpState{})
	app.configure(trusted_proxy: ['10.0.0.0/8'])
	assert app.trusts('10.0.0.5')
	app.configure(trusted_proxy: []string{})
	assert !app.trusts('10.0.0.5')
	app.configure(trusted_proxy: ['not-a-cidr'])
	assert app.trusted_err != ''
	app.configure(trusted_proxy: []string{})
	assert app.trusted_err == '', 'an explicit empty list must clear the previous error'
}

fn test_a_malformed_trusted_proxy_fails_run() {
	mut app := new(&IpState{})
	app.configure(trusted_proxy: ['10.0.0.0/8', 'not-a-cidr'])
	mut dummy := &DummyServer{}
	app.run(dummy) or {
		assert err.msg().contains('trusted_proxy'), 'the error must name the setting, got ${err}'
		return
	}
	assert false, 'a malformed trusted_proxy must fail run'
}

// DummyServer is the adapter the malformed-configuration test hands `run`: the
// error is raised before the transport is reached, so it records the call and
// never serves.
struct DummyServer {
mut:
	app  &App = unsafe { nil }
	opts Options
}

fn (mut d DummyServer) run(app &App, opts Options) ! {
	d.app = app
	d.opts = opts
}

fn (mut d DummyServer) shutdown(_ time.Duration) ! {}
