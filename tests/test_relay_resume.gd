extends SceneTree
## Rooms outlive the relay: players carry on in the same room, with the same
## ids, on the relay that replaces it. After a planned stop nothing sent
## reliably is lost, doubled or out of order; after a crash they get back in
## and are told something may be missing. Version 2 games still work, and are
## told at once when the relay stops.
##   godot --headless --path . --script tests/test_relay_resume.gd

const RelayServer = preload("res://relay_server.gd")
const RelayClient = preload("res://relay_client.gd")
const RP = preload("res://relay_protocol.gd")
const Watchdog = preload("res://tests/watchdog.gd")

## Fails the run, saying where it was, if it takes longer than this; a normal
## run takes about 7 s, most of it waiting to try again.
const TIME_LIMIT := 50

const AT := "127.0.0.1"
const GAME := "resume-test"

var KEY := "a test key that is long enough".to_utf8_buffer()

var _failed := 0
var _ok_before := 0
var _section_from := Time.get_ticks_msec()
var _current := ""
var _watchdog: Watchdog
var _relay: RelayServer # null while there's none running
var _port := 0
var _clients: Array[RelayClient] = []
var _logs := {} # RelayClient -> its events so far


func _init() -> void:
	_watchdog = Watchdog.new(TIME_LIMIT, func() -> String: return _current)
	var started := Time.get_ticks_msec()
	_planned_restart()
	_move_elsewhere()
	_crash()
	_broken_link()
	_missing_players()
	_without_the_key()
	_version_2()
	_nonsense()
	print("\n%s in %.1f s" % ["ALL TESTS PASSED" if _failed == 0 else "%d TEST(S) FAILED" % _failed, (Time.get_ticks_msec() - started) / 1000.0])
	_watchdog.stop()
	quit(1 if _failed > 0 else 0)


func _planned_restart() -> void:
	_current = "a planned restart under steady traffic loses nothing"
	_start(KEY)
	var room := _room(2, 2)
	var host: RelayClient = room[0]
	var code := host.room_code
	var ids: Array = [room[1].my_id, room[2].my_id]
	var sent := {} # client -> count sent on each of its 2 channels
	for c: RelayClient in room:
		sent[c] = 0
	var talk := func() -> void:
		for c: RelayClient in room:
			for channel in 2:
				c.send(0 if c.is_host else RP.HOST_ID, var_to_bytes([sent[c], channel]), channel)
			sent[c] += 1
	_run(300, talk)
	_relay.begin_stop()
	var late := _client()
	late.join(AT, _port, GAME, code) # someone turns up while it's stopping
	_check(_until(func() -> bool:
		talk.call()
		return _relay.is_stopped()), "the relay finishes stopping")
	_check(_relay.peer_count() == 0, "with nobody left on it")
	_relay.stop()
	_relay = null
	_check(host.is_linked() and host.is_resuming() and host.relay_ping() == -1, "the host is still in the game, but knows it's cut off")
	_run(400, talk)
	_start(KEY, _port)
	_check(_until(func() -> bool:
		talk.call()
		return room.all(func(c: RelayClient) -> bool: return _saw(c, "resumed")), 8000), "everyone gets back in")
	_run(200, talk)
	for c: RelayClient in room:
		_check(_saw(c, "resuming") and _events(c, "resumed") == [["resumed", true]], "told once that they're back with nothing lost (%s)" % [_events(c, "resumed")])
		_check(not _saw(c, "closed") and not _saw(c, "peer_out"), "and nobody left")
	_check(host.room_code == code and [room[1].my_id, room[2].my_id] == ids and _relay.room_count() == 1, "same room, same ids")
	_until(func() -> bool: return _in_order(host, ids[0]) == sent[room[1]] and _in_order(room[2], 1) == sent[host])
	for i in 2:
		_check(_in_order(host, ids[i]) == sent[room[i + 1]], "the host got all %d of player %d's packets, once, in order (%d)" % [sent[room[i + 1]], ids[i], _in_order(host, ids[i])])
		_check(_in_order(room[i + 1], RP.HOST_ID) == sent[host], "player %d got all %d of the host's (%d)" % [ids[i], sent[host], _in_order(room[i + 1], RP.HOST_ID)])
	_check(_until(func() -> bool: return _saw(late, "refused") or _saw(late, "joined"), 5000), "the latecomer gets an answer from the new relay")
	_check(_events(late, "refused").any(func(e: Array) -> bool: return e[1] == RP.Refusal.ROOM_FULL), "and it's that the room is full (%s)" % [_logs[late]])
	_check(_relay.metrics_text().contains("relay_rooms_resumed_total{game=\"%s\"} 1\n" % GAME), "the metrics count the room as resumed")
	_report()

	_current = "the resumed room works like any other"
	room[1].close()
	_check(_until(func() -> bool: return _saw(host, "peer_out")), "a player leaves")
	var fresh := _client()
	fresh.join(AT, _port, GAME, code)
	_check(_until(func() -> bool: return fresh.is_linked()), "another joins with the same code")
	_check(fresh.my_id > ids.max(), "and gets an id nobody had before (%d)" % fresh.my_id)
	host.close()
	_check(_until(func() -> bool: return _saw(fresh, "closed") and _saw(room[2], "closed")), "the host leaving ends it")
	_check(not _saw(fresh, "resuming"), "for good: nobody tries to resume")
	_report()
	_finish()


func _move_elsewhere() -> void:
	_current = "a relay can hand its rooms to one at another address"
	_start(KEY)
	var room := _room(1)
	var old := _relay
	_start(KEY)
	old.begin_stop(AT, _port)
	_check(_until(func() -> bool:
		old.poll()
		return _saw(room[0], "resumed") and _saw(room[1], "resumed")), "the players move over")
	_check(_relay.room_count() == 1 and _talk(room), "and can talk")
	old.stop()
	_report()
	_finish()


func _crash() -> void:
	_current = "after a crash everyone gets back in, and is told"
	_start(KEY)
	var room := _room(2)
	_impatient(room)
	_relay.conn.destroy() # not a word to anyone
	_relay.conn = null
	_start(KEY, _port)
	_check(_until(func() -> bool: return room.all(func(c: RelayClient) -> bool: return _saw(c, "resumed")), 10000), "all three are back")
	for c: RelayClient in room:
		_check(_events(c, "resumed") == [["resumed", false]], "knowing something may be lost")
	_check(not _saw(room[0], "peer_out") and _talk(room), "nobody left, and they can talk")
	_report()
	_finish()


func _broken_link() -> void:
	_current = "a player, then the host, loses only their own connection"
	_start(KEY)
	var room := _room(1)
	for c: RelayClient in [room[1], room[0]]:
		c._conn = null # their end forgets; the relay thinks they're still there
		c._lost(RP.Bye.LOST)
		_check(_until(func() -> bool: return _saw(c, "resumed")), "back in on a new one")
	_check(not _saw(room[0], "peer_out") and not _saw(room[1], "closed") and _relay.room_count() == 1 and _relay.peer_count() == 2, "nobody else noticed")
	_check(_talk(room), "and they can talk")
	_report()

	_current = "a host that missed someone joining is told when it's back"
	var host: RelayClient = room[0]
	host._clients = {77: true}
	host._next_id = 78
	host._conn = null
	host._lost(RP.Bye.LOST)
	_check(_until(func() -> bool: return _saw(host, "peer_out") and _events(host, "peer_in").size() == 2), "who came and who went")
	_check(_events(host, "peer_out") == [["peer_out", 77]] and _events(host, "peer_in")[1] == ["peer_in", room[1].my_id], "correctly")
	_report()
	_finish()


func _missing_players() -> void:
	_current = "packets wait for a player who's slower to get back"
	_start(KEY)
	var room := _room(2)
	var host: RelayClient = room[0]
	var slow: RelayClient = room[1]
	var gone: RelayClient = room[2]
	_restart()
	_check(_until(func() -> bool: return _saw(host, "resumed"), 6000, [slow, gone]), "the host is back first")
	host.send(0, "to all".to_utf8_buffer())
	host.send(slow.my_id, "to you".to_utf8_buffer())
	host.send(slow.my_id, "never mind".to_utf8_buffer(), 0, 0) # unreliable: not kept
	_run(100, Callable(), [slow, gone])
	_check(_until(func() -> bool: return _texts(slow).size() >= 2, 6000, [gone]), "the slow one is back")
	_check(_texts(slow) == ["to all", "to you"], "and gets what it missed (%s)" % [_texts(slow)])
	_check(not _saw(host, "peer_out"), "the third is still expected")
	_expire(host.room_code)
	_check(_until(func() -> bool: return _saw(host, "peer_out"), 3000, [gone]), "until its time is up")
	_check(_events(host, "peer_out") == [["peer_out", gone.my_id]], "and the host is told")
	_check(_until(func() -> bool: return _saw(gone, "refused"), 6000), "after that it can't get back in")
	_check(_events(gone, "refused")[0][1] == RP.Refusal.SEAT_GONE, "because its seat is gone")
	_report()

	_current = "a host that never comes back ends the room"
	_restart()
	_check(_until(func() -> bool: return _relay.room_count() == 1 and _relay.peer_count() == 1, 6000, [host]), "the player waits for the host")
	var early := _client()
	early.join(AT, _port, GAME, host.room_code)
	_check(_until(func() -> bool: return _saw(early, "refused"), 3000, [host]), "nobody can join meanwhile")
	_check(_events(early, "refused")[0][1] == RP.Refusal.RESTARTING, "they're told to try again")
	_expire(host.room_code)
	_check(_until(func() -> bool: return _saw(slow, "closed"), 3000, [host]), "the player is sent home")
	_check(_until(func() -> bool: return _saw(host, "refused"), 6000) and _relay.room_count() == 0, "and the host can't bring the room back after that")
	_report()
	_finish()


func _without_the_key() -> void:
	_current = "a relay with another key takes nobody's word"
	_start(KEY)
	var room := _room(1)
	_relay.begin_stop()
	_until(func() -> bool: return _relay.is_stopped())
	_relay.stop()
	_start("not the same key at all".to_utf8_buffer(), _port)
	_check(_until(func() -> bool: return _saw(room[0], "refused") and _saw(room[1], "refused"), 6000), "both are refused")
	_check(_relay.room_count() == 0, "and there's no room")
	_finish()
	_report()

	_current = "a relay without a key closes its rooms when it stops"
	_start(PackedByteArray())
	room = _room(1)
	_relay.begin_stop()
	_check(_until(func() -> bool: return _saw(room[0], "closed") and _saw(room[1], "closed"), 1000), "everyone is told at once")
	_check(not _saw(room[0], "resuming") and not _saw(room[1], "resuming"), "and nobody tries to resume")
	_report()
	_finish()


func _version_2() -> void:
	_current = "version 2 games still work, and end cleanly when the relay stops"
	_start(KEY)
	var old := _room(1, 1, 2)
	_check(_talk(old), "two old games can play")
	_check(old[0]._seat.is_empty() and old[1]._seat.is_empty(), "without being sent anything they don't know")
	var host := _client()
	host.host(AT, _port, GAME, 3)
	_until(func() -> bool: return host.is_linked())
	var mixed := _client()
	mixed.join(AT, _port, GAME, host.room_code)
	mixed._hello.encode_u16(1, 2)
	_check(_until(func() -> bool: return mixed.is_linked() and _saw(host, "peer_in")), "an old player can join a new host")
	_relay.begin_stop()
	_check(_until(func() -> bool: return [old[0], old[1], mixed].all(func(c: RelayClient) -> bool: return _saw(c, "closed")), 1000), "all three old ones are told at once")
	_check(_saw(host, "peer_out") and not _saw(host, "closed"), "the new host hears its old player left, and carries on")
	_until(func() -> bool: return _relay.is_stopped())
	_relay.stop()
	_start(KEY, _port)
	_check(_until(func() -> bool: return _saw(host, "resumed"), 6000), "on the next relay")
	_report()

	_current = "players who vanished don't hold up a restart"
	var vanished := _room(1, 1, 2)
	_relay.begin_stop()
	var from := Time.get_ticks_msec()
	_check(_until(func() -> bool: return _relay.is_stopped(), 3000, vanished), "it doesn't wait for them")
	_check(Time.get_ticks_msec() - from < 2000, "for long (%d ms)" % (Time.get_ticks_msec() - from))
	_report()
	_finish()


func _nonsense() -> void:
	_current = "made-up and mangled requests to resume are refused"
	_start(KEY)
	var room := _room(1)
	var host_seat: PackedByteArray = room[0]._seat
	var requests: Array[PackedByteArray] = [
		PackedByteArray([RP.RESUME]), PackedByteArray([RP.RESUME, 3, 0]), PackedByteArray([RP.RESUME, 3, 0, 255]), PackedByteArray([RP.PAUSED]),
		RP.resume_request(PackedByteArray()),
		RP.resume_request(host_seat.slice(0, 40)),
		RP.resume_request(host_seat), # a host that doesn't say who's in its game
		RP.resume_request(host_seat, 1), RP.resume_request(host_seat, 5, [5]), RP.resume_request(host_seat, 5, [1]),
		RP.resume_request(host_seat, 5, [2, 2]), RP.resume_request(host_seat, 5, [2, 3, 4]), RP.resume_request(host_seat, 0xffffffff),
		RP.resume_request(host_seat, 5).slice(0, -1),
	]
	for i in host_seat.size(): # any one byte changed
		var forged := host_seat.duplicate()
		forged[i] ^= 1
		requests.append(RP.resume_request(forged, 3, [2]))
	var askers: Array[RelayClient] = []
	for r in requests:
		var c := _client()
		c.host(AT, _port, GAME, 1)
		c._hello = r
		askers.append(c)
	_check(_until(func() -> bool: return askers.slice(4).all(func(c: RelayClient) -> bool: return _saw(c, "refused"))), "all of them")
	_check(not askers.any(func(c: RelayClient) -> bool: return c.is_linked()), "none got in")
	_check(_relay.room_count() == 1 and room[0].is_linked() and _talk(room), "and the room they were after is fine")
	_report()
	_finish()


## Start a relay, in place of any that was there.
func _start(key: PackedByteArray, port := 0) -> void:
	_relay = RelayServer.new()
	_relay.quiet = true
	_relay.key = key
	_check(_relay.start(port, AT) == OK, "a relay should start")
	_port = _relay.conn.get_local_port()


## A planned restart.
func _restart() -> void:
	_relay.begin_stop()
	_until(func() -> bool: return _relay.is_stopped())
	_relay.stop()
	for c in _clients:
		_logs[c].clear()
	_start(KEY, _port)


## Tidy up after a section.
func _finish() -> void:
	for c in _clients:
		c.close()
	_clients.clear()
	_logs.clear()
	if _relay != null:
		_relay.stop()
	_relay = null


## A room with `players` in it besides its host: [host, player...].
func _room(players: int, channels := 1, version := RP.VERSION) -> Array:
	var room: Array = [_client()]
	room[0].host(AT, _port, GAME, players, channels)
	room[0]._hello.encode_u16(1, version)
	_check(_until(func() -> bool: return room[0].is_linked()), "a host opens a room")
	for i in players:
		var c := _client()
		c.join(AT, _port, GAME, room[0].room_code, channels)
		c._hello.encode_u16(1, version)
		_check(_until(func() -> bool: return c.is_linked() and _events(room[0], "peer_in").size() == i + 1), "a player joins")
		room.append(c)
	return room


func _client() -> RelayClient:
	var c := RelayClient.new()
	_clients.append(c)
	_logs[c] = []
	return c


## Have them notice a dead relay in 1 to 2 s instead of 20 to 30.
func _impatient(room: Array) -> void:
	for c: RelayClient in room:
		c._server.set_timeout(32, 1000, 2000)


## Run out the clock on everyone we're still waiting for.
func _expire(code: String) -> void:
	var away: Dictionary = _relay._rooms[code]["away"]
	for member: int in away:
		away[member] = 0


## True if the host's words reach every player and theirs reach the host.
func _talk(room: Array) -> bool:
	for c: RelayClient in room:
		c.send(0 if c.is_host else RP.HOST_ID, ("hi from %d" % c.my_id).to_utf8_buffer())
	return _until(func() -> bool: return room.slice(1).all(func(c: RelayClient) -> bool:
		return _texts(c).has("hi from 1") and _texts(room[0]).has("hi from %d" % c.my_id)))


func _events(c: RelayClient, kind: String) -> Array:
	return _logs[c].filter(func(e: Array) -> bool: return e[0] == kind)


func _saw(c: RelayClient, kind: String) -> bool:
	return not _events(c, kind).is_empty()


func _texts(c: RelayClient) -> Array:
	return _events(c, "data").map(func(e: Array) -> String: return e[2].get_string_from_utf8())


## How many of `from`'s numbered packets this client got on each channel, or
## -1 if any is missing, doubled or out of order, or a channel is behind.
func _in_order(c: RelayClient, from: int) -> int:
	var next := [0, 0]
	for e: Array in _logs[c]:
		if e[0] == "data" and e[1] == from:
			var m: Array = bytes_to_var(e[2])
			if m[0] != next[e[3]] or m[1] != e[3]:
				return -1
			next[e[3]] += 1
	return next[0] if next[0] == next[1] else -1


## One turn of the relay and every client but those in `skip`.
func _pump(skip: Array = []) -> void:
	if _relay != null:
		_relay.poll()
	for c in _clients:
		if not skip.has(c):
			_logs[c].append_array(c.poll())


## Keep everything turning for `msec`.
func _run(msec: int, each := Callable(), skip: Array = []) -> void:
	_until(func() -> bool:
		if each.is_valid():
			each.call()
		return false, msec, skip)


## Keep everything turning until `cond` holds, up to `msec`.
func _until(cond: Callable, msec := 3000, skip: Array = []) -> bool:
	var end := Time.get_ticks_msec() + msec
	while Time.get_ticks_msec() < end:
		_pump(skip)
		if cond.call():
			return true
		OS.delay_msec(2)
	return false


func _report() -> void:
	var now := Time.get_ticks_msec()
	print("%s  %5.1f s  %s" % ["ok  " if _failed == _ok_before else "FAIL", (now - _section_from) / 1000.0, _current])
	_ok_before = _failed
	_section_from = now


func _check(cond: bool, what: String) -> void:
	if not cond:
		_failed += 1
		print("      %s: %s" % [_current, what])
