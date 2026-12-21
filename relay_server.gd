extends RefCounted
## The relay: lets players behind home routers play without port forwarding.
## A host opens a room for its game and gets a short code; friends join with
## the code; the relay then passes each room's packets between its host and
## clients, on the same channel and with the same reliability. It never reads
## the games' messages, so any game can use it and it doesn't change when they
## do, as long as relay_protocol.gd's VERSION stays the same.
##
## Rooms live in this process's memory, but each player holds a signed note of
## their seat (see relay_protocol.gd), and a relay with the same `key` can put
## the room back together from those. begin_stop() sends everyone off to do
## that, without losing a packet; after a crash they come by themselves.
##
## run_relay.gd runs it (see Dockerfile); tests drive poll() themselves.
## It counts what happens in `metrics` (relay_metrics.gd); metrics_text() is
## those numbers for Prometheus.
## It uses a raw ENetConnection rather than ENetMultiplayerPeer, so it sees
## every connection as a plain peer and can route between them.

const P = preload("relay_protocol.gd")
const Metrics = preload("relay_metrics.gd")

const MAX_PEERS := 1024
const MAX_ROOMS := 400
const MAX_PACKET := 256 * 1024
const MAX_BAD_JOINS := 20 # wrong codes per address per minute, against code guessing
const SAMPLE_MSEC := 10000 # how often metrics look at every peer's round trip and loss
const TICK_MSEC := 250 # how often seats kept for someone are looked at
const MAX_HELD := 4 * 1024 * 1024 # bytes kept for one player who hasn't resumed yet
const MIN_KEY := 16 # bytes
const MIN_SEAT := 8 + 4 + 4 + 1 + P.CODE_LEN + 1 + 32 # see _seat()
## begin_stop(): how long players get to stop sending, how long until
## everything has to be delivered to the ones being handed over, and how long
## anyone else can hold things up. Docker kills a container 10 s after asking
## it to stop.
const PAUSE_MSEC := 3000
const STOP_MSEC := 6000
const GOODBYE_MSEC := 1000

var quiet := false # tests: don't log
var conn: ENetConnection
var metrics := Metrics.new()

## Signs the players' seats. Set it before start() to something that stays the
## same from one run to the next, and rooms survive a restart. Left empty, it's
## made up on the spot: rooms end with the process.
var key := PackedByteArray()

# A link is one connection, by a number of our own. A member is a player's id
# in their room (1 is the host): it stays the same when their link changes.
var _next_link := 1
var _links := {} # ENetPacketPeer -> link
var _peers := {} # link -> ENetPacketPeer
var _versions := {} # link -> protocol version, once it has said
var _room_of := {} # link -> room code
var _member_of := {} # link -> member
var _rooms := {} # code -> room, see _add_room()
var _move := PackedByteArray() # the MOVE to send while stopping
var _ended := {} # nonce (hex) of a room that closed -> msec, so nobody can resume it
var _keeps_rooms := false # `key` was given, so another run can take our rooms over
var _handed_over := {} # link -> true: players on their way to the next relay who may still be owed packets
var _stop_from := -1 # msec, when begin_stop() was called
var _ticked := 0
var _crypto := Crypto.new()
var _bad_joins := {} # remote address -> [wrong codes, minute they're counted in]
var _rng := RandomNumberGenerator.new()
var _sampled := 0 # msec, when metrics last sampled the peers


func start(port: int, bind: String = "*") -> Error:
	conn = ENetConnection.new()
	var err := conn.create_host_bound(bind, port, MAX_PEERS, P.MAX_CHANNELS)
	if err != OK:
		conn = null
		return err
	_rng.randomize()
	_keeps_rooms = not key.is_empty()
	if not _keeps_rooms:
		key = _crypto.generate_random_bytes(32)
	_log("listening on udp %s:%d" % [bind, port])
	return OK


## Get ready to stop: have every player leave for the relay that replaces this
## one, at `address` (or at the address they used for this one). Keep calling
## poll() until is_stopped(), then stop(). Without a `key` of ours the rooms
## can't go anywhere, so they're closed. So are those of version 2 hosts.
func begin_stop(address: String = "", port: int = 0) -> void:
	if _stop_from >= 0 or conn == null:
		return
	_stop_from = Time.get_ticks_msec()
	_move = P.move_to(address, port)
	_log("stopping: %s %d rooms" % ["handing over" if _keeps_rooms else "closing", _rooms.size()])
	for code: String in _rooms.keys():
		var room: Dictionary = _rooms[code]
		if not _keeps_rooms or not room["keeps"]:
			_close_room(code)
			continue
		for member: int in room["clients"].keys():
			var link: int = room["clients"][member]
			if link != 0 and _versions[link] < 3:
				_leave(link)
				_peers[link].peer_disconnect_later(P.Bye.OVER)
		room["pausing"] = {}
		for link: int in _links_in(room):
			room["pausing"][link] = _peers[link].get_channels()
			_send(link, _move)
		_hand_over_if_ready(code)
	for link: int in _peers:
		if not _versions.has(link): # hasn't said what it wants yet
			_peers[link].peer_disconnect_later(P.Bye.MOVED if _keeps_rooms else P.Bye.OVER)


## True once begin_stop() has nothing left to wait for.
func is_stopped() -> bool:
	if conn == null:
		return true
	if _stop_from < 0:
		return false
	var taken := Time.get_ticks_msec() - _stop_from
	return taken > STOP_MSEC or (_rooms.is_empty() and _handed_over.is_empty() and (_peers.is_empty() or taken > GOODBYE_MSEC))


func stop() -> void:
	if conn != null:
		for peer: ENetPacketPeer in _links:
			peer.peer_disconnect_now(P.Bye.MOVED_LOSSY if _keeps_rooms and _stop_from >= 0 else P.Bye.OVER)
		conn.flush()
		conn.destroy()
	conn = null
	_links.clear()
	_peers.clear()
	_versions.clear()
	_rooms.clear()
	_room_of.clear()
	_member_of.clear()


## Handle everything that has arrived. Returns how many events there were.
## (Don't pass service() a timeout to wait for packets: Godot's ENet spins
## the CPU while it waits. run_relay.gd sleeps between empty polls instead.)
func poll() -> int:
	if conn == null:
		return 0
	var n := 0
	var began := Time.get_ticks_usec()
	var ev: Array = conn.service(0)
	while ev[0] != ENetConnection.EVENT_NONE and ev[0] != ENetConnection.EVENT_ERROR:
		n += 1
		var peer: ENetPacketPeer = ev[1]
		match ev[0]:
			ENetConnection.EVENT_CONNECT:
				P.set_drop_timeout(peer)
				_links[peer] = _next_link
				_peers[_next_link] = peer
				_next_link += 1
				metrics.connections_opened += 1
			ENetConnection.EVENT_DISCONNECT:
				if _links.has(peer):
					_leave(_links[peer])
					_drop(peer)
			ENetConnection.EVENT_RECEIVE:
				var flags := peer.get_packet_flags()
				var packet := peer.get_packet()
				if _links.has(peer) and packet.size() >= 1 and packet.size() <= MAX_PACKET:
					_receive(_links[peer], packet, ev[3], flags)
				else:
					metrics.ignored_packets += 1
		ev = conn.service(0)
	if Time.get_ticks_msec() - _ticked >= TICK_MSEC:
		_ticked = Time.get_ticks_msec()
		_tick()
	conn.flush()
	if _bad_joins.size() > 1000:
		_bad_joins.clear()
	var now := Time.get_ticks_usec()
	if n > 0:
		metrics.poll_time.observe((now - began) / 1000000.0)
	if now / 1000 - _sampled >= SAMPLE_MSEC:
		_sampled = now / 1000
		_sample()
	return n


func room_count() -> int:
	return _rooms.size()


func peer_count() -> int:
	return _peers.size()


## Everything the relay counts, as Prometheus text (README.md lists it).
func metrics_text() -> String:
	if conn != null:
		metrics.add_traffic(conn)
	var open := {} # game label -> [rooms, seats, peers]
	for code: String in _rooms:
		var room: Dictionary = _rooms[code]
		var sums: Array = open.get_or_add(room["stats"].name, [0, 0, 0])
		sums[0] += 1
		sums[1] += room["size"] + 1
		sums[2] += _links_in(room).size()
	return metrics.render(open, _peers.size(), MAX_ROOMS, MAX_PEERS)


## Note how well every machine in a room is connected, for the round trip and
## packet loss histograms.
func _sample() -> void:
	metrics.add_traffic(conn)
	for code: String in _rooms:
		var room: Dictionary = _rooms[code]
		var stats: Metrics.Game = room["stats"]
		for link: int in _links_in(room):
			var peer: ENetPacketPeer = _peers.get(link)
			if peer != null:
				stats.rtt.observe(peer.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME) / 1000.0)
				stats.loss.observe(peer.get_statistic(ENetPacketPeer.PEER_PACKET_LOSS) / float(ENetPacketPeer.PACKET_LOSS_SCALE))


## Give up on whoever hasn't come back for their seat in time.
func _tick() -> void:
	var now := Time.get_ticks_msec()
	for code: String in _rooms.keys():
		var room: Dictionary = _rooms[code]
		if _stop_from >= 0 and now - _stop_from > PAUSE_MSEC:
			_hand_over(code)
			continue
		for member: int in room["away"].keys():
			if now < room["away"][member]:
				continue
			if member == P.HOST_ID:
				_close_room(code)
				break
			_give_up_seat(room, member)
	for nonce: String in _ended.keys():
		if now - _ended[nonce] > 4 * P.SEAT_KEPT_MSEC: # longer than anyone tries for
			_ended.erase(nonce)


func _receive(link: int, p: PackedByteArray, channel: int, flags: int) -> void:
	match p[0]:
		P.HOST:
			if _room_of.has(link) or not _version_ok(link, p) or _turned_away_by_stop(link):
				return
			var game := _game_id(p, 4)
			if game == "":
				_refuse(link, P.Refusal.BAD_REQUEST, "The relay couldn't read that request to open a room.")
				return
			if _rooms.size() >= MAX_ROOMS:
				_refuse(link, P.Refusal.RELAY_FULL, "The relay is full right now. Try again in a bit.")
				return
			var code := _new_code()
			var size := clampi(p[3], 1, P.MAX_ROOM_CLIENTS)
			var room := _add_room(code, game, size, _crypto.generate_random_bytes(8), int(Time.get_unix_time_from_system()))
			room["stats"].rooms_opened += 1
			room["keeps"] = _versions[link] >= 3
			room["host"] = link
			_seat_link(link, code, P.HOST_ID)
			_give_seat(link, code, room, P.HOST_ID)
			var out := PackedByteArray([P.ROOM, size])
			out.append_array(code.to_ascii_buffer())
			_send(link, out)
			_log("%s room %s opened for %d (%d rooms, %d peers)" % [game, code, size + 1, _rooms.size(), _peers.size()])
		P.JOIN:
			if _room_of.has(link) or not _version_ok(link, p) or _turned_away_by_stop(link):
				return
			var game := _game_id(p, 3 + P.CODE_LEN)
			if game == "":
				_refuse(link, P.Refusal.BAD_REQUEST, "The relay couldn't read that request to join a room.")
				return
			var addr: String = (_peers[link] as ENetPacketPeer).get_remote_address()
			var minute := Time.get_ticks_msec() / 60000
			var bad: Array = _bad_joins.get(addr, [0, minute])
			if bad[1] != minute:
				bad = [0, minute]
			if bad[0] >= MAX_BAD_JOINS:
				_refuse(link, P.Refusal.TOO_MANY_TRIES, "Too many wrong codes. Wait a minute and try again.")
				return
			var code := P.normalize_code(p.slice(3, 3 + P.CODE_LEN).get_string_from_ascii())
			if not _rooms.has(code) or _rooms[code]["game"] != game:
				_bad_joins[addr] = [bad[0] + 1, minute]
				_refuse(link, P.Refusal.NO_SUCH_ROOM, "No game with the code %s. Check it with the host." % code if code != "" else "That isn't a room code.")
				return
			var room: Dictionary = _rooms[code]
			if room["host"] == 0: # only the host knows which ids are taken
				_refuse(link, P.Refusal.RESTARTING, "That game is reconnecting. Try again in a moment.")
				return
			if room["clients"].size() >= room["size"]:
				_refuse(link, P.Refusal.ROOM_FULL, "That game is full.")
				return
			var member: int = room["next_id"]
			room["next_id"] += 1
			room["clients"][member] = link
			_seat_link(link, code, member)
			room["stats"].joins += 1
			room["peak"] = maxi(room["peak"], room["clients"].size() + 1)
			_give_seat(link, code, room, member)
			_send(link, P.with_id(P.JOINED, member))
			_send(room["host"], P.with_id(P.PEER_IN, member))
		P.RESUME:
			if _room_of.has(link) or not _version_ok(link, p) or _turned_away_by_stop(link):
				return
			_resume(link, p)
		P.PAUSED:
			var pausing: Dictionary = _rooms[_room_of[link]]["pausing"] if _room_of.has(link) else {}
			if pausing.has(link):
				pausing[link] -= 1
				if pausing[link] <= 0:
					pausing.erase(link)
					_hand_over_if_ready(_room_of[link])
		P.DATA:
			if not _room_of.has(link) or p.size() < 5 or _rooms[_room_of[link]]["host"] == 0:
				metrics.ignored_packets += 1
				return
			var room: Dictionary = _rooms[_room_of[link]]
			var payload := p.slice(5)
			room["stats"].packets += 1
			room["stats"].bytes += payload.size()
			flags &= ENetPacketPeer.FLAG_RELIABLE | ENetPacketPeer.FLAG_UNSEQUENCED | ENetPacketPeer.FLAG_UNRELIABLE_FRAGMENT
			if room["host"] == link:
				var out := P.with_id(P.DATA, P.HOST_ID)
				out.append_array(payload)
				var to := p.decode_u32(1)
				for member: int in room["clients"].keys() if to == 0 else [to]:
					if not room["clients"].has(member):
						continue
					if room["clients"][member] != 0:
						_send(room["clients"][member], out, channel, flags)
					elif flags & ENetPacketPeer.FLAG_RELIABLE:
						_hold(room, member, out, channel, flags)
			else:
				var out := P.with_id(P.DATA, _member_of[link])
				out.append_array(payload)
				_send(room["host"], out, channel, flags)
		_:
			metrics.ignored_packets += 1


## Someone wants their seat back: from us, if only their connection broke, or
## from the relay that ran before us, whose room we then put back together.
func _resume(link: int, p: PackedByteArray) -> void:
	var seat := _read_seat(p.slice(4, 4 + p[3])) if p.size() >= 4 and p.size() >= 4 + p[3] else {}
	if seat.is_empty():
		_refuse(link, P.Refusal.SEAT_GONE, "The relay restarted and couldn't keep this game going.")
		return
	var code: String = seat["code"]
	var member: int = seat["member"]
	if _ended.has(seat["nonce"].hex_encode()) or (_rooms.has(code) and _rooms[code]["nonce"] != seat["nonce"]):
		_refuse(link, P.Refusal.SEAT_GONE, "That game has ended.")
		return
	# What a host says about its clients: [next id, ids...].
	var said := p.slice(4 + p[3])
	var known := {}
	var next_id := 0
	if member == P.HOST_ID:
		if said.size() >= 4 and said.size() % 4 == 0:
			next_id = said.decode_u32(0)
			for at in range(4, said.size(), 4):
				known[said.decode_u32(at)] = true
		if next_id < 2 or next_id > 0x7fffffff or known.size() > seat["size"] or known.size() != said.size() / 4 - 1 \
				or known.keys().any(func(id: int) -> bool: return id < 2 or id >= next_id):
			_refuse(link, P.Refusal.BAD_REQUEST, "The relay couldn't read that request to resume a room.")
			return
	if not _rooms.has(code):
		if _rooms.size() >= MAX_ROOMS:
			_refuse(link, P.Refusal.RELAY_FULL, "The relay is full right now. Try again in a bit.")
			return
		var made := _add_room(code, seat["game"], seat["size"], seat["nonce"], seat["opened"])
		made["stats"].rooms_resumed += 1
		made["away"][P.HOST_ID] = Time.get_ticks_msec() + P.SEAT_KEPT_MSEC
		_log("%s room %s resumed (%d rooms, %d peers)" % [seat["game"], code, _rooms.size(), _peers.size()])
	var room: Dictionary = _rooms[code]
	if member != P.HOST_ID:
		if not room["clients"].has(member) and (room["host"] != 0 or room["clients"].size() >= room["size"]):
			_refuse(link, P.Refusal.SEAT_GONE, "You were away too long and lost your place in the game.")
			return
		_replace(room["clients"].get(member, 0))
		room["clients"][member] = link
		_seat_link(link, code, member)
		if room["host"] != 0:
			_welcome_back(room, member)
	else:
		var waited: bool = room["host"] == 0
		_replace(room["host"])
		room["host"] = link
		_seat_link(link, code, P.HOST_ID)
		_welcome_back(room, P.HOST_ID)
		if waited:
			# The host's word is final on who's in its game.
			room["next_id"] = next_id
			for c: int in room["clients"].keys():
				if known.has(c):
					_welcome_back(room, c)
				else:
					var stranger: int = room["clients"][c]
					room["clients"].erase(c)
					_unseat_link(stranger)
					_refuse(stranger, P.Refusal.SEAT_GONE, "You lost your place in the game.")
			for c: int in known:
				if not room["clients"].has(c):
					room["clients"][c] = 0
					room["away"][c] = Time.get_ticks_msec() + P.SEAT_KEPT_MSEC
		else:
			# We never lost the room; tell the host what it missed.
			for c: int in known:
				if not room["clients"].has(c):
					_send(link, P.with_id(P.PEER_OUT, c))
			for c: int in room["clients"]:
				if not known.has(c):
					_send(link, P.with_id(P.PEER_IN, c))
	room["peak"] = maxi(room["peak"], room["clients"].size() + 1)


func _welcome_back(room: Dictionary, member: int) -> void:
	var link: int = room["host"] if member == P.HOST_ID else room["clients"][member]
	room["away"].erase(member)
	_send(link, PackedByteArray([P.RESUMED]))
	if room["held"].has(member):
		for h: Array in room["held"][member]["packets"]:
			_send(link, h[0], h[1], h[2])
	room["held"].erase(member)


## Keep a packet for a player who hasn't resumed yet.
func _hold(room: Dictionary, member: int, bytes: PackedByteArray, channel: int, flags: int) -> void:
	var held: Dictionary = room["held"].get_or_add(member, {"bytes": 0, "packets": []})
	held["packets"].append([bytes, channel, flags])
	held["bytes"] += bytes.size()
	if held["bytes"] > MAX_HELD:
		_give_up_seat(room, member)


## A player who should have resumed didn't: they've left.
func _give_up_seat(room: Dictionary, member: int) -> void:
	room["clients"].erase(member)
	room["away"].erase(member)
	room["held"].erase(member)
	_send(room["host"], P.with_id(P.PEER_OUT, member))


## Forget the connection someone had before they resumed on another.
func _replace(link: int) -> void:
	if link != 0:
		var peer: ENetPacketPeer = _peers[link]
		_unseat_link(link)
		peer.peer_disconnect_now(P.Bye.OVER)
		_drop(peer)


## While stopping, newcomers are sent on to the next relay too.
func _turned_away_by_stop(link: int) -> bool:
	if _stop_from < 0:
		return false
	if _keeps_rooms and _versions[link] >= 3:
		_send(link, _move)
		_peers[link].peer_disconnect_later(P.Bye.MOVED)
	else:
		_refuse(link, P.Refusal.RESTARTING, "The relay is restarting. Try again in a bit.")
	return true


func _hand_over_if_ready(code: String) -> void:
	if _rooms.has(code) and _stop_from >= 0 and _rooms[code]["pausing"].is_empty():
		_hand_over(code)


## Everyone has stopped sending (or had their chance): deliver what's left,
## then let go of them. The next relay hears about the room from them.
func _hand_over(code: String) -> void:
	var room: Dictionary = _rooms[code]
	var whole: bool = room["pausing"].is_empty() and room["away"].is_empty()
	for link: int in _links_in(room):
		_unseat_link(link)
		_handed_over[link] = true
		_peers[link].peer_disconnect_later(P.Bye.MOVED if whole else P.Bye.MOVED_LOSSY)
	_rooms.erase(code)
	_log("%s room %s handed over%s (%d rooms left)" % [room["game"], code, "" if whole else ", not everything delivered", _rooms.size()])


## A room with nobody in it yet.
func _add_room(code: String, game: String, size: int, nonce: PackedByteArray, opened: int) -> Dictionary:
	var room := {
		"game": game, # game id
		"nonce": nonce, # tells it from any other room that has had this code
		"size": size, # max clients
		"keeps": true, # survives a restart: its host can resume (version 3)
		"host": 0, # the host's link; 0 while we wait for them to resume
		"clients": {}, # member -> link, 0 while we wait
		"next_id": 2,
		"away": {}, # member -> msec, when we stop waiting for them
		"held": {}, # member -> {"bytes", "packets": [[bytes, channel, flags]...]} for when they're back
		"pausing": {}, # link -> channels it hasn't said PAUSED on (while stopping)
		# and for metrics:
		"stats": metrics.game(game),
		"opened": opened, # unix time
		"peak": 1, # most machines at once
	}
	_rooms[code] = room
	return room


## The connections in this room, the host's first.
func _links_in(room: Dictionary) -> Array:
	return ([room["host"]] + room["clients"].values()).filter(func(link: int) -> bool: return link != 0)


func _seat_link(link: int, code: String, member: int) -> void:
	_room_of[link] = code
	_member_of[link] = member


func _unseat_link(link: int) -> void:
	_room_of.erase(link)
	_member_of.erase(link)


## Tell a player what to RESUME with, if they and their host know how.
func _give_seat(link: int, code: String, room: Dictionary, member: int) -> void:
	if _versions[link] >= 3 and room["keeps"]:
		var out := PackedByteArray([P.SEAT])
		out.append_array(_seat(code, room, member))
		_send(link, out)


## nonce (8), opened u32, member u32, size u8, code, game id, then the HMAC of
## all that.
func _seat(code: String, room: Dictionary, member: int) -> PackedByteArray:
	var s: PackedByteArray = room["nonce"].duplicate()
	s.resize(17)
	s.encode_u32(8, room["opened"])
	s.encode_u32(12, member)
	s[16] = room["size"]
	s.append_array(code.to_ascii_buffer())
	s.append_array(room["game"].to_ascii_buffer())
	s.append_array(_crypto.hmac_digest(HashingContext.HASH_SHA256, key, s))
	return s


## What a seat says, or {} if it wasn't signed with our key.
func _read_seat(s: PackedByteArray) -> Dictionary:
	if s.size() < MIN_SEAT:
		return {}
	var body := s.slice(0, -32)
	if not _crypto.constant_time_compare(_crypto.hmac_digest(HashingContext.HASH_SHA256, key, body), s.slice(-32)):
		return {}
	return {
		"nonce": body.slice(0, 8), "opened": body.decode_u32(8), "member": body.decode_u32(12), "size": body[16],
		"code": body.slice(17, 17 + P.CODE_LEN).get_string_from_ascii(),
		"game": body.slice(17 + P.CODE_LEN).get_string_from_ascii(),
	}


## The game id at the end of a HOST or JOIN packet, or "" if there isn't a
## valid one.
func _game_id(p: PackedByteArray, from: int) -> String:
	if p.size() <= from or p.size() > from + P.MAX_GAME_ID:
		return ""
	var game := p.slice(from).get_string_from_ascii()
	return game if P.valid_game_id(game) and game.length() == p.size() - from else ""


## This connection is gone, and its player with it.
func _leave(link: int) -> void:
	if not _room_of.has(link):
		return
	var code: String = _room_of[link]
	var member: int = _member_of[link]
	var room: Dictionary = _rooms[code]
	_unseat_link(link)
	if member == P.HOST_ID:
		room["host"] = 0
		_close_room(code)
		return
	room["clients"].erase(member)
	if room["host"] != 0:
		_send(room["host"], P.with_id(P.PEER_OUT, member))
	if room["pausing"].erase(link):
		_hand_over_if_ready(code)


## No host, no game: send everyone home.
func _close_room(code: String) -> void:
	var room: Dictionary = _rooms[code]
	for link: int in _links_in(room):
		_unseat_link(link)
		_peers[link].peer_disconnect_later(P.Bye.OVER)
	_rooms.erase(code)
	_ended[room["nonce"].hex_encode()] = Time.get_ticks_msec()
	var stats: Metrics.Game = room["stats"]
	stats.rooms_closed += 1
	stats.duration.observe(maxf(Time.get_unix_time_from_system() - room["opened"], 0.0))
	stats.peak.observe(room["peak"])
	_log("%s room %s closed (%d rooms, %d peers)" % [room["game"], code, _rooms.size(), _peers.size() - 1])


func _drop(peer: ENetPacketPeer) -> void:
	var link: int = _links[peer]
	_links.erase(peer)
	_peers.erase(link)
	_versions.erase(link)
	_handed_over.erase(link)
	metrics.connections_closed += 1


func _version_ok(link: int, p: PackedByteArray) -> bool:
	if p.size() < 3:
		return false
	var version := p.decode_u16(1)
	if version < P.MIN_VERSION or version > P.VERSION:
		_refuse(link, P.Refusal.OUTDATED, "This game and the relay speak different versions (game %d, relay %d). Update the game." % [version, P.VERSION])
		return false
	_versions[link] = version
	return true


func _refuse(link: int, why: P.Refusal, reason: String) -> void:
	metrics.refusals[why] += 1
	var out := PackedByteArray([P.ERROR, why])
	out.append_array(reason.to_utf8_buffer())
	_send(link, out)
	_peers[link].peer_disconnect_later(P.Bye.OVER)


func _send(link: int, bytes: PackedByteArray, channel: int = 0, flags: int = ENetPacketPeer.FLAG_RELIABLE) -> void:
	var peer: ENetPacketPeer = _peers.get(link)
	if peer != null:
		peer.send(mini(channel, peer.get_channels() - 1), bytes, flags)


func _new_code() -> String:
	while true:
		var c := ""
		for i in P.CODE_LEN:
			c += P.CODE_CHARS[_rng.randi_range(0, P.CODE_CHARS.length() - 1)]
		if not _rooms.has(c):
			return c
	return ""


func _log(text: String) -> void:
	if not quiet:
		print("[%s] %s" % [Time.get_datetime_string_from_system(true), text])
