extends SceneTree

# Entry point: godot --headless --path . --script res://server/server_main.gd -- --port=10000
# Render and similar hosts pass the port in the PORT environment variable.

const OnlineServer = preload("res://server/online_server.gd")

func _initialize():
	var port = 10000
	if OS.has_environment("PORT") and OS.get_environment("PORT").is_valid_int():
		port = int(OS.get_environment("PORT"))
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--port="):
			port = int(argument.substr(7))
	Engine.max_fps = 30
	OS.low_processor_usage_mode = true
	var server = OnlineServer.new()
	root.add_child(server)
	var error = server.start(port)
	if error != OK:
		printerr("TWENTY-ONE SERVER: cannot listen on port %d (error %d)" % [port, error])
		quit(1)
		return
	print("TWENTY-ONE SERVER: listening on port %d" % port)
