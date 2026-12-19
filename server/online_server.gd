extends Node

# Authoritative Twenty-One server: plain HTTP health checks and JSON over WebSocket on one port.
# The match engine runs only here; each client receives its own view with seat 0 meaning "you".

const MatchEngine = preload("res://scripts/match_engine.gd")
const WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
const CODE_LENGTH = 5
const PRESETS = ["duel", "classic", "hardcore", "madness", "pure"]
const MAX_CONNECTIONS = 400
const MAX_ROOMS = 150
const MAX_MESSAGE_BYTES = 4096
const MAX_HEADER_BYTES = 8192
const MAX_FAILED_JOINS = 8
const MAX_NAME_LENGTH = 14
const DEFAULT_NAME = "Игрок"

var turn_seconds = 30.0
var reconnect_seconds = 60.0
var continue_seconds = 12.0
var idle_continue_seconds = 45.0
var room_idle_seconds = 1800.0
var handshake_seconds = 10.0
var tcp = TCPServer.new()
var crypto = Crypto.new()
var connections = {}
var rooms = {}
var next_connection_id = 1
var matches_started = 0
var diagnostics_db = "unknown"
var diagnostics_elapsed = 30.0
var diagnostics_pending = false
var social_invites = {}
const MAX_BUFFER_BYTES = 65536
const REQUEST_BURST = 40.0
const REQUEST_RATE = 12.0

func _security_event(connection: Dictionary, reason: String) -> void:
	var now = Time.get_ticks_msec()
	if now - int(connection.get("security_last", -10000)) < 1000:
		return
	connection["security_last"] = now
	print(JSON.stringify({"event": "anticheat", "reason": reason, "connection": connection["id"], "player_id": connection.get("social_id", ""), "room": connection.get("room", ""), "unix": Time.get_unix_time_from_system()}))

func _allow_request(connection: Dictionary) -> bool:
	var now = Time.get_ticks_msec()
	var elapsed = maxf(0.0, (now - int(connection.get("rate_at", now))) / 1000.0)
	var budget = minf(REQUEST_BURST, float(connection.get("rate_budget", REQUEST_BURST)) + elapsed * REQUEST_RATE)
	connection["rate_at"] = now
	connection["rate_budget"] = maxf(0.0, budget - 1.0)
	return budget >= 1.0

func _version_policy() -> Dictionary:
	var minimum = OS.get_environment("MIN_CLIENT_PROTOCOL")
	var latest = OS.get_environment("LATEST_CLIENT_VERSION")
	return {"min_protocol": maxi(0, int(minimum)) if minimum.is_valid_int() else 26, "latest_version": latest if not latest.is_empty() else "26", "maintenance": OS.get_environment("MAINTENANCE_MODE").to_lower() in ["1", "true", "yes"], "update_url": OS.get_environment("UPDATE_URL")}

func start(port: int, bind_address: String = "*") -> int:
	return tcp.listen(port, bind_address)

func stop() -> void:
	for connection_id in connections.keys():
		_close_stream(connections[connection_id])
	connections.clear()
	rooms.clear()
	tcp.stop()

func _process(delta: float) -> void:
	diagnostics_elapsed += delta
	if diagnostics_elapsed >= 30.0 and not diagnostics_pending:
		diagnostics_elapsed = 0.0
		_check_database_health()
	for id in social_invites.keys():
		var invitation = social_invites[id]
		if Time.get_ticks_msec() >= int(invitation["expires"]) or not connections.has(invitation["from"]) or not connections.has(invitation["to"]):
			social_invites.erase(id)
	while tcp.is_connection_available():
		var stream = tcp.take_connection()
		if connections.size() >= MAX_CONNECTIONS:
			stream.disconnect_from_host()
			continue
		stream.set_no_delay(true)
		connections[next_connection_id] = {"id": next_connection_id, "stream": stream, "buffer": PackedByteArray(), "fragments": PackedByteArray(), "open": false, "age": 0.0, "room": "", "seat": -1, "failed_joins": 0}
		next_connection_id += 1
	for connection_id in connections.keys():
		if connections.has(connection_id):
			_poll_connection(connections[connection_id], delta)
	for code in rooms.keys():
		if rooms.has(code):
			_tick_room(rooms[code], delta)

# ---------- transport ----------

func _poll_connection(connection: Dictionary, delta: float) -> void:
	var stream = connection["stream"] as StreamPeerTCP
	stream.poll()
	if stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_drop(connection)
		return
	var available = stream.get_available_bytes()
	if available > 0:
		if available + connection["buffer"].size() > MAX_BUFFER_BYTES:
			_security_event(connection, "buffer_limit")
			_drop(connection)
			return
		var chunk = stream.get_partial_data(available)
		if chunk[0] != OK:
			_drop(connection)
			return
		connection["buffer"].append_array(chunk[1])
	if connection["open"]:
		_read_frames(connection)
		return
	connection["age"] += delta
	if connection["age"] > handshake_seconds or connection["buffer"].size() > MAX_HEADER_BYTES:
		_drop(connection)
		return
	_try_handshake(connection)

func _try_handshake(connection: Dictionary) -> void:
	var text = (connection["buffer"] as PackedByteArray).get_string_from_ascii()
	var header_end = text.find("\r\n\r\n")
	if header_end < 0:
		return
	var lines = text.substr(0, header_end).split("\r\n")
	var request = lines[0].split(" ")
	var headers = {}
	for index in range(1, lines.size()):
		var separator = lines[index].find(":")
		if separator > 0:
			headers[lines[index].substr(0, separator).strip_edges().to_lower()] = lines[index].substr(separator + 1).strip_edges()
	var stream = connection["stream"] as StreamPeerTCP
	var key = String(headers.get("sec-websocket-key", ""))
	if String(headers.get("upgrade", "")).to_lower() == "websocket" and not key.is_empty():
		var hashing = HashingContext.new()
		hashing.start(HashingContext.HASH_SHA1)
		hashing.update((key + WEBSOCKET_GUID).to_ascii_buffer())
		var accept = Marshalls.raw_to_base64(hashing.finish())
		stream.put_data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n" % accept).to_ascii_buffer())
		connection["open"] = true
		connection["buffer"] = (connection["buffer"] as PackedByteArray).slice(header_end + 4)
		_read_frames(connection)
		return
	var path = request[1] if request.size() > 1 else "/"
	if path == "/admin-api" and request[0] == "POST":
		var admin_key = OS.get_environment("ADMIN_API_KEY")
		if admin_key.length() < 32 or String(headers.get("authorization", "")) != "Bearer " + admin_key:
			stream.put_data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_ascii_buffer())
			_drop(connection)
			return
		var payload = JSON.parse_string(Marshalls.base64_to_utf8(String(headers.get("x-admin-payload", ""))))
		if not payload is Dictionary:
			_drop(connection)
			return
		payload["op"] = "admin"
		payload["key"] = admin_key
		connection["age"] = -30.0
		connection["buffer"] = PackedByteArray()
		var result = await _profile_http(payload)
		if not connections.has(connection["id"]):
			return
		var output = JSON.stringify(result)
		stream.put_data(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % output.to_utf8_buffer().size()).to_utf8_buffer() + output.to_utf8_buffer())
		_drop(connection)
		return
	var known = path == "/" or path.begins_with("/healthz")
	var body = JSON.stringify({"ok": true, "service": "twenty-one", "rooms": rooms.size(), "connections": connections.size() - 1, "matches": matches_started, "quick_waiting": _quick_waiting()}) if known else "not found"
	if known:
		var health = JSON.parse_string(body)
		health.merge(_version_policy(), true)
		health["database"] = diagnostics_db
		body = JSON.stringify(health)
	var status_line = "200 OK" if known else "404 Not Found"
	var response = "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [status_line, "application/json" if known else "text/plain", body.to_utf8_buffer().size()]
	if request[0] != "HEAD":
		response += body
	stream.put_data(response.to_utf8_buffer())
	_drop(connection)

func _read_frames(connection: Dictionary) -> void:
	while connections.has(connection["id"]):
		var buffer = connection["buffer"] as PackedByteArray
		if buffer.size() < 2:
			return
		var final_frame = (buffer[0] & 0x80) != 0
		var opcode = buffer[0] & 0x0f
		var masked = (buffer[1] & 0x80) != 0
		var length = buffer[1] & 0x7f
		var offset = 2
		if length == 126:
			if buffer.size() < 4:
				return
			length = (buffer[2] << 8) | buffer[3]
			offset = 4
		elif length == 127:
			if buffer.size() < 10:
				return
			length = 0
			for index in range(2, 10):
				length = (length << 8) | buffer[index]
			offset = 10
		if not masked or length < 0 or length > MAX_MESSAGE_BYTES:
			_drop(connection)
			return
		if buffer.size() < offset + 4 + length:
			return
		if not _allow_request(connection):
			_security_event(connection, "rate_limit")
			_drop(connection)
			return
		var payload = buffer.slice(offset + 4, offset + 4 + length)
		for index in range(length):
			payload[index] = payload[index] ^ buffer[offset + (index % 4)]
		connection["buffer"] = buffer.slice(offset + 4 + length)
		match opcode:
			0x8:
				_send_frame(connection, 0x8, PackedByteArray())
				_drop(connection)
			0x9:
				_send_frame(connection, 0xA, payload)
			0x0, 0x1:
				var fragments: PackedByteArray = connection["fragments"]
				fragments.append_array(payload)
				connection["fragments"] = fragments
				if fragments.size() > MAX_MESSAGE_BYTES:
					_drop(connection)
				elif final_frame:
					var text = fragments.get_string_from_utf8()
					connection["fragments"] = PackedByteArray()
					_on_text(connection, text)

func _send_frame(connection: Dictionary, opcode: int, payload: PackedByteArray) -> void:
	var header = PackedByteArray([0x80 | opcode])
	var length = payload.size()
	if length < 126:
		header.append(length)
	elif length < 65536:
		header.append_array(PackedByteArray([126, (length >> 8) & 0xff, length & 0xff]))
	else:
		header.append(127)
		for shift in [56, 48, 40, 32, 24, 16, 8, 0]:
			header.append((length >> shift) & 0xff)
	header.append_array(payload)
	if (connection["stream"] as StreamPeerTCP).put_data(header) != OK:
		_drop(connection)

func _send(connection_id: int, message: Dictionary) -> void:
	if connections.has(connection_id) and connections[connection_id]["open"]:
		_send_frame(connections[connection_id], 0x1, JSON.stringify(message).to_utf8_buffer())

func _close_stream(connection: Dictionary) -> void:
	(connection["stream"] as StreamPeerTCP).disconnect_from_host()

func _drop(connection: Dictionary) -> void:
	if not connections.has(connection["id"]):
		return
	connections.erase(connection["id"])
	_close_stream(connection)
	if rooms.has(connection["room"]):
		_seat_disconnected(rooms[connection["room"]], connection["seat"])

# ---------- protocol ----------

func _on_text(connection: Dictionary, text: String) -> void:
	var parser = JSON.new()
	var message = parser.data if parser.parse(text) == OK else null
	if typeof(message) != TYPE_DICTIONARY:
		_error(connection, "bad_message", "Сообщение не распознано.")
		return
	if rooms.has(connection["room"]):
		rooms[connection["room"]]["idle"] = 0.0
	if not message.get("t", null) is String:
		_security_event(connection, "invalid_command_type")
		return
	var command = String(message["t"])
	if command in ["create", "join", "quick", "ranked", "profile", "friends", "leaderboard", "social", "invite", "invite_reply"]:
		var policy = _version_policy()
		if int(message.get("protocol", 0)) < int(policy["min_protocol"]):
			_error(connection, "update_required", "Обновите клиент игры. / Update required.")
			return
		if policy["maintenance"]:
			_error(connection, "maintenance", "Техническое обслуживание. / Maintenance.")
			return
	if command in ["create", "join", "quick", "ranked", "invite", "invite_reply"]:
		if connection.get("access_pending", false):
			return
		connection["access_pending"] = true
		var access_token = _profile_token(message) if command in ["create", "join", "quick", "ranked"] else String(connection.get("social_token", ""))
		var allowed = await _online_access(connection, access_token)
		connection["access_pending"] = false
		if not allowed or not connections.has(connection["id"]):
			return
		if command in ["create", "join", "quick", "ranked"]:
			_social_register(connection, message)
	match command:
		"support":
			_support_request(connection, message)
		"social":
			_social_register(connection, message)
		"invite":
			_social_invite(connection, message)
		"invite_reply":
			_social_reply(connection, message)
		"leaderboard":
			_leaderboard_request(connection, message)
		"friends":
			_friends_request(connection, message)
		"profile":
			_profile_request(connection, message)
		"ping":
			_send(connection["id"], {"t": "pong"})
		"create":
			_create_room(connection, message)
		"join":
			_join_room(connection, message)
		"quick":
			_quick_match(connection, message)
		"ranked":
			_ranked_match(connection, message)
		"resume":
			_resume(connection, message)
		"action":
			_player_action(connection, message)
		"continue":
			_player_continue(connection)
		"leave":
			_leave(connection)
		_:
			_error(connection, "bad_message", "Неизвестная команда.")

func _online_access(connection: Dictionary, token: String) -> bool:
	if token.is_empty():
		_error(connection, "account_required", "Для онлайн-игры нужен профиль. / Online account required.")
		return false
	var result = await _profile_http({"op": "online_access", "token": token})
	if result.has("error") or not result.get("ok", false):
		_error(connection, "access_unavailable", "Не удалось проверить аккаунт. / Account check failed.")
		return false
	var ban = result.get("ban")
	if ban is Dictionary:
		var until = String(ban.get("expires_at")) if ban.get("expires_at") != null else "бессрочно / permanent"
		_error(connection, "banned", "Блокировка / Ban: %s | %s" % [ban.get("reason", ""), until])
		return false
	return true

func _error(connection: Dictionary, code: String, text: String) -> void:
	_send(connection["id"], {"t": "error", "code": code, "message": text})

func _new_code() -> String:
	for attempt in range(50):
		var code = ""
		for byte in crypto.generate_random_bytes(CODE_LENGTH):
			code += CODE_ALPHABET[byte % CODE_ALPHABET.length()]
		if not rooms.has(code):
			return code
	return ""

static func clean_name(value) -> String:
	var text = ""
	for character in str(value).strip_edges():
		if character.unicode_at(0) >= 32 and text.length() < MAX_NAME_LENGTH:
			text += character
	text = text.strip_edges()
	return text if not text.is_empty() else DEFAULT_NAME

func _quick_waiting() -> int:
	var waiting = 0
	for code in rooms:
		if rooms[code]["quick"] and rooms[code]["game"] == null:
			waiting += 1
	return waiting

func _new_seat(connection_id: int, player_name: String, profile_token: String = "") -> Dictionary:
	return {"connection": connection_id, "profile_token": profile_token, "name": player_name, "token": crypto.generate_random_bytes(16).hex_encode(), "away": -1.0, "ready": false, "left": false}

func _create_room(connection: Dictionary, message: Dictionary, quick: bool = false, ranked: bool = false) -> void:
	if not String(connection["room"]).is_empty():
		_error(connection, "in_room", "Вы уже в комнате.")
		return
	var code = _new_code() if rooms.size() < MAX_ROOMS else ""
	if code.is_empty():
		_error(connection, "busy", "Сервер переполнен, попробуйте позже.")
		return
	var preset = String(message.get("preset", "duel"))
	if not PRESETS.has(preset):
		preset = "duel"
	var room = {"code": code, "preset": preset, "quick": quick, "ranked": ranked, "rating": int(message.get("verified_rating", 1000)), "game": null, "seats": [_new_seat(connection["id"], clean_name(message.get("name", "")), _profile_token(message))], "rev": 0, "turn_left": turn_seconds, "turn_serial": -1, "continue_left": -1.0, "result_key": "", "idle": 0.0, "rank_wait": 0.0}
	rooms[code] = room
	connection["room"] = code
	connection["seat"] = 0
	_send_room(room, 0)

func _join_room(connection: Dictionary, message: Dictionary) -> void:
	if not String(connection["room"]).is_empty():
		_error(connection, "in_room", "Вы уже в комнате.")
		return
	var code = String(message.get("code", "")).strip_edges().to_upper()
	if not rooms.has(code):
		connection["failed_joins"] += 1
		_error(connection, "no_room", "Комната с таким кодом не найдена.")
		if connection["failed_joins"] >= MAX_FAILED_JOINS:
			_drop(connection)
		return
	var room = rooms[code]
	if room.get("ranked", false):
		_error(connection, "ranked_private", "Рейтинговая комната закрыта.")
		return
	if room["seats"].size() >= 2:
		_error(connection, "full", "В комнате уже двое игроков.")
		return
	room["quick"] = false
	_take_second_seat(connection, room, message)

func _take_second_seat(connection: Dictionary, room: Dictionary, message: Dictionary) -> void:
	room["seats"].append(_new_seat(connection["id"], clean_name(message.get("name", "")), _profile_token(message)))
	connection["room"] = room["code"]
	connection["seat"] = 1
	_send_room(room, 1)
	_start_match(room)

# Pairs two players without a code: join the oldest waiting quick room or open a new one.
func _quick_match(connection: Dictionary, message: Dictionary) -> void:
	if not String(connection["room"]).is_empty():
		_error(connection, "in_room", "Вы уже в комнате.")
		return
	var preset = String(message.get("preset", "duel"))
	if not PRESETS.has(preset):
		preset = "duel"
	for code in rooms:
		var room = rooms[code]
		if not _profile_token(message).is_empty() and room["seats"][0].get("profile_token", "") == _profile_token(message):
			continue
		if not room.get("ranked", false) and room["preset"] == preset and room["quick"] and room["game"] == null and room["seats"].size() == 1 and connections.has(room["seats"][0]["connection"]):
			_take_second_seat(connection, room, message)
			return
	_create_room(connection, message, true)

func _ranked_match(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("ranked_pending", false) or not String(connection["room"]).is_empty():
		return
	connection["ranked_pending"] = true
	var token = _profile_token(message)
	var result = await _profile_http({"op": "profile", "token": token})
	connection["ranked_pending"] = false
	if not connections.has(connection["id"]) or not String(connection["room"]).is_empty():
		return
	if result.has("error") or not result.has("id"):
		_error(connection, "ranked_auth", "Ranked requires a synced profile.")
		return
	var rating = int(result.get("stats", {}).get("rating", 1000))
	for code in rooms:
		for seat in rooms[code]["seats"]:
			if seat.get("profile_token", "") == token and not seat.get("left", false):
				_error(connection, "ranked_busy", "Profile already in a room.")
				return
	var verified = {"preset": "duel", "profile_token": token, "name": result.get("name", "Player"), "verified_ranked": true, "verified_rating": rating}
	for code in rooms:
		var room = rooms[code]
		if room.get("ranked", false) and room["game"] == null and room["seats"].size() == 1 and connections.has(room["seats"][0]["connection"]) and absi(int(room["rating"]) - rating) <= _rank_range(0.0):
			_take_second_seat(connection, room, verified)
			return
	_create_room(connection, verified, true, true)

func _send_room(room: Dictionary, seat: int) -> void:
	_send(room["seats"][seat]["connection"], {"t": "room", "code": room["code"], "seat": seat, "token": room["seats"][seat]["token"], "quick": room["quick"], "preset": room["preset"], "lives": int(MatchEngine.preset_config(room["preset"])["lives"])})

func _start_match(room: Dictionary) -> void:
	var game = MatchEngine.new(MatchEngine.preset_config(room["preset"]))
	game.new_match(int(crypto.generate_random_bytes(8).hex_encode().substr(0, 15).hex_to_int()))
	room["game"] = game
	room["analytics_id"] = Crypto.new().generate_random_bytes(16).hex_encode()
	room["analytics_round"] = -1
	room["analytics_finished"] = false
	room["analytics_plays"] = []
	room["turn_serial"] = -1
	room["continue_left"] = -1.0
	room["result_key"] = ""
	matches_started += 1
	for seat in range(2):
		room["seats"][seat]["ready"] = false
		_send_start(room, seat, false)
	_broadcast(room, [])

func _send_start(room: Dictionary, seat: int, resumed: bool) -> void:
	_send(room["seats"][seat]["connection"], {"t": "start", "preset": room["preset"], "lives": int(room["game"].config["lives"]), "you": room["seats"][seat]["name"], "opponent": room["seats"][1 - seat]["name"], "resumed": resumed, "match_id": room["analytics_id"]})

func _resume(connection: Dictionary, message: Dictionary) -> void:
	var code = String(message.get("code", "")).strip_edges().to_upper()
	var token = String(message.get("token", ""))
	if not String(connection["room"]).is_empty() or not rooms.has(code) or token.is_empty():
		_error(connection, "no_room", "Вернуться в комнату не удалось.")
		return
	var room = rooms[code]
	for seat in range(room["seats"].size()):
		var seat_state = room["seats"][seat]
		if seat_state["token"] != token or seat_state["left"]:
			continue
		if not await _online_access(connection, String(seat_state.get("profile_token", ""))):
			return
		if not connections.has(connection["id"]) or not rooms.has(code) or not String(connection["room"]).is_empty():
			return
		var previous = int(seat_state["connection"])
		if connections.has(previous):
			connections[previous]["room"] = ""
			_drop(connections[previous])
		seat_state["connection"] = connection["id"]
		seat_state["away"] = -1.0
		connection["room"] = code
		connection["seat"] = seat
		_send_room(room, seat)
		if room["game"] != null:
			_send_start(room, seat, true)
			_send_state(room, seat, [])
			_notify_peer(room, 1 - seat, true, 0.0, false)
			_send_state(room, 1 - seat, [])
			if room["seats"][1 - seat]["ready"]:
				_send(connection["id"], {"t": "waiting", "rematch": room["game"].phase == "match_over"})
		return
	_error(connection, "no_room", "Вернуться в комнату не удалось.")

func _player_action(connection: Dictionary, message: Dictionary) -> void:
	if not rooms.has(connection["room"]) or rooms[connection["room"]]["game"] == null:
		_error(connection, "no_match", "Партия ещё не началась.")
		return
	var room = rooms[connection["room"]]
	if room["seats"].any(func(seat_state): return seat_state["away"] >= 0.0):
		_error(connection, "peer_away", "Соперник отключился.")
		_send_state(room, connection["seat"], [])
		return
	var seat = int(connection["seat"])
	if seat < 0 or seat >= room["seats"].size() or room["seats"][seat]["connection"] != connection["id"]:
		_security_event(connection, "seat_mismatch")
		return
	if message.has("rev") and (not (message["rev"] is float or message["rev"] is int) or message["rev"] != room["rev"]):
		_security_event(connection, "stale_action")
		_error(connection, "rejected", "Состояние матча изменилось.")
		_send_state(room, seat, [])
		return
	var action = message.get("action", {})
	var action_type = String(action.get("type", "")) if typeof(action) == TYPE_DICTIONARY else ""
	if not ["hit", "stay", "trump"].has(action_type):
		_error(connection, "rejected", "Неизвестное действие.")
		return
	if not action.get("card", "") is String:
		_security_event(connection, "invalid_card_type")
		return
	var card = String(action.get("card", ""))
	var game = room["game"]
	if game.perform_action(connection["seat"], {"type": action_type, "card": card}):
		if action_type == "trump":
			room["analytics_plays"].append({"seat": connection["seat"], "card": card, "deal": game.deal_serial})
		_broadcast(room, [{"player": connection["seat"], "type": action_type, "card": card}])
	else:
		_security_event(connection, "engine_rejected")
		_error(connection, "rejected", game.last_error)
		_send_state(room, connection["seat"], [])

func _player_continue(connection: Dictionary) -> void:
	if not rooms.has(connection["room"]) or rooms[connection["room"]]["game"] == null:
		return
	var room = rooms[connection["room"]]
	var game = room["game"]
	if game.phase == "match_over" and room.get("ranked", false):
		_error(connection, "ranked_finished", "Ranked match finished. Start a new search.")
		return
	if not ["round_over", "match_over"].has(game.phase):
		return
	room["seats"][connection["seat"]]["ready"] = true
	var other = room["seats"][1 - connection["seat"]]
	if other["ready"] and not other["left"]:
		_advance(room)
		return
	if other["left"]:
		_error(connection, "peer_left", "Соперник покинул игру.")
		return
	if game.phase == "round_over":
		room["continue_left"] = minf(room["continue_left"], continue_seconds) if room["continue_left"] >= 0.0 else continue_seconds
	_send(other["connection"], {"t": "waiting", "rematch": game.phase == "match_over"})

func _advance(room: Dictionary) -> void:
	var game = room["game"]
	if game.phase == "match_over":
		if room.get("ranked", false):
			return
		_start_match(room)
		return
	for seat_state in room["seats"]:
		seat_state["ready"] = false
	room["continue_left"] = -1.0
	if game.continue_round():
		_broadcast(room, [{"player": -1, "type": "deal", "card": ""}])

func _leave(connection: Dictionary) -> void:
	if rooms.has(connection["room"]):
		var room = rooms[connection["room"]]
		var seat = int(connection["seat"])
		connection["room"] = ""
		connection["seat"] = -1
		_seat_left(room, seat)
	_send(connection["id"], {"t": "left"})

# ---------- rooms ----------

func _seat_disconnected(room: Dictionary, seat: int) -> void:
	if room["game"] == null:
		rooms.erase(room["code"])
		return
	var seat_state = room["seats"][seat]
	if seat_state["left"]:
		return
	seat_state["connection"] = -1
	seat_state["away"] = reconnect_seconds
	_notify_peer(room, 1 - seat, false, reconnect_seconds, false)

func _seat_left(room: Dictionary, seat: int) -> void:
	if room["game"] == null:
		rooms.erase(room["code"])
		return
	var seat_state = room["seats"][seat]
	seat_state["left"] = true
	seat_state["connection"] = -1
	seat_state["away"] = -1.0
	var game = room["game"]
	if game.phase != "match_over":
		game.match_winner = 1 - seat
		game.phase = "match_over"
		game.last_round_result = {}
		_record_results(room, "departure")
	if room["seats"][1 - seat]["left"]:
		rooms.erase(room["code"])
		return
	_notify_peer(room, 1 - seat, false, 0.0, true)
	_send_state(room, 1 - seat, [])

func _notify_peer(room: Dictionary, seat: int, connected: bool, seconds: float, left: bool) -> void:
	_send(room["seats"][seat]["connection"], {"t": "peer", "connected": connected, "seconds": ceili(seconds), "left": left})

func _tick_room(room: Dictionary, delta: float) -> void:
	room["idle"] += delta
	if room["idle"] > room_idle_seconds:
		for seat_state in room["seats"]:
			_send(seat_state["connection"], {"t": "error", "code": "room_closed", "message": "Комната закрыта из-за простоя."})
			if connections.has(seat_state["connection"]):
				connections[seat_state["connection"]]["room"] = ""
		rooms.erase(room["code"])
		return
	var game = room["game"]
	if game == null:
		if room.get("ranked", false):
			room["rank_wait"] = float(room.get("rank_wait", 0.0)) + delta
			_pair_waiting_ranked(room)
		return
	for seat in range(2):
		var seat_state = room["seats"][seat]
		if seat_state["away"] >= 0.0:
			seat_state["away"] -= delta
			if seat_state["away"] <= 0.0:
				_seat_left(room, seat)
				if not rooms.has(room["code"]):
					return
	if room["seats"].any(func(seat_state): return seat_state["away"] >= 0.0):
		return
	if game.phase == "turn":
		if game.turn_serial != room["turn_serial"]:
			room["turn_serial"] = game.turn_serial
			room["turn_left"] = turn_seconds
		room["turn_left"] -= delta
		if room["turn_left"] <= 0.0:
			var player = game.current_player
			room["turn_left"] = turn_seconds
			if game.perform_action(player, {"type": "timeout"}):
				_broadcast(room, [{"player": player, "type": "timeout", "card": ""}])
	elif game.phase == "round_over":
		var result_key = "%d:%d" % [game.round_number, game.deal_serial]
		if result_key != room["result_key"]:
			room["result_key"] = result_key
			if room["continue_left"] < 0.0:
				room["continue_left"] = idle_continue_seconds
		room["continue_left"] -= delta
		if room["continue_left"] <= 0.0:
			_advance(room)

func _broadcast(room: Dictionary, events: Array) -> void:
	_record_results(room)
	room["rev"] += 1
	for seat in range(2):
		_send_state(room, seat, events)

func _send_state(room: Dictionary, seat: int, events: Array) -> void:
	var seat_events = []
	for event in events:
		var relative = int(event["player"])
		if relative >= 0:
			relative = 0 if relative == seat else 1
		seat_events.append({"player": relative, "type": event["type"], "card": event["card"]})
	var other = room["seats"][1 - seat]
	_send(room["seats"][seat]["connection"], {"t": "state", "rev": room["rev"], "seconds": ceili(maxf(0.0, room["turn_left"])), "peer": other["connection"] >= 0 and not other["left"], "events": seat_events, "view": view_for(room["game"], seat, other["name"])})

static func view_for(game, seat: int, opponent_name: String = "Соперник") -> Dictionary:
	var view = game.get_view(seat)
	var own_token = "Вы" if seat == 0 else "Бот"
	var score = RegEx.create_from_string("(\\d+):(\\d+)")
	var log_lines = []
	for line in view["log"]:
		var words = String(line).split(" ")
		for index in range(words.size()):
			var ending = "." if words[index].ends_with(".") else ""
			var core = words[index].trim_suffix(".")
			if core == "Вы" or core == "Бот":
				words[index] = ("Вы" if core == own_token else opponent_name) + ending
		var text = " ".join(words)
		# The engine writes round totals in seat order; show them as "yours:theirs".
		if seat == 1 and (text.contains("выигрывает раунд") or text.contains("при вскрытии")):
			text = score.sub(text, "$2:$1")
		log_lines.append(text)
	view["log"] = log_lines
	if seat == 0:
		return view
	view["players"].reverse()
	view["timeouts"].reverse()
	view["current_player"] = 1 - int(view["current_player"])
	if int(view["match_winner"]) >= 0:
		view["match_winner"] = 1 - int(view["match_winner"])
	var result = view["result"]
	if not result.is_empty():
		if int(result["winner"]) >= 0:
			result["winner"] = 1 - int(result["winner"])
		for key in ["totals", "bets", "damage"]:
			result[key].reverse()
	return view

func _record_results(room: Dictionary, reason: String = "normal") -> void:
	var game = room["game"]
	if not game.last_round_result.is_empty() and game.round_number != room["analytics_round"]:
		room["analytics_round"] = game.round_number
		var plays = []
		for play in room["analytics_plays"]:
			if play["deal"] == game.deal_serial:
				plays.append(play)
		print(JSON.stringify({"event": "round_result", "match_id": room["analytics_id"], "preset": room["preset"], "round": game.round_number - 1, "result": game.last_round_result, "plays": plays, "unix": Time.get_unix_time_from_system()}))
	if game.phase == "match_over" and not room["analytics_finished"]:
		room["analytics_finished"] = true
		_save_profile_result(room)
		print(JSON.stringify({"event": "match_result", "match_id": room["analytics_id"], "preset": room["preset"], "winner": game.match_winner, "reason": reason, "plays": room["analytics_plays"], "unix": Time.get_unix_time_from_system()}))


func _profile_token(message: Dictionary) -> String:
	var value = String(message.get("profile_token", ""))
	return value if value.length() == 64 and value.is_valid_hex_number(false) else ""

func _profile_request(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("profile_pending", false):
		return
	connection["profile_pending"] = true
	var payload = {"op": "profile", "token": _profile_token(message), "create": bool(message.get("create", false)), "name": String(message.get("name", "")).left(24)}
	if message.has("title"):
		payload["title"] = String(message["title"]).left(64)
	var result = await _profile_http(payload)
	connection["profile_pending"] = false
	_send(connection["id"], {"t": "profile", "data": result})

func _profile_http(payload: Dictionary) -> Dictionary:
	var request = HTTPRequest.new()
	add_child(request)
	request.timeout = 20.0
	var error = request.request("http://127.0.0.1:8765/", ["Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(payload))
	if error != OK:
		request.queue_free()
		return {"error": "database unavailable"}
	var response = await request.request_completed
	request.queue_free()
	return _profile_response(response[0],response[1],response[3])

func _profile_response(result: int, status: int, body: PackedByteArray) -> Dictionary:
	# The local service uses 400 for domain errors and 503 for database failures.
	var unavailable := {"error":"database unavailable"}
	if result != HTTPRequest.RESULT_SUCCESS or status not in [200,400] or body.is_empty():
		return unavailable
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK or not parser.data is Dictionary:
		return unavailable
	if status == 400:
		return {"error":parser.data.error} if parser.data.get("error") is String else unavailable
	return parser.data

func _save_profile_result(room: Dictionary) -> void:
	var seats = []
	for i in range(2):
		var cards = []
		for play in room["analytics_plays"]:
			if play["seat"] == i:
				cards.append(play["card"])
		seats.append({"token": room["seats"][i].get("profile_token", ""), "cards": cards})
	if seats[0]["token"].is_empty() and seats[1]["token"].is_empty():
		return
	var payload = {"op": "result", "public_match": room.get("quick", false), "ranked": room.get("ranked", false), "match_id": room["analytics_id"], "mode": room["preset"], "winner": room["game"].match_winner, "seats": seats}
	for attempt in range(3):
		var result = await _profile_http(payload)
		if result.get("ok", false):
			return
		await get_tree().create_timer(2.0).timeout
	push_warning("Profile result not saved: " + room["analytics_id"])

func _friends_request(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("friends_pending", false):
		return
	connection["friends_pending"] = true
	var result = await _profile_http({"op": "friends", "token": _profile_token(message), "action": String(message.get("action", "list")), "target": String(message.get("target", "")).left(36)})
	connection["friends_pending"] = false
	for entry in result.get("friends", []):
		if entry.get("state") == "friend":
			entry["presence"] = _social_presence(String(entry["id"]))
	_send(connection["id"], {"t": "friends", "data": result})

# Social sessions are authenticated through the existing profile database.
func _social_register(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("social_pending", false):
		return
	var token = _profile_token(message)
	if not String(connection.get("social_id", "")).is_empty() and connection.get("social_token", "") == token:
		return
	connection["social_pending"] = true
	var result = await _profile_http({"op": "profile", "token": token})
	connection["social_pending"] = false
	if not connections.has(connection["id"]) or result.has("error"):
		return
	connection["social_id"] = String(result.get("id", ""))
	connection["social_name"] = String(result.get("name", "Player"))
	connection["social_token"] = token

func _social_presence(id: String) -> String:
	var found = false
	for c in connections.values():
		if c.get("social_id", "") == id:
			found = true
			if not String(c["room"]).is_empty():
				return "busy"
	return "online" if found else "offline"

func _social_target(id: String) -> Dictionary:
	for c in connections.values():
		if c.get("social_id", "") == id and String(c["room"]).is_empty():
			return c
	return {}

func _social_invite(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("invite_pending", false) or not String(connection["room"]).is_empty():
		return
	var sender = String(connection.get("social_id", ""))
	var target = String(message.get("target", ""))
	if sender.is_empty() or sender == target:
		_error(connection, "invite_auth", "Profile not ready.")
		return
	connection["invite_pending"] = true
	var result = await _profile_http({"op": "friends", "token": connection.get("social_token", ""), "action": "list"})
	connection["invite_pending"] = false
	if not connections.has(connection["id"]) or not String(connection["room"]).is_empty():
		return
	var allowed = false
	for entry in result.get("friends", []):
		if entry.get("id") == target and entry.get("state") == "friend":
			allowed = true
	var peer = _social_target(target)
	if not allowed or peer.is_empty():
		_error(connection, "invite_unavailable", "Friend unavailable.")
		return
	var now = Time.get_ticks_msec()
	for k in social_invites.keys():
		if int(social_invites[k]["expires"]) <= now:
			social_invites.erase(k)
		elif social_invites[k]["from"] == connection["id"] or social_invites[k]["to"] == peer["id"]:
			_error(connection, "invite_pending", "Invitation already pending.")
			return
	var id = crypto.generate_random_bytes(16).hex_encode()
	var preset = String(message.get("preset", "duel"))
	social_invites[id] = {"from": connection["id"], "to": peer["id"], "expires": now + 30000, "preset": preset if PRESETS.has(preset) else "duel"}
	_send(peer["id"], {"t": "invitation", "id": id, "name": connection.get("social_name", "Player"), "preset": social_invites[id]["preset"]})
	_send(connection["id"], {"t": "social_notice", "status": "sent"})

func _social_reply(connection: Dictionary, message: Dictionary) -> void:
	var id = String(message.get("id", ""))
	if not social_invites.has(id):
		return
	var invite = social_invites[id]
	if invite["to"] != connection["id"]:
		return
	social_invites.erase(id)
	if not connections.has(invite["from"]):
		_error(connection, "invite_expired", "Invitation expired.")
		return
	var peer = connections[invite["from"]]
	if not bool(message.get("accept", false)):
		_send(peer["id"], {"t": "social_notice", "status": "declined"})
		return
	if Time.get_ticks_msec() >= int(invite["expires"]) or not String(peer["room"]).is_empty() or not String(connection["room"]).is_empty():
		_error(connection, "invite_expired", "Invitation expired.")
		return
	if not await _online_access(peer, String(peer.get("social_token", ""))):
		_error(connection, "invite_unavailable", "Invitation unavailable.")
		return
	if not connections.has(peer["id"]) or not connections.has(connection["id"]) or not String(peer["room"]).is_empty() or not String(connection["room"]).is_empty():
		return
	_create_room(peer, {"preset": invite["preset"], "name": peer.get("social_name", "Player"), "profile_token": peer.get("social_token", "")})
	if not rooms.has(peer["room"]):
		_error(connection, "invite_unavailable", "Room unavailable.")
		return
	_take_second_seat(connection, rooms[peer["room"]], {"name": connection.get("social_name", "Player"), "profile_token": connection.get("social_token", "")})

func _rank_range(seconds: float) -> int:
	if seconds < 15: return 100
	if seconds < 30: return 200
	if seconds < 45: return 300
	if seconds < 60: return 500
	if seconds < 90: return 750
	return 2147483647

func _pair_waiting_ranked(room: Dictionary) -> void:
	if not rooms.has(room["code"]) or room["seats"].size() != 1:
		return
	for code in rooms.keys():
		if code == room["code"]: continue
		var other = rooms[code]
		if not other.get("ranked", false) or other["game"] != null or other["seats"].size() != 1: continue
		var a = room["seats"][0]
		var b = other["seats"][0]
		if not connections.has(a["connection"]) or not connections.has(b["connection"]) or a["profile_token"] == b["profile_token"]: continue
		if absi(int(room["rating"]) - int(other["rating"])) > mini(_rank_range(room["rank_wait"]), _rank_range(other["rank_wait"])): continue
		var conn = connections[b["connection"]]
		rooms.erase(code)
		conn["room"] = ""
		_take_second_seat(conn, room, {"name": b["name"], "profile_token": b["profile_token"], "verified_ranked": true})
		return

func _leaderboard_request(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("leaderboard_pending", false): return
	connection["leaderboard_pending"] = true
	var result = await _profile_http({"op": "leaderboard", "token": _profile_token(message)})
	connection["leaderboard_pending"] = false
	_send(connection["id"], {"t": "leaderboard", "data": result})

func _support_request(connection: Dictionary, message: Dictionary) -> void:
	if connection.get("support_pending", false):
		return
	connection["support_pending"] = true
	var payload = {"op": "support", "token": _profile_token(message)}
	for field in ["kind", "reason", "body", "match_id", "version", "os", "os_version", "device"]:
		payload[field] = String(message.get(field, "")).left(1000)
	var result = await _profile_http(payload)
	connection["support_pending"] = false
	_send(connection["id"], {"t": "support", "data": result})


func _check_database_health() -> void:
	diagnostics_pending = true
	var result = await _profile_http({"op": "health"})
	var next_status = "online" if result.get("ok", false) == true else "unavailable"
	if next_status != diagnostics_db:
		print(JSON.stringify({"event": "database_health", "status": next_status}))
	diagnostics_db = next_status
	diagnostics_pending = false
