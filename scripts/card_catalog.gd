class_name CardCatalog
extends RefCounted

const NUMBER_COLUMNS = 6
const TRUMP_COLUMNS = 7

# Atlas positions follow the supplied sheets, left to right and top to bottom.
const TRUMP_LIST = [
	{"id": "one_up", "name": "Надбавка", "kind": "persistent", "copies": 3, "row": 0, "col": 0, "text": "Возьмите 1 козырь. Ставка противника +1, пока карта на столе."},
	{"id": "two_up", "name": "Двойная надбавка", "kind": "persistent", "copies": 2, "row": 0, "col": 1, "text": "Возьмите 1 козырь. Ставка противника +2, пока карта на столе."},
	{"id": "two_up_plus", "name": "Двойная надбавка+", "kind": "persistent", "copies": 1, "row": 0, "col": 2, "text": "Верните последнюю открытую карту противника. Его ставка +2."},
	{"id": "shield", "name": "Щит", "kind": "persistent", "copies": 3, "row": 0, "col": 3, "text": "Ваша ставка −1, пока карта на столе."},
	{"id": "shield_plus", "name": "Щит+", "kind": "persistent", "copies": 2, "row": 0, "col": 4, "text": "Ваша ставка −2, пока карта на столе."},
	{"id": "shield_assault", "name": "Щит-атака", "kind": "persistent", "copies": 1, "row": 0, "col": 5, "text": "Уберите до 3 своих Щитов. Ставка противника +3."},
	{"id": "shield_assault_plus", "name": "Щит-атака+", "kind": "persistent", "copies": 1, "row": 0, "col": 6, "text": "Уберите до 2 своих Щитов. Ставка противника +5."},
	{"id": "desire", "name": "Желание", "kind": "persistent", "copies": 1, "row": 1, "col": 0, "text": "Ставка противника +½ числа козырей в его руке, округление вниз."},
	{"id": "desperation", "name": "Отчаяние", "kind": "persistent", "copies": 1, "row": 1, "col": 1, "text": "Ставки обоих игроков +3, пока карта на столе."},
	{"id": "card_2", "name": "Карта 2", "kind": "instant", "copies": 2, "row": 1, "col": 2, "text": "Возьмите из числовой колоды карту 2, если она там есть."},
	{"id": "card_3", "name": "Карта 3", "kind": "instant", "copies": 2, "row": 1, "col": 3, "text": "Возьмите из числовой колоды карту 3, если она там есть."},
	{"id": "card_4", "name": "Карта 4", "kind": "instant", "copies": 2, "row": 1, "col": 4, "text": "Возьмите из числовой колоды карту 4, если она там есть."},
	{"id": "card_5", "name": "Карта 5", "kind": "instant", "copies": 2, "row": 1, "col": 5, "text": "Возьмите из числовой колоды карту 5, если она там есть."},
	{"id": "card_6", "name": "Карта 6", "kind": "instant", "copies": 2, "row": 1, "col": 6, "text": "Возьмите из числовой колоды карту 6, если она там есть."},
	{"id": "card_7", "name": "Карта 7", "kind": "instant", "copies": 2, "row": 2, "col": 0, "text": "Возьмите из числовой колоды карту 7, если она там есть."},
	{"id": "perfect_draw", "name": "Идеальный розыгрыш", "kind": "instant", "copies": 2, "row": 2, "col": 1, "text": "Возьмите лучшую карту без перебора или наименьшую оставшуюся."},
	{"id": "perfect_draw_plus", "name": "Идеальный розыгрыш+", "kind": "persistent", "copies": 1, "row": 2, "col": 2, "text": "Идеальный розыгрыш и ставка противника +3."},
	{"id": "ultimate_draw", "name": "Максимальный розыгрыш", "kind": "instant", "copies": 1, "row": 2, "col": 3, "text": "Идеальный розыгрыш и 1 козырь."},
	{"id": "return_card", "name": "Вернуть", "kind": "instant", "copies": 2, "row": 2, "col": 4, "text": "Верните свою последнюю открытую числовую карту в колоду."},
	{"id": "remove_card", "name": "Убрать", "kind": "instant", "copies": 2, "row": 2, "col": 5, "text": "Верните последнюю открытую карту противника в колоду."},
	{"id": "exchange", "name": "Обмен", "kind": "instant", "copies": 2, "row": 2, "col": 6, "text": "Обменяйтесь с противником последними открытыми картами."},
	{"id": "curse", "name": "Проклятие", "kind": "instant", "copies": 1, "row": 3, "col": 0, "text": "Сбросьте случайный козырь. Противник берёт наибольшую числовую карту."},
	{"id": "love_enemy", "name": "Люби своего врага", "kind": "instant", "copies": 1, "row": 3, "col": 1, "text": "Противник берёт лучшую карту без перебора или наименьшую."},
	{"id": "go_17", "name": "Стремление к 17", "kind": "persistent", "copies": 1, "row": 3, "col": 2, "text": "Цель раунда — 17. Заменяет другое Стремление."},
	{"id": "go_24", "name": "Стремление к 24", "kind": "persistent", "copies": 2, "row": 3, "col": 3, "text": "Цель раунда — 24. Заменяет другое Стремление."},
	{"id": "go_27", "name": "Стремление к 27", "kind": "persistent", "copies": 1, "row": 3, "col": 4, "text": "Цель раунда — 27. Заменяет другое Стремление."},
	{"id": "destroy", "name": "Уничтожить", "kind": "instant", "copies": 2, "row": 3, "col": 5, "text": "Уберите последний постоянный козырь противника."},
	{"id": "destroy_plus", "name": "Уничтожить+", "kind": "instant", "copies": 1, "row": 3, "col": 6, "text": "Уберите все козыри противника со стола."},
	{"id": "destroy_plus_plus", "name": "Уничтожить++", "kind": "persistent", "copies": 1, "row": 4, "col": 0, "text": "Уберите все козыри противника и запретите ему играть козыри."},
	{"id": "trump_switch", "name": "Смена козырей", "kind": "instant", "copies": 1, "row": 4, "col": 1, "text": "Сбросьте до 2 случайных козырей и возьмите 3 новых."},
	{"id": "trump_switch_plus", "name": "Смена козырей+", "kind": "instant", "copies": 1, "row": 4, "col": 2, "text": "Сбросьте 1 случайный козырь и возьмите 3 новых."},
	{"id": "mind_shift", "name": "Смена разума", "kind": "persistent", "copies": 1, "row": 4, "col": 3, "text": "В конце раунда противник теряет половину козырей. Снимается после его 2 козырей за ход."},
	{"id": "mind_shift_plus", "name": "Смена разума+", "kind": "persistent", "copies": 1, "row": 4, "col": 4, "text": "В конце раунда противник теряет все козыри. Снимается после его 3 козырей за ход."},
	{"id": "conjure", "name": "Заклинание", "kind": "persistent", "copies": 1, "row": 4, "col": 5, "text": "Возьмите 2 козыря. Ваша ставка +1."},
	{"id": "harvest", "name": "Жатва", "kind": "persistent", "copies": 1, "row": 4, "col": 6, "text": "После каждого вашего следующего козыря берите 1 козырь."},
	{"id": "happiness", "name": "Счастье", "kind": "instant", "copies": 1, "row": 5, "col": 0, "text": "Оба игрока берут по 1 козырю."},
	{"id": "oblivion", "name": "Забвение", "kind": "instant", "copies": 1, "row": 5, "col": 1, "text": "Пересдайте раунд без урона, роста ставки и повторного добора козырей."},
	{"id": "dead_silence", "name": "Мёртвая тишина", "kind": "persistent", "copies": 1, "row": 5, "col": 2, "text": "Противник не может получать числовые карты, пока карта на столе."}
]

const HARD_TRUMPS = ["two_up_plus", "shield_assault", "shield_assault_plus", "desire", "desperation", "perfect_draw", "perfect_draw_plus", "ultimate_draw", "curse", "go_17", "go_24", "go_27", "destroy_plus", "destroy_plus_plus", "mind_shift", "mind_shift_plus", "harvest", "oblivion", "dead_silence"]

static func is_hard(card_id: String) -> bool:
	return HARD_TRUMPS.has(card_id)

const GOAL_CARDS = {"go_17": 17, "go_24": 24, "go_27": 27}
const CARD_BACK_PATH = "res://assets/cards/card_back_cropped.png"

static var card_back_cache: Texture2D

# Loaded on first use so the headless room server can use the catalog without any imported textures.
static func card_back_texture() -> Texture2D:
	if card_back_cache == null:
		card_back_cache = load(CARD_BACK_PATH)
	return card_back_cache

static func get_trump(card_id: String) -> Dictionary:
	for card in TRUMP_LIST:
		if card["id"] == card_id:
			return card
	return {}

static func make_deck() -> Array:
	var deck = []
	for card in TRUMP_LIST:
		for copy_index in range(card["copies"]):
			deck.append(card["id"])
	return deck

static func trump_name(card_id: String) -> String:
	return get_trump(card_id).get("name", card_id)
