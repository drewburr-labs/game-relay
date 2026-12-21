extends SceneTree
## Entry point for the relay server; the Docker image runs this. From this
## folder:
##   godot --headless --path . --script res://run_relay.gd -- [--port=24680] [--bind=*]
##       [--metrics-port=24681] [--metrics-bind=*] [--stop-file=PATH]
## With --metrics-port it also serves its metrics over HTTP on that TCP port
## (relay_metrics_http.gd). Keep that port private: only the UDP port needs
## to face the internet.
##
## With the environment variable RELAY_KEY set (a secret of 16 characters or
## more, the same at every start), games carry on after the relay restarts.
## Godot can't catch SIGTERM, so to stop it properly, create the file named by
## --stop-file: it hands its rooms over and quits within 6 s. relay.sh, which
## the image runs, does that on SIGTERM.

const RelayServer = preload("relay_server.gd")
const MetricsHttp = preload("relay_metrics_http.gd")
const P = preload("relay_protocol.gd")


func _initialize() -> void:
	var port := P.PORT
	var bind := "*"
	var metrics_port := 0
	var metrics_bind := "*"
	var stop_file := ""
	for a: String in OS.get_cmdline_user_args():
		if a.begins_with("--port="):
			port = int(a.trim_prefix("--port="))
		elif a.begins_with("--bind="):
			bind = a.trim_prefix("--bind=")
		elif a.begins_with("--metrics-port="):
			metrics_port = int(a.trim_prefix("--metrics-port="))
		elif a.begins_with("--metrics-bind="):
			metrics_bind = a.trim_prefix("--metrics-bind=")
		elif a.begins_with("--stop-file="):
			stop_file = a.trim_prefix("--stop-file=")
	var relay := RelayServer.new()
	relay.key = OS.get_environment("RELAY_KEY").to_utf8_buffer()
	if relay.key.is_empty():
		print("RELAY_KEY isn't set: games will end when the relay restarts")
	elif relay.key.size() < RelayServer.MIN_KEY:
		printerr("RELAY_KEY is too short: use %d characters or more" % RelayServer.MIN_KEY)
		quit(1)
		return
	var err := relay.start(port, bind)
	if err != OK:
		printerr("can't listen on udp %s:%d: %s" % [bind, port, error_string(err)])
		quit(1)
		return
	var http: MetricsHttp = null
	if metrics_port > 0:
		http = MetricsHttp.new()
		err = http.start(metrics_port, metrics_bind, relay.metrics_text)
		if err != OK:
			printerr("can't serve metrics on tcp %s:%d: %s" % [metrics_bind, metrics_port, error_string(err)])
			quit(1)
			return
		print("[%s] metrics on http://%s:%d/metrics" % [Time.get_datetime_string_from_system(true), metrics_bind, metrics_port])
	# Poll, and nap whenever nothing came in: 1 ms while games are running
	# (that's all the latency it adds), 10 ms once it's been quiet for a
	# second, so an empty relay costs next to no CPU. Metrics requests are
	# looked at every 20 ms at most; they're in no hurry.
	var last_report := Time.get_ticks_msec()
	var quiet_since := Time.get_ticks_msec()
	var last_http := 0
	var last_stop_check := 0
	while true:
		if relay.poll() > 0:
			quiet_since = Time.get_ticks_msec()
		else:
			OS.delay_msec(1 if Time.get_ticks_msec() - quiet_since < 1000 else 10)
		if http != null and Time.get_ticks_msec() - last_http >= 20:
			last_http = Time.get_ticks_msec()
			http.poll()
		if stop_file != "" and Time.get_ticks_msec() - last_stop_check >= 100:
			last_stop_check = Time.get_ticks_msec()
			if FileAccess.file_exists(stop_file):
				relay.begin_stop()
		if relay.is_stopped():
			relay.stop()
			print("[%s] stopped" % Time.get_datetime_string_from_system(true))
			quit(0)
			return
		if Time.get_ticks_msec() - last_report > 600000:
			last_report = Time.get_ticks_msec()
			print("[%s] %d rooms, %d peers" % [Time.get_datetime_string_from_system(true), relay.room_count(), relay.peer_count()])
