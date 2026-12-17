#!/bin/sh
python3 /app/profile_db.py &
exec godot --headless --audio-driver Dummy --path /app --script res://server/server_main.gd
