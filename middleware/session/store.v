module session

import crypto.hmac
import crypto.rand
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
	// previous_secrets are keys that still verify but no longer sign. A deployment
	// rotates by moving the old value here, so a cookie issued before the rotation
	// keeps working until it expires instead of logging every client out at once.
	previous_secrets []string
	// ttl is the lifetime of a session; it must be at least one second.
	ttl time.Duration = 24 * time.hour
	now fn () i64     = unsafe { nil }
}

// CookieStore keeps the whole session in the cookie, signed with HMAC-SHA256. The
// payload is readable by the client — it is signed, not encrypted — so it holds
// identifiers and small flags, never a password or a secret.
//
// A cookie is signed and verified with the same key, and a value that does not
// verify, does not parse or has outlived `ttl` is not a session: the middleware
// starts a new one. The `v1` prefix is part of the signed text, so a later format
// can be introduced without a client's old cookie being mistaken for a new one.
// Rotations are retired in this process's memory; a multi-process deployment that
// must revoke a cookie across processes needs a shared store.
pub struct CookieStore {
	secret           []u8
	previous_secrets [][]u8
	ttl              i64
	now              fn () i64    = unsafe { nil }
	state            &CookieState = unsafe { nil }
}

// CookieState holds the signatures retired by a rotation. A signed cookie is
// otherwise valid until its ttl, so a logout or login rotation must remember the
// old signature to make the promise that the retired cookie stops working.
struct CookieState {
mut:
	mu      sync.Mutex
	revoked map[string]i64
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

// max_revoked is the hard bound on retired signatures kept in memory. Expired
// entries are dropped first; when every entry is still live the one closest to
// expiry is evicted, so a long-lived session store cannot grow without bound.
const max_revoked = 256

// CookieStore.new returns a signed-cookie store. An empty `secret` is an error, because a
// session signed with no key is a session any client can write.
//
//	store := session.CookieStore.new(secret: os.getenv('SESSION_SECRET'))!
//	app.use(session.new(store, secure: true))
pub fn CookieStore.new(opts CookieStoreOpts) !CookieStore {
	if opts.secret.len == 0 {
		return error('session: CookieStoreOpts.secret must not be empty')
	}
	if opts.ttl < time.second {
		return error('session: CookieStoreOpts.ttl must be at least one second, got ${opts.ttl}')
	}
	mut previous := [][]u8{cap: opts.previous_secrets.len}
	for key in opts.previous_secrets {
		if key.len == 0 {
			return error('session: CookieStoreOpts.previous_secrets must not contain an empty key')
		}
		if key == opts.secret {
			return error('session: CookieStoreOpts.previous_secrets repeats the current secret')
		}
		previous << key.bytes()
	}
	now := if isnil(opts.now) { fn () i64 { return time.now().unix() } } else { opts.now }
	return CookieStore{
		secret:           opts.secret.bytes()
		previous_secrets: previous
		ttl:              opts.ttl / time.second
		now:              now
		state:            &CookieState{
			revoked: map[string]i64{}
		}
	}
}

// decode_cookie_part validates one base64url field before decoding it. The
// decoder indexes a fixed table by the input byte, so an unchecked byte above
// 0x7f would read past it; rejecting anything outside the base64url alphabet
// (and trailing padding) keeps the decoder on its table and makes malformed
// cookies a plain error.
fn decode_cookie_part(part string) ![]u8 {
	if part == '' {
		return error('session: cookie part is empty')
	}
	mut pad := 0
	for b in part.bytes() {
		if b == `=` {
			pad++
			if pad > 2 {
				return error('session: cookie part has invalid base64url padding')
			}
			continue
		}
		if pad > 0 {
			return error('session: cookie part has invalid base64url padding')
		}
		if !is_base64url_byte(b) {
			return error('session: cookie part is not base64url')
		}
	}
	if part.len % 4 == 1 {
		return error('session: cookie part has invalid base64url length')
	}
	if pad > 0 && part.len % 4 != 0 {
		return error('session: cookie part has invalid base64url padding')
	}
	return base64.url_decode(part)
}

// is_base64url_byte reports whether b is in the unpadded URL-safe base64 alphabet.
fn is_base64url_byte(b u8) bool {
	return (b >= `A` && b <= `Z`) || (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`)
		|| b == `-` || b == `_`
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
	signature := decode_cookie_part(parts[2])!
	if !s.verifies(signature, body) {
		return error('session: cookie signature does not verify')
	}
	if s.is_revoked(signature) {
		return error('session: cookie was rotated')
	}
	payload_bytes := decode_cookie_part(parts[1])!
	payload := json2.decode[CookiePayload](payload_bytes.bytestr())!
	if s.now() - payload.iat > s.ttl {
		return error('session: cookie expired')
	}
	return payload.data
}

// verifies reports whether `signature` is the signature of `body` under the current
// key or under one of the keys a rotation retired. The comparison is the constant-time
// one `hmac.equal` does, so a wrong signature cannot be narrowed down byte by byte.
fn (s &CookieStore) verifies(signature []u8, body string) bool {
	if hmac.equal(signature, hmac.new(s.secret, body.bytes(), sha256.sum, 64)) {
		return true
	}
	for key in s.previous_secrets {
		if hmac.equal(signature, hmac.new(key, body.bytes(), sha256.sum, 64)) {
			return true
		}
	}
	return false
}

// save encodes the data and signs it. A rotation gets a fresh random nonce and
// retires the signature the request carried, so the retired cookie no longer
// verifies as a session even before its ttl expires.
fn (s &CookieStore) save(previous string, data []Entry, rotate bool) !string {
	nonce := if rotate { new_id() } else { '' }
	payload := json2.encode(CookiePayload{
		iat:   s.now()
		data:  data
		nonce: nonce
	})
	body := '${cookie_version}.${base64.url_encode(payload.bytes())}'
	signature := hmac.new(s.secret, body.bytes(), sha256.sum, 64)
	value := '${body}.${base64.url_encode(signature)}'
	if value.len > max_cookie_value {
		return error('session: the encoded session is ${value.len} bytes, over the ${max_cookie_value} a browser accepts; use MemoryStore or keep less in the cookie')
	}
	if rotate {
		s.revoke(previous)
	}
	return value
}

// is_revoked reports whether `signature` was retired by a rotation and has not
// yet reached the ttl that would have ended it anyway. The key is the canonical
// base64url spelling of the decoded signature, so another valid spelling of the
// same bytes cannot evade the lookup.
fn (s &CookieStore) is_revoked(signature []u8) bool {
	if isnil(s.state) {
		return false
	}
	key := base64.url_encode(signature)
	mut state := s.state
	state.mu.lock()
	defer {
		state.mu.unlock()
	}
	if expiry := state.revoked[key] {
		if expiry <= s.now() {
			state.revoked.delete(key)
			return false
		}
		return true
	}
	return false
}

// revoke retires the signature of `previous` when it is a valid cookie of this
// store. A malformed or foreign value is ignored, so a rotation never lets a
// client grow the revocation map with arbitrary strings.
fn (s &CookieStore) revoke(previous string) {
	if previous == '' || isnil(s.state) {
		return
	}
	parts := previous.split('.')
	if parts.len != cookie_parts || parts[0] != cookie_version {
		return
	}
	body := '${parts[0]}.${parts[1]}'
	signature := decode_cookie_part(parts[2]) or { return }
	if !s.verifies(signature, body) {
		return
	}
	payload_bytes := decode_cookie_part(parts[1]) or { return }
	payload := json2.decode[CookiePayload](payload_bytes.bytestr()) or { return }
	expiry := payload.iat + s.ttl
	if expiry <= s.now() {
		return
	}
	key := base64.url_encode(signature)
	mut state := s.state
	state.mu.lock()
	defer {
		state.mu.unlock()
	}
	state.revoked[key] = expiry
	if state.revoked.len > max_revoked {
		now := s.now()
		keys := state.revoked.keys()
		for revoked_key in keys {
			if state.revoked[revoked_key] <= now {
				state.revoked.delete(revoked_key)
			}
		}
	}
	for state.revoked.len > max_revoked {
		mut oldest_key := ''
		mut oldest_expiry := i64(0)
		for revoked_key, revoked_expiry in state.revoked {
			if oldest_key == '' || revoked_expiry < oldest_expiry {
				oldest_key = revoked_key
				oldest_expiry = revoked_expiry
			}
		}
		if oldest_key == '' {
			break
		}
		state.revoked.delete(oldest_key)
	}
}

// CookiePayload is what the signed text carries: the moment it was issued, in
// seconds since the Unix epoch, and the entries. The fields are public because
// `json2` reads and writes them by name.
struct CookiePayload {
pub:
	iat   i64
	data  []Entry
	nonce string
}

// MemoryStoreOpts configures the server-side store.
@[params]
pub struct MemoryStoreOpts {
pub:
	// ttl is the lifetime of a session; it must be at least one second.
	ttl time.Duration = 24 * time.hour
	now fn () i64     = unsafe { nil }
}

// MemoryStore keeps the data in this process and sends only an id in the cookie, so
// the client cannot read what it holds. It is the store for a test and for a single
// process that loses its sessions on restart; a deployment that restarts, or runs
// more than one process, needs a store backed by what it already shares.
//
// An entry that has outlived `ttl` is rejected on load, and every `sweep_every` saves
// the expired ones are dropped, so a client that never comes back does not keep memory
// forever. The ids are random: a session id is a bearer token, so it must not be
// derivable from the clock or from a counter.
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
// counter that schedules a sweep.
struct MemoryState {
mut:
	mu    sync.Mutex
	items map[string]MemoryEntry
	saves u64
}

// id_bytes is the entropy of a session id. Sixteen bytes are 128 bits, the same size a
// session cookie of the signed store gets from its signature.
const id_bytes = 16

// sweep_every is how many saves pass between sweeps of expired entries. A sweep walks
// the map, so it runs rarely: the map is small in a single process and the load of the
// id a client returns with already drops that one entry.
const sweep_every = 256

// new_id returns a session id. A client that holds it is the session, so it has to be
// unguessable; a value derived from the clock or from a counter is a number, not a
// secret.
fn new_id() string {
	bytes := rand.bytes(id_bytes) or {
		panic('vix.middleware.session: no system entropy for a session id: ${err.msg()}')
	}
	return base64.url_encode(bytes)
}

// MemoryEntry is one stored session: the data and the moment it was issued.
struct MemoryEntry {
mut:
	data   []Entry
	issued i64
}

// MemoryStore.new returns a server-side store. A TTL below one second is an
// error, matching CookieStore.new, instead of silently becoming zero or a default.
pub fn MemoryStore.new(opts MemoryStoreOpts) !&MemoryStore {
	if opts.ttl < time.second {
		return error('session: MemoryStoreOpts.ttl must be at least one second, got ${opts.ttl}')
	}
	now := if isnil(opts.now) { fn () i64 { return time.now().unix() } } else { opts.now }
	return &MemoryStore{
		state: &MemoryState{
			items: map[string]MemoryEntry{}
		}
		ttl:   opts.ttl / time.second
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
// request that arrived without a cookie, mint a new id and drop the one the request
// carried, so a session identifier is neither reused nor kept alive after a login.
fn (s &MemoryStore) save(previous string, data []Entry, rotate bool) !string {
	mut state := s.state
	state.mu.lock()
	defer {
		state.mu.unlock()
	}
	mut id := previous
	if id == '' || rotate {
		id = new_id()
		// The identity the request arrived with dies with the rotation: a session id
		// handed to a client before a login must not open the session after it, which
		// is the whole point of rotating against fixation.
		if previous != '' {
			state.items.delete(previous)
		}
	}
	state.items[id] = MemoryEntry{
		data:   data.clone()
		issued: s.now()
	}
	state.saves++
	if state.saves % sweep_every == 0 {
		state.drop_expired(s.now() - s.ttl)
	}
	return id
}

// drop_expired removes every entry issued before `cutoff`, in seconds since the Unix
// epoch. The ids are collected first, because a map must not be changed while it is
// being iterated.
fn (mut state MemoryState) drop_expired(cutoff i64) {
	mut dead := []string{}
	for id, entry in state.items {
		if entry.issued < cutoff {
			dead << id
		}
	}
	for id in dead {
		state.items.delete(id)
	}
}
