class_name TwentyOneMatch
extends RefCounted

const MAX_TRUMPS_PER_TURN = 2

const Catalog = preload("res://scripts/card_catalog.gd")

var config = {}
var rng = RandomNumberGenerator.new()
var players = []
var number_deck = []
var trump_deck = []
var trump_discard = []
var event_log = []
var phase = "idle"
var current_player = 0
var round_first_player = 0
var round_number = 1
var base_bet = 1
var consecutive_stays = 0
var turn_trump_count = 0
var turn_serial = 0
var deal_serial = 0
var consecutive_timeouts = [0, 0]
var match_winner = -2
var last_round_result = {}
var last_error = ""
var abort_requested = false

func _init(settings: Dictionary = {}):
	config = default_config()
	config.merge(settings, true)

static func default_config() -> Dictionary:
	return {
		"preset": "duel",
		"lives": 10,
		"starting_trumps": 1,
		"hard_chance": 0.3,
		"bonus_trump_chance": 0.05,
		"hand_limit": 7,
		"tie_damage": false
	}

static func preset_config(preset: String) -> Dictionary:
	var settings = default_config()
	settings["preset"] = preset
	match preset:
		"classic":
			settings["hard_chance"] = 0.0
		"hardcore":
			settings["hard_chance"] = 0.7
		"madness":
			settings["hard_chance"] = 1.0
		"pure":
			settings["starting_trumps"] = 0
			settings["bonus_trump_chance"] = 0.0
		_:
			settings["preset"] = "duel"
	return settings

func new_match(seed_value: int = -1) -> void:
	if seed_value < 0:
		rng.randomize()
	else:
		rng.seed = seed_value
	players = [_new_player(), _new_player()]
	number_deck.clear()
	trump_deck = Catalog.make_deck()
	var chance = float(config["hard_chance"])
	if chance == 0.0 or chance == 1.0:
		trump_deck = trump_deck.filter(func(id): return Catalog.is_hard(id) == (chance == 1.0))
	if config["preset"] == "pure":
		trump_deck.clear()
	trump_discard.clear()
	event_log.clear()
	phase = "idle"
	round_number = 1
	base_bet = 1
	turn_serial = 0
	deal_serial = 0
	consecutive_timeouts = [0, 0]
	match_winner = -2
	last_round_result.clear()
	last_error = ""
	round_first_player = rng.randi_range(0, 1)
	_shuffle(trump_deck)
	for player_index in range(2):
		_draw_trumps(player_index, int(config["starting_trumps"]))
	_log("Новый матч. Первым ходит %s." % player_name(round_first_player))
	_deal_round(false)

func _new_player() -> Dictionary:
	return {
		"lives": int(config["lives"]),
		"hidden": 0,
		"open": [],
		"trumps": [],
		"table": []
	}

func perform_action(player: int, action: Dictionary) -> bool:
	last_error = ""
	var action_type = action.get("type", "")
	if action_type == "continue":
		return continue_round()
	if action_type == "timeout":
		return _timeout(player)
	if phase != "turn":
		last_error = "Сейчас нельзя выполнить действие."
		return false
	if player != current_player:
		last_error = "Сейчас ход другого игрока."
		return false
	var succeeded = false
	match action_type:
		"hit":
			succeeded = hit(player)
		"stay":
			succeeded = stay(player)
		"trump":
			succeeded = play_trump(player, action.get("card", ""))
		_:
			last_error = "Неизвестное действие."
	if succeeded:
		consecutive_timeouts[player] = 0
	return succeeded

func get_legal_actions(player: int) -> Dictionary:
	var result = {"hit": false, "stay": false, "trumps": []}
	if phase != "turn" or player != current_player:
		return result
	result["stay"] = true
	result["hit"] = not number_deck.is_empty() and not number_draw_blocked(player)
	if config["preset"] != "pure" and turn_trump_count < MAX_TRUMPS_PER_TURN and not trumps_locked(player):
		result["trumps"] = players[player]["trumps"].duplicate()
	return result

func hit(player: int) -> bool:
	if phase != "turn" or player != current_player:
		last_error = "Сейчас нельзя взять карту."
		return false
	if number_deck.is_empty() or number_draw_blocked(player):
		last_error = "Получение числовой карты сейчас запрещено."
		return false
	_draw_next_number(player)
	if config["preset"] != "pure" and rng.randf() < float(config["bonus_trump_chance"]):
		_draw_trumps(player, 1)
	consecutive_stays = 0
	_pass_turn()
	return true

func stay(player: int) -> bool:
	if phase != "turn" or player != current_player:
		last_error = "Сейчас нельзя остановиться."
		return false
	_log("%s останавливается." % player_name(player))
	consecutive_stays += 1
	if consecutive_stays >= 2:
		_finish_round()
	else:
		_pass_turn()
	return true

func play_trump(player: int, card_id: String) -> bool:
	if phase != "turn" or player != current_player:
		last_error = "Козырь можно сыграть только в свой ход."
		return false
	if config["preset"] == "pure" or turn_trump_count >= MAX_TRUMPS_PER_TURN:
		last_error = "Trump play unavailable in this mode or turn."
		return false
	var hand = players[player]["trumps"]
	var hand_index = hand.find(card_id)
	if hand_index < 0:
		last_error = "Этого козыря нет в руке."
		return false
	if trumps_locked(player):
		last_error = "Уничтожить++ запрещает вам играть козыри."
		return false
	var definition = Catalog.get_trump(card_id)
	if definition.is_empty():
		last_error = "Неизвестный козырь."
		return false
	var old_target = get_target()
	var old_bets = [get_bet(0), get_bet(1)]
	hand.remove_at(hand_index)
	turn_trump_count += 1
	_log("%s играет «%s»." % [player_name(player), definition["name"]])
	if Catalog.GOAL_CARDS.has(card_id):
		_remove_goal_cards()
	if definition["kind"] == "persistent":
		players[player]["table"].append(card_id)
	abort_requested = false
	_apply_trump_effect(player, card_id)
	if definition["kind"] == "instant":
		trump_discard.append(card_id)
	_log("Эффект: %s" % definition["text"])
	if old_target != get_target():
		_log("Цель: %d → %d." % [old_target, get_target()])
	for index in range(2):
		if old_bets[index] != get_bet(index):
			_log("Ставка (%s): %d → %d." % [player_name(index), old_bets[index], get_bet(index)])
	if abort_requested:
		_abort_round()
		return true
	_disarm_mind_shift(player)
	if card_id != "harvest":
		var harvest_count = players[player]["table"].count("harvest")
		_draw_trumps(player, harvest_count)
	return true

func _apply_trump_effect(player: int, card_id: String) -> void:
	var opponent = 1 - player
	match card_id:
		"one_up", "two_up":
			_draw_trumps(player, 1)
		"two_up_plus":
			_return_last_open(opponent)
		"shield_assault":
			_remove_shields(player, 3)
		"shield_assault_plus":
			_remove_shields(player, 2)
		"card_2":
			_draw_specific_number(player, 2)
		"card_3":
			_draw_specific_number(player, 3)
		"card_4":
			_draw_specific_number(player, 4)
		"card_5":
			_draw_specific_number(player, 5)
		"card_6":
			_draw_specific_number(player, 6)
		"card_7":
			_draw_specific_number(player, 7)
		"perfect_draw", "perfect_draw_plus":
			_draw_best_number(player)
		"ultimate_draw":
			_draw_best_number(player)
			_draw_trumps(player, 1)
		"return_card":
			_return_last_open(player)
		"remove_card":
			_return_last_open(opponent)
		"exchange":
			_exchange_last_open(player)
		"curse":
			_discard_random_trumps(player, 1)
			_draw_highest_number(opponent)
		"love_enemy":
			_draw_best_number(opponent)
		"destroy":
			_discard_last_table_card(opponent)
		"destroy_plus", "destroy_plus_plus":
			_discard_table(opponent)
		"trump_switch":
			_discard_random_trumps(player, 2)
			_draw_trumps(player, 3)
		"trump_switch_plus":
			_discard_random_trumps(player, 1)
			_draw_trumps(player, 3)
		"conjure":
			_draw_trumps(player, 2)
		"happiness":
			_draw_trumps(0, 1)
			_draw_trumps(1, 1)
		"oblivion":
			abort_requested = true

func _deal_round(draw_round_trump: bool) -> void:
	_clear_tables()
	number_deck.clear()
	for value in range(1, 12):
		number_deck.append(value)
	_shuffle(number_deck)
	for player_index in range(2):
		players[player_index]["hidden"] = 0
		players[player_index]["open"] = []
		if draw_round_trump:
			_draw_trumps(player_index, 1)
	for player_index in range(2):
		players[player_index]["hidden"] = number_deck.pop_back()
	for player_index in range(2):
		players[player_index]["open"].append(number_deck.pop_back())
	consecutive_stays = 0
	turn_trump_count = 0
	turn_serial += 1
	deal_serial += 1
	current_player = round_first_player
	phase = "turn"
	abort_requested = false
	last_round_result = {}
	_log("Раунд %d: ставка %d, цель %d." % [round_number, base_bet, get_target()])

func _finish_round() -> void:
	var totals = [get_total(0), get_total(1)]
	var bets = [get_bet(0), get_bet(1)]
	var target = get_target()
	var winner = _round_winner(totals[0], totals[1], target)
	var damage = [0, 0]
	if winner >= 0:
		var loser = 1 - winner
		damage[loser] = bets[loser]
	elif bool(config["tie_damage"]):
		damage[0] = bets[0]
		damage[1] = bets[1]
	for player_index in range(2):
		players[player_index]["lives"] = maxi(0, players[player_index]["lives"] - damage[player_index])
	_apply_end_round_mind_shifts()
	last_round_result = {
		"winner": winner,
		"totals": totals,
		"bets": bets,
		"damage": damage,
		"target": target
	}
	_clear_tables()
	_log(_round_result_text(winner, totals, damage))
	base_bet += 1
	round_number += 1
	round_first_player = 1 - round_first_player
	phase = "round_over"
	if players[0]["lives"] <= 0 or players[1]["lives"] <= 0:
		phase = "match_over"
		if players[0]["lives"] <= 0 and players[1]["lives"] <= 0:
			match_winner = -1
		elif players[0]["lives"] <= 0:
			match_winner = 1
		else:
			match_winner = 0
		_log("Матч завершён.")

func _round_winner(total_a: int, total_b: int, target: int) -> int:
	if total_a == total_b:
		return -1
	var bust_a = total_a > target
	var bust_b = total_b > target
	if bust_a and bust_b:
		return 0 if total_a < total_b else 1
	if bust_a:
		return 1
	if bust_b:
		return 0
	return 0 if total_a > total_b else 1

func _round_result_text(winner: int, totals: Array, damage: Array) -> String:
	if winner < 0:
		return "Ничья при вскрытии: %d:%d." % [totals[0], totals[1]]
	return "%s выигрывает раунд %d:%d. Урон: %d." % [player_name(winner), totals[0], totals[1], damage[1 - winner]]

func continue_round() -> bool:
	last_error = ""
	if phase != "round_over":
		last_error = "Раунд ещё не завершён."
		return false
	_deal_round(true)
	return true

func _abort_round() -> void:
	_log("Забвение: раунд пересдаётся без урона и роста ставки.")
	var previous_player = current_player
	var previous_count = turn_trump_count
	_deal_round(false)
	if current_player == previous_player:
		turn_trump_count = previous_count

func _timeout(player: int) -> bool:
	last_error = ""
	if phase != "turn" or player != current_player:
		last_error = "Таймер относится к текущему игроку."
		return false
	consecutive_timeouts[player] += 1
	_log("У %s истёк таймер (%d/3)." % [player_name(player), consecutive_timeouts[player]])
	if consecutive_timeouts[player] >= 3:
		match_winner = 1 - player
		phase = "match_over"
		last_round_result = {}
		_log("%s проигрывает матч после трёх таймаутов подряд." % player_name(player))
		return true
	return stay(player)

func get_total(player: int) -> int:
	var total = int(players[player]["hidden"])
	for value in players[player]["open"]:
		total += int(value)
	return total

func get_public_total(player: int) -> int:
	var total = 0
	for value in players[player]["open"]:
		total += int(value)
	return total

func get_target() -> int:
	for player_index in range(2):
		for card_id in players[player_index]["table"]:
			if Catalog.GOAL_CARDS.has(card_id):
				return int(Catalog.GOAL_CARDS[card_id])
	return 21

func get_bet(player: int) -> int:
	var opponent = 1 - player
	var bet = base_bet
	for card_id in players[player]["table"]:
		match card_id:
			"shield":
				bet -= 1
			"shield_plus":
				bet -= 2
			"conjure":
				bet += 1
			"desperation":
				bet += 3
	for card_id in players[opponent]["table"]:
		match card_id:
			"one_up":
				bet += 1
			"two_up", "two_up_plus":
				bet += 2
			"shield_assault":
				bet += 3
			"shield_assault_plus":
				bet += 5
			"perfect_draw_plus":
				bet += 3
			"desire":
				bet += floori(float(players[player]["trumps"].size()) / 2.0)
			"desperation":
				bet += 3
	return maxi(1, bet)

func trumps_locked(player: int) -> bool:
	return players[1 - player]["table"].has("destroy_plus_plus")

func number_draw_blocked(player: int) -> bool:
	return players[1 - player]["table"].has("dead_silence")

func _draw_next_number(player: int) -> bool:
	if number_deck.is_empty() or number_draw_blocked(player):
		return false
	var value = number_deck.pop_back()
	players[player]["open"].append(value)
	_log("%s получает открытую карту %d." % [player_name(player), value])
	return true

func _draw_specific_number(player: int, value: int) -> bool:
	if number_draw_blocked(player):
		_log("Мёртвая тишина запрещает добор.")
		return false
	var deck_index = number_deck.find(value)
	if deck_index < 0:
		return false
	number_deck.remove_at(deck_index)
	players[player]["open"].append(value)
	_log("%s получает открытую карту %d." % [player_name(player), value])
	return true

func _draw_best_number(player: int) -> bool:
	if number_deck.is_empty() or number_draw_blocked(player):
		return false
	var remaining = get_target() - get_total(player)
	var best = -1
	var smallest = 12
	for value in number_deck:
		if value <= remaining:
			best = maxi(best, value)
		smallest = mini(smallest, value)
	if best < 0:
		best = smallest
	return _draw_specific_number(player, best)

func _draw_highest_number(player: int) -> bool:
	if number_deck.is_empty() or number_draw_blocked(player):
		return false
	var highest = 0
	for value in number_deck:
		highest = maxi(highest, value)
	return _draw_specific_number(player, highest)

func _return_last_open(player: int) -> bool:
	var open_cards = players[player]["open"]
	if open_cards.is_empty():
		return false
	var value = open_cards.pop_back()
	var insert_at = rng.randi_range(0, number_deck.size())
	number_deck.insert(insert_at, value)
	_log("Открытая карта %d возвращается в колоду." % value)
	return true

func _exchange_last_open(player: int) -> bool:
	var opponent = 1 - player
	if players[player]["open"].is_empty() or players[opponent]["open"].is_empty():
		return false
	var own_card = players[player]["open"].pop_back()
	var opponent_card = players[opponent]["open"].pop_back()
	players[player]["open"].append(opponent_card)
	players[opponent]["open"].append(own_card)
	_log("Последние открытые карты обменяны.")
	return true

func _draw_trumps(player: int, count: int) -> void:
	if config["preset"] == "pure":
		return
	for draw_index in range(count):
		var chance = float(config["hard_chance"])
		var hard = chance >= 1.0 or (chance > 0.0 and rng.randf() < chance)
		var candidates = []
		for i in range(trump_deck.size()):
			if Catalog.is_hard(trump_deck[i]) == hard:
				candidates.append(i)
		if candidates.is_empty():
			for i in range(trump_discard.size() - 1, -1, -1):
				if Catalog.is_hard(trump_discard[i]) == hard:
					trump_deck.append(trump_discard.pop_at(i))
					candidates.append(trump_deck.size() - 1)
		if candidates.is_empty():
			# Preserve finite copies; use the other permitted class if exhausted.
			if trump_deck.is_empty():
				trump_deck = trump_discard.duplicate()
				trump_discard.clear()
			if trump_deck.is_empty():
				return
			for i in range(trump_deck.size()):
				candidates.append(i)
		var card_id = trump_deck.pop_at(candidates[rng.randi_range(0, candidates.size() - 1)])
		if players[player]["trumps"].size() >= int(config["hand_limit"]):
			trump_discard.append(card_id)
			_log("Лишний козырь «%s» сброшен из-за лимита руки." % Catalog.trump_name(card_id))
		else:
			players[player]["trumps"].append(card_id)

func _discard_random_trumps(player: int, count: int) -> void:
	for discard_index in range(count):
		var hand = players[player]["trumps"]
		if hand.is_empty():
			return
		var hand_index = rng.randi_range(0, hand.size() - 1)
		var card_id = hand[hand_index]
		hand.remove_at(hand_index)
		trump_discard.append(card_id)
		_log("%s сбрасывает «%s»." % [player_name(player), Catalog.trump_name(card_id)])

func _discard_last_table_card(player: int) -> void:
	if players[player]["table"].is_empty():
		return
	var card_id = players[player]["table"].pop_back()
	trump_discard.append(card_id)
	_log("«%s» уходит со стола в сброс." % Catalog.trump_name(card_id))

func _discard_table(player: int) -> void:
	while not players[player]["table"].is_empty():
		trump_discard.append(players[player]["table"].pop_back())

func _clear_tables() -> void:
	if players.is_empty():
		return
	_discard_table(0)
	_discard_table(1)

func _remove_goal_cards() -> void:
	for player_index in range(2):
		var table = players[player_index]["table"]
		for table_index in range(table.size() - 1, -1, -1):
			if Catalog.GOAL_CARDS.has(table[table_index]):
				trump_discard.append(table[table_index])
				table.remove_at(table_index)

func _remove_shields(player: int, count: int) -> void:
	var removed = 0
	var table = players[player]["table"]
	for table_index in range(table.size() - 1, -1, -1):
		if removed >= count:
			break
		if table[table_index] == "shield" or table[table_index] == "shield_plus":
			trump_discard.append(table[table_index])
			table.remove_at(table_index)
			removed += 1

func _disarm_mind_shift(player: int) -> void:
	var opponent_table = players[1 - player]["table"]
	for table_index in range(opponent_table.size() - 1, -1, -1):
		var card_id = opponent_table[table_index]
		var threshold = 2 if card_id == "mind_shift" else 3
		if (card_id == "mind_shift" or card_id == "mind_shift_plus") and turn_trump_count >= threshold:
			trump_discard.append(card_id)
			opponent_table.remove_at(table_index)
			_log("«%s» снята после серии козырей." % Catalog.trump_name(card_id))

func _apply_end_round_mind_shifts() -> void:
	for owner in range(2):
		var opponent = 1 - owner
		if players[owner]["table"].has("mind_shift"):
			var count = floori(float(players[opponent]["trumps"].size()) / 2.0)
			_discard_random_trumps(opponent, count)
		if players[owner]["table"].has("mind_shift_plus"):
			_discard_random_trumps(opponent, players[opponent]["trumps"].size())

func _pass_turn() -> void:
	current_player = 1 - current_player
	turn_trump_count = 0
	turn_serial += 1

func _shuffle(array: Array) -> void:
	if array.size() < 2:
		return
	for index in range(array.size() - 1, 0, -1):
		var other = rng.randi_range(0, index)
		var temporary = array[index]
		array[index] = array[other]
		array[other] = temporary

func _log(message: String) -> void:
	event_log.append(message)
	if event_log.size() > 100:
		event_log.pop_front()

func player_name(player: int) -> String:
	return "Вы" if player == 0 else "Бот"

func get_view(viewer: int) -> Dictionary:
	var public_players = []
	for player_index in range(2):
		var can_see_hidden = viewer == player_index or phase == "round_over" or phase == "match_over"
		var own_hand = viewer == player_index
		public_players.append({
			"lives": players[player_index]["lives"],
			"hidden": players[player_index]["hidden"] if can_see_hidden else -1,
			"open": players[player_index]["open"].duplicate(),
			"trumps": players[player_index]["trumps"].duplicate() if own_hand else [],
			"trump_count": players[player_index]["trumps"].size() if own_hand else -1,
			"table": players[player_index]["table"].duplicate(),
			"bet": get_bet(player_index),
			"public_total": get_public_total(player_index)
		})
	return {
		"phase": phase,
		"current_player": current_player,
		"turn_serial": turn_serial,
		"deal_serial": deal_serial,
		"round": round_number,
		"base_bet": base_bet,
		"target": get_target(),
		"number_deck_count": number_deck.size(),
		"trump_deck_count": trump_deck.size(),
		"trump_discard_count": trump_discard.size(),
		"players": public_players,
		"legal_actions": get_legal_actions(viewer),
		"result": last_round_result.duplicate(true),
		"match_winner": match_winner,
		"timeouts": consecutive_timeouts.duplicate(),
		"log": event_log.slice(maxi(0, event_log.size() - 30), event_log.size())
	}
