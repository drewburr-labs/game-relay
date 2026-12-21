extends RefCounted
## A Godot game's side of the relay. Copy this file and relay_protocol.gd into
## your game (keep them side by side) and you can host and join rooms by code.
##
##   var relay := RelayClient.new()
##   relay.host(P.HOST_NAME, P.PORT, "my-game", 3)     # or join(..., "my-game", code)
##   # every frame:
##   for ev in relay.poll():
##       match ev[0]:
##           "room": print("tell your friends: ", ev[1])   # host only
##           "joined": print("in, my id is ", ev[1])       # host gets 1
##           "peer_in", "peer_out": pass                   # host: ev[1] is the client id
##           "data": handle(ev[1], ev[2], ev[3])            # from id, bytes, channel
##           "resuming": pass                              # lost the relay; getting back in by itself
##           "resumed": if not ev[1]: ask_for_everything() # back; false: packets may have been lost
##           "refused": print(ev[2])                        # ev[1] is a P.Refusal
##           "failed", "closed": pass                      # couldn't connect / the game is over
##   relay.send(P.HOST_ID, bytes)    # client -> host; host: a client id, or 0 for every client
##
## If the relay restarts or crashes, or the connection to it breaks (nothing
## heard for P.DROP_AFTER_MSEC), the client finds its way back to the same room
## with the same id. Meanwhile is_linked() stays true and send() keeps reliable
## packets for later; unreliable ones are dropped. A game that handles neither
## "resuming" nor "resumed" just sees a stall.
##
## Events arrive in order. After "refused", "failed" or "closed" the client is
## closed and poll() returns nothing more. It doesn't use Godot's high-level
## multiplayer (RPCs, MultiplayerSynchronizer); you send bytes yourself.

const P = preload("relay_protocol.gd")
const CONNECT_TIMEOUT_MS := 8000 # to reach the relay at all; once in, see P.DROP_AFTER_MSEC
const RETRY_MS := 2000 # while resuming: how long each try to connect gets
const MOVE_TIMEOUT_MS := 10000 # for the relay to let go of us once it has said MOVE
const MAX_QUEUED := 16 * 1024 * 1024 # bytes kept by send() while resuming

## How long to try to get back in before "closed", in msec: when the relay said
## it was restarting, and when it just stopped answering (which already took
## P.DROP_AFTER_MSEC to notice). 0 gives up at once.
var resume_after_move_ms := 60000
var resume_after_loss_ms := 20000

var is_host := false
var my_id := 0 # 1 for the host, once "joined" has arrived
var room_code := ""
var room_clients := 0 # how many clients the room takes (host)
var channels := 1

var _conn: ENetConnection
var _server: ENetPacketPeer
var _hello := PackedByteArray() # what to say once connected: HOST, JOIN or RESUME
var _address := ""
var _port := 0
var _seat := PackedByteArray() # what the relay gave us to RESUME with
var _clients := {} # host: the ids in the room, as far as we've heard
var _next_id := 2 # host: the lowest id never seen
var _away := false # in a room but not connected to it: send() queues
var _intact := true # nothing sent reliably has been lost since we went away
var _give_up_ms := 0 # when to stop trying to get (back) in; 0: not trying again
var _try_ms := 0 # when this try to connect began
var _met := false # this try reached a relay
var _seated := false # and it has us in our seat, so game packets are passing
var _let_go_ms := 0 # when to stop waiting for the relay to let go, after MOVE
var _queue: Array = [] # [to, payload, channel, flags] for when we're back
var _queued := 0 # bytes
var _linked := false
var _closed := false
var _started_ms := 0
var _events: Array = []


## Open a room for up to `clients` players besides you. "room" brings its code.
func host(address: String, port: int, game_id: String, clients: int, channel_count: int = 1) -> Error:
	if not P.valid_game_id(game_id):
		return ERR_INVALID_PARAMETER
	is_host = true
	_hello = P.host_request(game_id, clients)
	return _connect(address, port, channel_count)


## Join the room with this code (any case, stray spaces are fine).
func join(address: String, port: int, game_id: String, code: String, channel_count: int = 1) -> Error:
	if not P.valid_game_id(game_id):
		return ERR_INVALID_PARAMETER
	var c := P.normalize_code(code)
	if c == "":
		return ERR_INVALID_PARAMETER
	room_code = c
	_hello = P.join_request(game_id, c)
	return _connect(address, port, channel_count)


func _connect(address: String, port: int, channel_count: int) -> Error:
	channels = clampi(channel_count, 1, P.MAX_CHANNELS)
	_address = address
	_port = port
	_started_ms = Time.get_ticks_msec()
	return _dial()


## Start connecting to _address, on a new socket.
func _dial() -> Error:
	_hang_up()
	_met = false
	_seated = false
	_let_go_ms = 0
	_try_ms = Time.get_ticks_msec()
	_conn = ENetConnection.new()
	var err := _conn.create_host(1, channels)
	if err != OK:
		_conn = null
		return err
	_server = _conn.connect_to_host(_address, _port, channels)
	if _server == null:
		_hang_up()
		return ERR_CANT_CONNECT
	P.set_drop_timeout(_server)
	return OK


func _hang_up() -> void:
	if _conn != null:
		_conn.destroy()
	_conn = null
	_server = null


## True once the relay has put us in a room, and while we're getting back in.
func is_linked() -> bool:
	return _linked and not _closed


## True while we're in a room but cut off from it, from "resuming" to "resumed".
func is_resuming() -> bool:
	return _away and not _closed


## Everything that has happened since the last poll (see the top of the file).
func poll() -> Array:
	if _closed or _hello.is_empty(): # finished, or not told to host or join yet
		return _take_events()
	if _conn != null:
		_serve()
	var now := Time.get_ticks_msec()
	if _closed:
		pass
	elif _let_go_ms > 0:
		if now > _let_go_ms:
			_lost(P.Bye.MOVED_LOSSY)
	elif _give_up_ms > 0:
		# Trying again, until it works or it's been too long. Once a try reaches
		# a relay, that relay decides (it may be waiting for our host).
		if not _met or _conn == null:
			if now > _give_up_ms:
				_end("closed" if _linked else "failed")
			elif now - _try_ms > RETRY_MS:
				_dial()
	elif _conn == null or (not _linked and now - _started_ms > CONNECT_TIMEOUT_MS):
		_end("failed")
	return _take_events()


func _take_events() -> Array:
	var out := _events
	_events = []
	return out


## Handle what has arrived on this connection.
func _serve() -> void:
	var conn := _conn
	var ev: Array = _service()
	while ev[0] != ENetConnection.EVENT_NONE:
		match ev[0]:
			ENetConnection.EVENT_CONNECT:
				_met = true
				_server.send(0, _hello, ENetPacketPeer.FLAG_RELIABLE)
			ENetConnection.EVENT_RECEIVE:
				_receive(_server.get_packet(), ev[3])
			ENetConnection.EVENT_DISCONNECT:
				_lost(ev[2])
			ENetConnection.EVENT_ERROR:
				# The system refused to send or receive one packet. That's a lost
				# packet, not a lost connection: try again at the next poll. If it
				# goes on, ENet's timeout (P.DROP_AFTER_MSEC) ends it as usual.
				if _server.is_active() and _server.get_state() != ENetPacketPeer.STATE_DISCONNECTED:
					return
				_lost(P.Bye.LOST)
		if _conn != conn: # closed, or connecting anew
			return
		ev = _service()


## The connection is gone; `why` is a P.Bye. Get back in, if there's a way.
func _lost(why: int) -> void:
	_let_go_ms = 0
	var now := Time.get_ticks_msec()
	var moved := why == P.Bye.MOVED or why == P.Bye.MOVED_LOSSY
	if not _linked:
		# Not in a room yet. If the relay is restarting, ask the next one.
		if moved:
			_give_up_ms = now + resume_after_move_ms
		if _give_up_ms > now:
			_hang_up()
			_try_ms = now # (the next try is in RETRY_MS)
		else:
			_end("failed")
		return
	var patience := resume_after_move_ms if moved else resume_after_loss_ms
	if why == P.Bye.OVER or _seat.is_empty() or patience <= 0:
		_end("closed")
		return
	if not _away:
		_away = true
		_events.append(["resuming"])
	if _seated and why != P.Bye.MOVED:
		_intact = false
	if _give_up_ms == 0 or moved:
		_give_up_ms = now + patience
	_hello = P.resume_request(_seat, _next_id, _clients.keys()) if is_host else P.resume_request(_seat)
	# Try again almost at once, but don't pester a relay that's just turned us
	# away because it's still busy stopping.
	_try_ms = now - RETRY_MS + (100 if _seated else 500)
	_hang_up()


## On its own so tests/test_relay_send_error.gd can make it fail.
func _service() -> Array:
	return _conn.service(0)


func _receive(p: PackedByteArray, channel: int) -> void:
	if p.is_empty():
		return
	match p[0]:
		P.SEAT:
			_seat = p.slice(1)
		P.MOVE:
			if p.size() >= 3:
				if p.size() > 3:
					_address = p.slice(3).get_string_from_ascii()
				if p.decode_u16(1) > 0:
					_port = p.decode_u16(1)
				_let_go_ms = Time.get_ticks_msec() + MOVE_TIMEOUT_MS
				if _linked and not _away:
					_away = true
					_events.append(["resuming"])
				for c in channels:
					_server.send(c, PackedByteArray([P.PAUSED]), ENetPacketPeer.FLAG_RELIABLE)
		P.RESUMED:
			if _away:
				_back()
		P.ROOM:
			if is_host and p.size() == 2 + P.CODE_LEN:
				room_clients = p[1]
				room_code = p.slice(2).get_string_from_ascii()
				my_id = P.HOST_ID
				_linked = true
				_seated = true
				_give_up_ms = 0
				_events.append(["room", room_code])
				_events.append(["joined", my_id])
		P.JOINED:
			if not is_host and p.size() == 5:
				my_id = p.decode_u32(1)
				_linked = true
				_seated = true
				_give_up_ms = 0
				_events.append(["joined", my_id])
		P.ERROR:
			var why: int = p[1] if p.size() > 1 else P.Refusal.BAD_REQUEST
			_events.append(["refused", why, p.slice(2).get_string_from_utf8()])
			close()
		P.PEER_IN, P.PEER_OUT:
			if is_host and p.size() == 5:
				var id := p.decode_u32(1)
				if p[0] == P.PEER_IN:
					_clients[id] = true
					_next_id = maxi(_next_id, id + 1)
				else:
					_clients.erase(id)
				_events.append(["peer_in" if p[0] == P.PEER_IN else "peer_out", id])
		P.DATA:
			if p.size() >= 5:
				_events.append(["data", p.decode_u32(1), p.slice(5), channel])


## In our seat again: send what was kept.
func _back() -> void:
	_away = false
	_seated = true
	_give_up_ms = 0
	_events.append(["resumed", _intact])
	_intact = true
	var queue := _queue
	_queue = []
	_queued = 0
	for q: Array in queue:
		send(q[0], q[1], q[2], q[3])


func _end(event: String) -> void:
	_events.append([event])
	close()


## Send bytes through the relay. Host: `to` is a client id, or 0 for every
## client. Client: it always goes to the host. `flags` are ENetPacketPeer's:
## FLAG_RELIABLE, 0 (unreliable, in order) or FLAG_UNSEQUENCED.
func send(to: int, payload: PackedByteArray, channel: int = 0, flags: int = ENetPacketPeer.FLAG_RELIABLE) -> void:
	if not is_linked():
		return
	if _away:
		if flags & ENetPacketPeer.FLAG_RELIABLE:
			_queue.append([to, payload, channel, flags])
			_queued += payload.size()
			if _queued > MAX_QUEUED:
				_end("closed") # we could never catch up
		return
	var p := P.with_id(P.DATA, to)
	p.append_array(payload)
	_server.send(clampi(channel, 0, channels - 1), p, flags)


## Push queued packets out now rather than at the next poll().
func flush() -> void:
	if _conn != null and not _closed:
		_conn.flush()


## Round trip to the relay in msec (not to the other players: the relay
## doesn't see your game's packets, so measure that yourself), or -1. While
## resuming it's -1.
func relay_ping() -> int:
	if _server == null or _closed or _away:
		return -1
	return int(_server.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME))


## Leave. A host leaving closes its room and sends everyone in it home.
func close() -> void:
	if _conn != null:
		if _server != null and _server.is_active():
			_server.peer_disconnect_now() # tell the relay at once, so the room closes
		_conn.flush()
	_hang_up()
	_queue = []
	_closed = true
