extends RefCounted
## Wire format between games and the relay server. The relay, relay_client.gd
## and any Godot game using the relay all load this file, so it must not
## depend on anything else. Any game can use the relay: rooms belong to a
## game id, and the relay never looks inside a game's packets.
##
## The relay speaks ENet over UDP. Every packet starts with a type byte;
## numbers are little-endian. Send the control messages (HOST, JOIN) reliably
## on channel 0; the relay sends its own on channel 0, reliably.
##
##   game -> relay   HOST   [HOST, version u16, clients u8, game id]          open a room
##                   JOIN   [JOIN, version u16, code (5 ASCII), game id]      join one
##                   DATA   [DATA, to u32, payload]   host: to a client id, 0 = every client
##                                                    client: to the host (to is ignored)
##                   RESUME [RESUME, version u16, seat length u8, seat, and from a host:
##                           next id u32, then the id u32 of each client]    take my seat again
##                   PAUSED [PAUSED]   on every channel: nothing more from me until I'm moved
##   relay -> game   ROOM   [ROOM, clients u8, code (5 ASCII)]               your room is open
##                   JOINED [JOINED, your id u32]                            you're in
##                   ERROR  [ERROR, Refusal u8, UTF-8 reason]   then the relay hangs up
##                   PEER_IN / PEER_OUT [type, id u32]          host: a client came or went
##                   DATA   [DATA, from u32, payload]           from is 1 for the host
##                   SEAT   [SEAT, seat]     before ROOM or JOINED: what to RESUME with
##                   MOVE   [MOVE, port u16, address]           connect there instead
##                   RESUMED [RESUMED]                          you're back in your seat
##
## - clients: how many clients the room takes besides the host, 1 to
##   MAX_ROOM_CLIENTS (anything else is clamped). ROOM says what you got.
## - game id: 1 to MAX_GAME_ID printable ASCII bytes, say "saucer-showdown".
##   A code only works with the game id its room was opened with.
## - DATA goes out on the channel it came in on (up to MAX_CHANNELS, or the
##   receiver's last channel if it has fewer) and with the same reliability:
##   reliable, unreliable, or unsequenced.
## - Client ids are 2 and up, never used twice in one room.
##
## A room outlives the relay it's on (since version 3; a game that says HOST
## or JOIN with version 2 gets none of this and is just disconnected):
##
## - The seat is the relay's signed note of who you are in which room. Don't
##   look inside; send it back in RESUME, on a new connection, to get your
##   place back from any relay with the same key, even one that has never
##   heard of the room. Once the host is there too, the relay says RESUMED.
##   Send nothing else before that. Keep the seat secret.
## - A host's RESUME lists the clients it knows of and the lowest id that has
##   never been used. That's how a new relay learns who else to wait for.
## - MOVE to a game in a room: stop sending, say PAUSED on every channel you
##   opened, and wait to be disconnected; then RESUME at the address given
##   (an empty address and port 0 mean the one you used). To a game that
##   isn't in a room yet: once disconnected, ask again there.
## - When the relay disconnects a game, ENet's disconnect data says why (Bye).
##
## The payloads are the game's own business; the relay passes them through.

const HOST_NAME := "relay.drewburr.com"
const PORT := 24680
const VERSION := 3
const MIN_VERSION := 2 # the oldest games the relay still takes
const CODE_CHARS := "ABCDEFGHJKMNPQRSTUVWXYZ23456789" # no I, L, O, 0 or 1
const CODE_LEN := 5
const MAX_ROOM_CLIENTS := 31 # per room, besides the host
const MAX_GAME_ID := 32
const MAX_CHANNELS := 8
const HOST_ID := 1
## How long either end waits for the other to answer before calling the
## connection lost: at least DROP_AFTER_MSEC, up to DROP_AFTER_MAX_MSEC on a
## slow line. ENet's own default gives up after 5 to 8 s, which a short
## Wi-Fi or mobile drop-out outlasts. A clean leave (close()) is still seen at
## once; only a machine that vanishes (crash, cable out) takes this long to be
## noticed. Not part of the wire format: changing it doesn't touch VERSION.
const DROP_AFTER_MSEC := 20000
const DROP_AFTER_MAX_MSEC := 30000
## How long the relay keeps a seat for someone who hasn't resumed yet, once
## the first of their room is back. After a crash the players notice at
## different times, up to DROP_AFTER_MAX_MSEC - DROP_AFTER_MSEC apart.
const SEAT_KEPT_MSEC := 30000

enum {
	HOST = 1, JOIN = 2, DATA = 3, RESUME = 4, PAUSED = 5,
	ROOM = 10, JOINED = 11, ERROR = 12, PEER_IN = 13, PEER_OUT = 14, SEAT = 15, MOVE = 16, RESUMED = 17,
}

## Why the relay turned a game away (the byte after ERROR).
enum Refusal { BAD_REQUEST = 1, OUTDATED = 2, RELAY_FULL = 3, NO_SUCH_ROOM = 4, ROOM_FULL = 5, TOO_MANY_TRIES = 6, SEAT_GONE = 7, RESTARTING = 8 }

## Why a connection ended (ENet's disconnect data).
##   LOST    nobody said: it timed out, or the relay crashed. RESUME where you were.
##   OVER    the room is closed, or the relay is stopping for good.
##   MOVED   RESUME where MOVE said; everything sent reliably has arrived.
##   MOVED_LOSSY  the same, but some of it may not have.
enum Bye { LOST = 0, OVER = 1, MOVED = 2, MOVED_LOSSY = 3 }


static func with_id(type: int, id: int) -> PackedByteArray:
	var p := PackedByteArray()
	p.resize(5)
	p[0] = type
	p.encode_u32(1, id)
	return p


static func with_version(type: int) -> PackedByteArray:
	var p := PackedByteArray()
	p.resize(3)
	p[0] = type
	p.encode_u16(1, VERSION)
	return p


static func host_request(game_id: String, clients: int) -> PackedByteArray:
	var p := with_version(HOST)
	p.append(clampi(clients, 1, MAX_ROOM_CLIENTS))
	p.append_array(game_id.to_ascii_buffer())
	return p


static func join_request(game_id: String, code: String) -> PackedByteArray:
	var p := with_version(JOIN)
	p.append_array(code.to_ascii_buffer())
	p.append_array(game_id.to_ascii_buffer())
	return p


## `clients` and `next_id` are the host's; a client leaves them out.
static func resume_request(seat: PackedByteArray, next_id: int = 0, clients: Array = []) -> PackedByteArray:
	var p := with_version(RESUME)
	p.append(seat.size())
	p.append_array(seat)
	if next_id > 0:
		var at := p.size()
		p.resize(at + 4 + 4 * clients.size())
		p.encode_u32(at, next_id)
		for i in clients.size():
			p.encode_u32(at + 4 + 4 * i, clients[i])
	return p


static func move_to(address: String, port: int) -> PackedByteArray:
	var p := PackedByteArray([MOVE, 0, 0])
	p.encode_u16(1, port)
	p.append_array(address.to_ascii_buffer())
	return p


## True if the relay will take this as a game id.
static func valid_game_id(game_id: String) -> bool:
	if game_id.length() < 1 or game_id.length() > MAX_GAME_ID:
		return false
	for i in game_id.length():
		var c := game_id.unicode_at(i)
		if c < 0x21 or c > 0x7e:
			return false
	return true


## Give `peer` the relay's patience (DROP_AFTER_MSEC) instead of ENet's.
static func set_drop_timeout(peer: ENetPacketPeer) -> void:
	peer.set_timeout(32, DROP_AFTER_MSEC, DROP_AFTER_MAX_MSEC) # 32 is ENet's own limit


## "kx4pz " -> "KX4PZ", or "" if it can't be a room code.
static func normalize_code(text: String) -> String:
	var c := text.strip_edges().to_upper()
	if c.length() != CODE_LEN:
		return ""
	for ch in c:
		if not CODE_CHARS.contains(ch):
			return ""
	return c
