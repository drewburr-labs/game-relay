extends SceneTree
## A player whose connection goes quiet for a while, as on a Wi-Fi or mobile
## drop-out, is still in the game when it comes back: neither the relay nor
## the player's own end gives up on the other before P.DROP_AFTER_MSEC. With
## ENet's default patience both would have hung up within about 8 s.
##   godot --headless --path . --script tests/test_relay_timeout.gd

const RelayServer = preload("res://relay_server.gd")
const RelayClient = preload("res://relay_client.gd")
const RP = preload("res://relay_protocol.gd")
const Watchdog = preload("res://tests/watchdog.gd")

## Fails the run, saying where it was, if it takes longer than this; a normal
## run takes about 13 s, nearly all of it the silence.
const TIME_LIMIT := 40

const AT := "127.0.0.1"
const SILENCE_MSEC := 12000 # well past ENet's default, well short of ours

var _failed := 0
var _ok_before := 0
var _section_from := Time.get_ticks_msec()
var _current := ""
var _watchdog: Watchdog
var _relay: RelayServer
var _clients: Array[RelayClient] = []
var _logs := {} # RelayClient -> its events so far


func _init() -> void:
	_watchdog = Watchdog.new(TIME_LIMIT, func() -> String: return _current)
	var started := Time.get_ticks_msec()
	_relay = RelayServer.new()
	_relay.quiet = true
	_check(_relay.start(0, AT) == OK, "the relay should start")
	var port := _relay.conn.get_local_port()

	_current = "a room with a player in it"
	var host := _client()
	var player := _client()
	host.host(AT, port, "quiet-test", 2)
	_check(_until(func() -> bool: return host.room_code != ""), "the host opens a room")
	player.join(AT, port, "quiet-test", host.room_code)
	_check(_until(func() -> bool: return player.is_linked() and _saw(host, "peer_in")), "the player joins")
	# Talk for a moment, so ENet learns how fast the line is, as it would in a game.
	var talking_until := Time.get_ticks_msec() + 1000
	_until(func() -> bool:
		player.send(RP.HOST_ID, PackedByteArray([0]))
		return Time.get_ticks_msec() > talking_until, 2000)
	_report()

	_current = "the player goes quiet for %d s" % (SILENCE_MSEC / 1000)
	var end := Time.get_ticks_msec() + SILENCE_MSEC
	while Time.get_ticks_msec() < end:
		_pump([player]) # the relay and host carry on; the player hears and says nothing
		OS.delay_msec(5)
	_check(_relay.peer_count() == 2 and _relay.room_count() == 1, "the relay still has both, in their room")
	_check(not _saw(host, "peer_out"), "the host wasn't told the player left")
	_report()

	_current = "the player comes back"
	_logs[host].clear()
	_pump()
	_check(player.is_linked() and not _saw(player, "closed"), "the player's end didn't give up on the relay")
	player.send(RP.HOST_ID, "back".to_utf8_buffer())
	host.send(0, "welcome back".to_utf8_buffer())
	_check(_until(func() -> bool: return _got(host, "back") and _got(player, "welcome back")), "and both can talk again")
	_report()

	_relay.stop()
	print("\n%s in %.1f s" % ["ALL TESTS PASSED" if _failed == 0 else "%d TEST(S) FAILED" % _failed, (Time.get_ticks_msec() - started) / 1000.0])
	_watchdog.stop()
	quit(1 if _failed > 0 else 0)


func _client() -> RelayClient:
	var c := RelayClient.new()
	_clients.append(c)
	_logs[c] = []
	return c


func _saw(c: RelayClient, kind: String) -> bool:
	return _logs[c].any(func(e: Array) -> bool: return e[0] == kind)


func _got(c: RelayClient, text: String) -> bool:
	return _logs[c].any(func(e: Array) -> bool: return e[0] == "data" and e[2].get_string_from_utf8() == text)


## One turn of the relay and every client but those in `skip`.
func _pump(skip: Array = []) -> void:
	_relay.poll()
	for c in _clients:
		if not skip.has(c):
			_logs[c].append_array(c.poll())


## Keep everything turning until `cond` holds, up to `msec`.
func _until(cond: Callable, msec := 3000) -> bool:
	var end := Time.get_ticks_msec() + msec
	while Time.get_ticks_msec() < end:
		_pump()
		if cond.call():
			return true
		OS.delay_msec(1)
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
