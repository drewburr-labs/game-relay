extends SceneTree
## A packet the system refuses to send (ENet says EVENT_ERROR) is a lost
## packet, not a lost connection: the player stays in the game. If the line
## really is gone, ENet's timeout still ends it, errors or not.
## The errors are made up here (FlakyClient); the connections are real.
##   godot --headless --path . --script tests/test_relay_send_error.gd

const RelayServer = preload("res://relay_server.gd")
const RelayClient = preload("res://relay_client.gd")
const RP = preload("res://relay_protocol.gd")
const Watchdog = preload("res://tests/watchdog.gd")

## Fails the run, saying where it was, if it takes longer than this; a normal
## run takes about 4 s.
const TIME_LIMIT := 20

const AT := "127.0.0.1"


class FlakyClient extends RelayClient:
	var fail_next := 0 # this many service calls fail without doing anything
	var always_fail := false # ENet runs, but every quiet call reports an error
	var errors := 0

	func _service() -> Array:
		if fail_next > 0:
			fail_next -= 1
			errors += 1
			return [ENetConnection.EVENT_ERROR, null, 0, 0]
		var ev := super()
		if always_fail and ev[0] == ENetConnection.EVENT_NONE:
			errors += 1
			return [ENetConnection.EVENT_ERROR, null, 0, 0]
		return ev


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

	_current = "errors while connecting don't stop a host or a player getting in"
	var host := _client()
	var player := _client()
	host.fail_next = 5
	host.host(AT, port, "flaky-test", 2)
	_check(_until(func() -> bool: return host.room_code != ""), "the host opens a room")
	player.fail_next = 5
	player.join(AT, port, "flaky-test", host.room_code)
	_check(_until(func() -> bool: return player.is_linked() and _saw(host, "peer_in")), "the player joins")
	_report()

	_current = "one failed send, then a run of them, on each end"
	for c: FlakyClient in [host, player]:
		for n: int in [1, 200]:
			c.errors = 0
			c.fail_next = n
			_until(func() -> bool: return c.fail_next == 0)
			_check(c.errors == n and c.is_linked() and not _saw(c, "closed"), "still in after %d" % n)
	_check(_relay.peer_count() == 2 and _relay.room_count() == 1 and not _saw(host, "peer_out"), "the relay noticed nothing")
	player.send(RP.HOST_ID, "still here".to_utf8_buffer())
	host.send(0, "me too".to_utf8_buffer())
	_check(_until(func() -> bool: return _got(host, "still here") and _got(player, "me too")), "and both can still talk")
	_report()

	_current = "a line that's really gone still ends"
	for c: FlakyClient in [host, player]:
		c.always_fail = true
		c.resume_after_loss_ms = 500 # (getting back in has a test of its own)
		c._server.set_timeout(32, 1000, 2000) # (not the full 20 s)
	var end := Time.get_ticks_msec() + 8000
	while Time.get_ticks_msec() < end and not (_saw(host, "closed") and _saw(player, "closed")):
		for c in _clients: # the relay has stopped answering
			_logs[c].append_array(c.poll())
		OS.delay_msec(1)
	_check(_saw(host, "closed") and _saw(player, "closed"), "both are told it closed")
	_check(not host.is_linked() and host.poll().is_empty(), "and nothing more comes after")
	_report()

	_relay.stop()
	print("\n%s in %.1f s" % ["ALL TESTS PASSED" if _failed == 0 else "%d TEST(S) FAILED" % _failed, (Time.get_ticks_msec() - started) / 1000.0])
	_watchdog.stop()
	quit(1 if _failed > 0 else 0)


func _client() -> FlakyClient:
	var c := FlakyClient.new()
	_clients.append(c)
	_logs[c] = []
	return c


func _saw(c: RelayClient, kind: String) -> bool:
	return _logs[c].any(func(e: Array) -> bool: return e[0] == kind)


func _got(c: RelayClient, text: String) -> bool:
	return _logs[c].any(func(e: Array) -> bool: return e[0] == "data" and e[2].get_string_from_utf8() == text)


## One turn of the relay and every client.
func _pump() -> void:
	_relay.poll()
	for c in _clients:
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
