module session

import crypto.hmac
import crypto.sha256
import encoding.base64
import json2
import sync
import time

// Entry is one key and the value stored under it. A session keeps an ordered slice
// and not a map, so a lookup allocates nothing and the encoded payload is
// deterministic.
pub struct Entry {
pub:
	key   string
	value string
}

// Store is where a session lives between requests. The middleware loads what the
// request's cookie carries, lets the handler change it and saves it back; the store
// decides whether the data travels in the cookie or stays on the server.
//
// `load` must reject a value this store did not write — a wrong signature, an
// expired entry, an unknown id — and the middleware then starts a new session
// instead of failing the request. `save` returns the value the response carries in
// the cookie: `previous` is the value the request arrived with, and `rotate` asks
// for a new identity, which is what a login does against session fixation.
//
// One store serves every request, so both methods must be safe to call from several
// threads at once.
pub interface Store {
	load(raw string) ![]Entry
	save(previous string, data []Entry, rotate bool) !string
}

// CookieStoreOpts configures the signed-cookie store. `secret` has no default: a
// session signed with an empty key is a session a client can forge.
//
// `now` is the clock the expiry is compared against, in seconds since the Unix
// epoch. It exists so a test advances time instead of sleeping, and the zero value
// means the wall clock.
@[params]
pub struct CookieStoreOpts {
pub:
	secret string
	ttl    time.Duration = 24 * time.hour
	now    fn () i64     = unsafe { nil }
}

// CookieStore keeps the whole session in the cookie, signed with HMAC-SHA256. The
// payload is readable by the client — it is signed, not encrypted — so it holds
// identifiers and small flags, never a password or a secret.
//
// A cookie is signed and verified with the same key, and a value that does not
// verify, does not parse or has outlived `ttl` is not a session: the middleware
// starts a new one. The `v1` prefix is part of the signed text, so a later format
// can be introduced without a client's old cookie being mistaken for a new one.
pub struct CookieStore {
	secret []u8
	ttl    i64
	now    fn () i64 = unsafe { nil }
}

// cookie_version is the prefix of every value this store writes and the first field
// of the signed text.
const cookie_version = 'v1'

// cookie_parts is the number of `.`-separated fields: the version, the payload and
// the signature.
const cookie_parts = 3

// max_cookie_value is the largest `Set-Cookie` value a browser accepts. A session
// that grows past it would be dropped by the client with no error on either side, so
// the store refuses it instead and the middleware answers with a 500 that names the
// size.
const max_cookie_value = 4096

// CookieStore.new returns a signed-cookie store. An empty `secret` is an error, because a
// session signed with no key is a session any client can write.
//
//	store := session.CookieStore.new(secret: os.getenv('SESSION_SECRET'))!
//	app.use(session.new(store, secure: true))
pub fn CookieStore.new(opts CookieStoreOpts) !CookieStore {
	if opts.secret.len == 0 {
		return error('session: CookieStoreOpts.secret must not be empty')
	}
	if opts.ttl <= 0 {
		return error('session: CookieStoreOpts.ttl must be positive, got ${opts.ttl}')
	}
	now := if isnil(opts.now) { fn () i64 { return time.now().unix() } } else { opts.now }
	return CookieStore{
		secret: opts.secret.bytes()
		ttl:    opts.ttl / time.second
		now:    now
	}
}

// load verifies the signature, decodes the payload and rejects an expired session.
// Every failure is an error, and the middleware answers all of them the same way: a
// new session.
fn (s &CookieStore) load(raw string) ![]Entry {
	parts := raw.split('.')
	if parts.len != cookie_parts || parts[0] != cookie_version {
		return error('session: not a v1 cookie')
	}
	body := '${parts[0]}.${parts[1]}'
	signature := base64.url_decode(parts[2])
	expected := hmac.new(s.secret, body.bytes(), sha256.sum, 64)
	if !hmac.equal(signature, expected) {
		return error('session: cookie signature does not verify')
	}
	payload := json2.decode[CookiePayload](base64.url_decode_str(parts[1]))!
	if s.now() - payload.iat > s.ttl {
		return error('session: cookie expired')
	}
	return payload.data
}

// save encodes the data and signs it. The value changes on every save, so a
// rotation needs no special case: a new signature and a new timestamp are a new
// cookie.
fn (s &CookieStore) save(_ string, data []Entry, _ bool) !string {
	payload := json2.encode(CookiePayload{
		iat:  s.now()
		data: data
	})
	body := '${cookie_version}.${base64.url_encode(payload.bytes())}'
	signature := hmac.new(s.secret, body.bytes(), sha256.sum, 64)
	value := '${body}.${base64.url_encode(signature)}'
	if value.len > max_cookie_value {
		return error('session: the encoded session is ${value.len} bytes, over the ${max_cookie_value} a browser accepts; use MemoryStore or keep less in the cookie')
	}
	return value
}

// CookiePayload is what the signed text carries: the moment it was issued, in
// seconds since the Unix epoch, and the entries. The fields are public because
// `json2` reads and writes them by name.
struct CookiePayload {
pub:
	iat  i64
	data []Entry
}

// MemoryStoreOpts configures the server-side store.
@[params]
pub struct MemoryStoreOpts {
pub:
	ttl time.Duration = 24 * time.hour
	now fn () i64     = unsafe { nil }
}

// MemoryStore keeps the data in this process and sends only an id in the cookie, so
// the client cannot read what it holds. It is the store for a test and for a single
// process that loses its sessions on restart; a deployment that restarts, or runs
// more than one process, needs a store backed by what it already shares.
//
// An entry that has outlived `ttl` is rejected on load and dropped on the next save
// of that id, so a client that never comes back does not keep memory forever.
//
// The state hangs off a pointer and the methods take `&self`, because the middleware
// captures one store value and calls it from every request thread: a mutable receiver
// would make the middleware hold a mutable capture of a shared value, while the
// mutex belongs to the state it guards.
pub struct MemoryStore {
	state &MemoryState
	ttl   i64
	now   fn () i64 = unsafe { nil }
}

// MemoryState is the mutable half of a MemoryStore: the entries, the lock and the
// counter an id is minted from.
struct MemoryState {
mut:
	mu    sync.Mutex
	items map[string]MemoryEntry
	seq   u64
}

// MemoryEntry is one stored session: the data and the moment it was issued.
struct MemoryEntry {
mut:
	data   []Entry
	issued i64
}

// MemoryStore.new returns a server-side store.
pub fn MemoryStore.new(opts MemoryStoreOpts) &MemoryStore {
	now := if isnil(opts.now) { fn () i64 { return time.now().unix() } } else { opts.now }
	ttl := if opts.ttl > 0 { opts.ttl / time.second } else { 24 * 60 * 60 }
	return &MemoryStore{
		state: &MemoryState{
			items: map[string]MemoryEntry{}
		}
		ttl:   ttl
		now:   now
	}
}

// load returns the data stored under the id in `raw`, or an error when the id is
// unknown or its entry has expired. The data is cloned, so a handler that changes the
// session does not change the store before `save`.
fn (s &MemoryStore) load(raw string) ![]Entry {
	mut state := s.state
	state.mu.lock()
	defer {
		state.mu.unlock()
	}
	entry := state.items[raw] or { return error('session: unknown session id') }
	if s.now() - entry.issued > s.ttl {
		state.items.delete(raw)
		return error('session: session expired')
	}
	return entry.data.clone()
}

// save stores the data and returns the id the cookie carries. A rotation, and a
// request that arrived without a cookie, mint a new id, so a session identifier is
// never reused after a login.
fn (s &MemoryStore) save(previous string, data []Entry, rotate bool) !string {
	mut state := s.state
	state.mu.lock()
	defer {
		state.mu.unlock()
	}
	mut id := previous
	if id == '' || rotate {
		state.seq++
		id = '${s.now()}.${state.seq}'
	}
	state.items[id] = MemoryEntry{
		data:   data.clone()
		issued: s.now()
	}
	return id
}
