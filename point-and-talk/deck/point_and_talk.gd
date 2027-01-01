extends Node
## Point and Talk inside a Godot game (4.5 or later): logs what the game was doing during a
## recording (`note`, `play_state`, `facts`, `snapshot`, errors), for the review.
##
## On a PC, Point and Talk records the picture, the voice and the presses itself. This listens on
## the loopback port in the project setting `point_and_talk/link_port`, in debug builds only, and
## hands over its log when the recording stops (afkmode's point-and-talk/docs/companion-protocol.md).
##
## On a machine that recorder cannot run on (the Steam Deck), this also starts and stops a recording
## from the pad, shows it on screen, lets a finger point at things and logs what the player pressed.
## The picture and the voice come from afkmode's deck_recorder.py, which runs beside the game; the
## two talk through files in `user://talk/`.
##
## A copy of afkmode's point-and-talk/deck/point_and_talk.gd (`afkmode talk deck recorder
## --copy-to DIR`): change it there. Add it as an autoload.
##
## The Deck part is off unless the game was launched with `-- --talk` (`afkmode talk deck send` does), or
## `--talk=<commit>` to name the build in the session. Everything stays on this machine until
## `afkmode talk deck fetch`.

const FOLDER := "user://talk"
## Written by the game: what it wants. Written by the recorder: what it is doing.
const REQUEST := FOLDER + "/request.json"
const HELPER := FOLDER + "/helper.json"
## Holding both sticks pressed for three seconds starts or stops it; nothing else in the game uses
## them.
const CHORD := [JOY_BUTTON_LEFT_STICK, JOY_BUTTON_RIGHT_STICK]
const CHORD_HOLD_SECONDS := 3.0
const CHORD_PROMPT_DELAY := 0.2
const TICK_SECONDS := 0.5
## A recorder silent for this long is not there.
const HELPER_FRESH_SECONDS := 5.0
## How long the recorder may take to answer a start.
const START_SECONDS := 10.0
const STATE_SECONDS := 2.0
const POINTER_SECONDS := 0.05
const FACTS_SECONDS := 0.1
## At least this long between two snapshots, unless one is asked for at once.
const SNAPSHOT_SECONDS := 10.0
const NOTICE_SECONDS := 4.0
const CENTER_NOTICE_SECONDS := 2.0
const BADGE_SIZE := 20
const HOLD_FONT_SIZE := 28
const CENTER_FONT_SIZE := 44
const TRIGGER_DOWN := 0.5
const STICK_DEADZONE := 0.25
## afkmode's names (point-and-talk/src/afkmode_talk/input_track.py).
const PAD_NAMES := {
	JOY_BUTTON_A: "A", JOY_BUTTON_B: "B", JOY_BUTTON_X: "X", JOY_BUTTON_Y: "Y",
	JOY_BUTTON_LEFT_SHOULDER: "LeftShoulder", JOY_BUTTON_RIGHT_SHOULDER: "RightShoulder",
	JOY_BUTTON_BACK: "Back", JOY_BUTTON_START: "Start", JOY_BUTTON_GUIDE: "Guide",
	JOY_BUTTON_LEFT_STICK: "LeftThumb", JOY_BUTTON_RIGHT_STICK: "RightThumb",
	JOY_BUTTON_DPAD_UP: "DPadUp", JOY_BUTTON_DPAD_DOWN: "DPadDown",
	JOY_BUTTON_DPAD_LEFT: "DPadLeft", JOY_BUTTON_DPAD_RIGHT: "DPadRight",
}
const KEY_NAMES := ["Up", "Down", "Left", "Right", "Space", "Enter", "Escape", "Tab", "Shift", "Ctrl", "Alt"]
const STICK_DIRECTIONS := ["right", "up-right", "up", "up-left", "left", "down-left", "down", "down-right"]

const LINK_SETTING := "point_and_talk/link_port"
const LINK_SCHEMA := "afkmode.talk.companion/1"
const LINK_FOLDER := FOLDER + "/link"
const LINK_MAX_LINE := 65536
## Another copy of the game may hold the port: try again this often.
const LINK_RETRY_SECONDS := 5.0
## Logs handed over are copied by the recorder; this many stay here, for `afkmode talk attach`.
const LINK_KEPT := 5

enum State { IDLE, STARTING, RECORDING, SAVING }

## Launched for recording at all.
var active := false
## The game's own answer to "what is happening now", a Dictionary of plain values. Logged as a
## `state` event every STATE_SECONDS, with the frame rate. For what changes all the time. Optional.
var play_state := Callable()
## What stays true for a while (the open panel, the selected thing), a Dictionary of plain values.
## Looked at every FACTS_SECONDS; each key is logged as a state line when its value changes. Optional.
var facts := Callable()
## The whole saved game: {"label" (a few words), "save" (a Dictionary to reopen it from), "mark" (a
## number that stays the same while nothing worth a new snapshot changed)}, or {}. Taken at the
## start and the end, and after `snapshot_due`. Optional.
var snapshot := Callable()
## Translates the few words shown on screen (English in, String out). Optional: tr() without it.
var translate := Callable()

var _state := State.IDLE
var _build := ""
var _id := ""
var _events: FileAccess
var _input_log: FileAccess
var _pointer: FileAccess
## What the recorder last said.
var _helper_said := {}
var _tick_left := 0.0
var _state_left := 0.0
var _started := 0.0
var _pointer_at := 0.0
var _pointer_buttons := 0
## The finger that points, or -1. Windows numbers them as it likes.
var _finger := -1
var _marks: Marks
## Triggers and stick directions as last logged, by "<device> <control>".
var _held := {}
var _sticks := {}
var _badge: Label
var _notice_left := 0.0
var _hold_overlay: CenterContainer
var _hold_ring: HoldRing
var _hold_label: Label
var _center_overlay: CenterContainer
var _center_notice: Label
var _center_notice_left := 0.0
var _chord_device := -1
## The real clock at the last frame: a game may slow or stop its own with Engine.time_scale.
var _frame_at := 0
var _chord_elapsed := 0.0
var _chord_triggered := false
var _chord_will_start := false
var _chord_buttons := {}
var _facts_left := 0.0
## Each fact's value as last logged, as JSON.
var _facts_said := {}
var _snapshot_wanted := false
var _snapshot_left := 0.0
var _snapshot_mark := 0
var _errors: ErrorLog
var _link_port := 0
var _link: TCPServer
var _link_retry_left := 0.0
var _takes: Array[Take] = []
var _take_count := 0


func _ready() -> void:
	set_process(false)
	for arg in OS.get_cmdline_user_args():
		if arg == "--talk" or arg.begins_with("--talk="):
			active = not OS.has_feature("web")
			_build = arg.trim_prefix("--talk").trim_prefix("=")
	_link_port = _wanted_link_port()
	if not active and _link_port == 0:
		return
	process_mode = Node.PROCESS_MODE_ALWAYS
	_frame_at = Time.get_ticks_usec()
	set_process(true)
	if not active:
		return
	DirAccess.make_dir_recursive_absolute(FOLDER)
	_build_overlay()
	# The window's own signal: every event, before any screen can keep it for itself.
	get_window().window_input.connect(_observe)


func _notification(what: int) -> void:
	if what != NOTIFICATION_EXIT_TREE:
		return
	if active and _state != State.IDLE:
		_close_logs()
		_write_json(REQUEST, {"t": _now(), "record": false, "id": _id})
	for take in _takes:
		_hand_over(take)
		take.peer.disconnect_from_host()
	_takes.clear()
	_watch_errors(false)


## Something happened in the game, for the session's timeline. A no-op unless recording. In `data`,
## `label` is a sentence for the review and `"notable": true` says the moment is worth a look.
func note(event_name: String, data := {}) -> void:
	if not is_logging():
		return
	var line := {"event": event_name}
	line.merge(data)
	_log(line)


func is_logging() -> bool:
	return _events != null or _takes.any(func(take: Take) -> bool: return take.writing)


## The saved game changed: logs a new snapshot within SNAPSHOT_SECONDS, or at the next frame.
func snapshot_due(at_once := false) -> void:
	_snapshot_wanted = true
	if at_once:
		_snapshot_left = 0.0


func _log(line: Dictionary) -> void:
	if not line.has("t"):
		line["t"] = _now()
	var text := JSON.stringify(line)
	if _events != null:
		_events.store_line(text)
	for take in _takes:
		if take.writing:
			take.file.store_line(text)


## A recording begins or resumes: everything that is true now, so the review knows it from the
## first second.
func _log_everything() -> void:
	_watch_errors(true)
	_log({"kind": "state", "key": "setup", "value": {"build": _build,
		"version": str(ProjectSettings.get_setting("application/config/version", "")),
		"engine": Engine.get_version_info()["string"], "debug": OS.is_debug_build(), "os": OS.get_distribution_name(),
		"renderer": RenderingServer.get_current_rendering_method(), "gpu": RenderingServer.get_video_adapter_name(),
		"window": [get_window().size.x, get_window().size.y], "pads": Input.get_connected_joypads().map(Input.get_joy_name)}})
	_facts_said.clear()
	_log_facts()
	_log_snapshot(true)
	_note_state()


func _log_facts() -> void:
	var now := {}
	var scene := get_tree().current_scene
	if scene != null:
		now["scene"] = scene.scene_file_path.get_file().get_basename()
	if facts.is_valid():
		now.merge(facts.call())
	for key: String in _facts_said:
		if not now.has(key):
			now[key] = null
	for key: String in now:
		var text := JSON.stringify(now[key])
		if _facts_said.get(key, "null") != text:
			_facts_said[key] = text
			_log({"kind": "state", "key": key, "value": now[key]})


func _log_snapshot(always := false, t := 0.0) -> void:
	_snapshot_wanted = false
	var taken: Dictionary = snapshot.call() if snapshot.is_valid() else {}
	if taken.is_empty() or (not always and int(taken["mark"]) == _snapshot_mark):
		return
	_snapshot_mark = int(taken["mark"])
	_snapshot_left = SNAPSHOT_SECONDS
	_log({"t": t if t > 0.0 else _now(), "kind": "state", "key": "save", "value": taken["label"], "save": taken["save"]})


func _watch_errors(on: bool) -> void:
	if on and _errors == null:
		_errors = ErrorLog.new()
		OS.add_logger(_errors)
	elif not on and _errors != null:
		OS.remove_logger(_errors)
		_errors = null


## Per frame while a recording is logged.
func _tick_log(real_delta: float) -> void:
	_state_left -= real_delta
	if _state_left <= 0.0:
		_state_left = STATE_SECONDS
		_note_state()
	_facts_left -= real_delta
	if _facts_left <= 0.0:
		_facts_left = FACTS_SECONDS
		_log_facts()
	_snapshot_left -= real_delta
	if _snapshot_wanted and _snapshot_left <= 0.0:
		_log_snapshot()
	if _errors != null:
		for error: Dictionary in _errors.take_new():
			_log(error)


func _process(_delta: float) -> void:
	var frame := Time.get_ticks_usec()
	var real_delta := (frame - _frame_at) / 1000000.0
	_frame_at = frame
	if _link_port > 0:
		_tick_link(real_delta)
	if _state == State.RECORDING or _takes.any(func(take: Take) -> bool: return take.writing):
		_tick_log(real_delta)
	elif _state == State.IDLE and _errors != null:
		_watch_errors(false)
	if not active:
		return
	_update_chord(real_delta)
	_tick_left -= real_delta
	if _tick_left <= 0.0:
		_tick_left = TICK_SECONDS
		_tick()
	if _state != State.RECORDING and _notice_left > 0.0:
		_notice_left -= real_delta
		if _notice_left <= 0.0:
			_badge.visible = false
	if _center_notice_left > 0.0:
		_center_notice_left -= real_delta
		if _center_notice_left <= 0.0:
			_center_notice.visible = false
			_center_overlay.visible = false


func _update_chord(delta: float) -> void:
	if _chord_device == -1 or _chord_triggered:
		return
	if _chord_will_start != (_state == State.IDLE):
		_release_chord()
		return
	var buttons: Dictionary = _chord_buttons.get(_chord_device, {})
	if not _both_chord_buttons_down(buttons):
		_release_chord()
		return
	_chord_elapsed += delta
	if _chord_elapsed >= CHORD_HOLD_SECONDS:
		_chord_triggered = true
		_hold_overlay.visible = false
		_toggle()
		return
	if _chord_elapsed >= CHORD_PROMPT_DELAY:
		_hold_label.text = _text("Start recording") if _chord_will_start else _text("Stop recording")
		_hold_ring.progress = _chord_elapsed / CHORD_HOLD_SECONDS
		_hold_overlay.visible = true


func _begin_chord(device: int) -> void:
	_chord_device = device
	_chord_elapsed = 0.0
	_chord_triggered = false
	_chord_will_start = _state == State.IDLE
	_hold_overlay.visible = false
	_hold_ring.progress = 0.0


func _release_chord() -> void:
	_chord_device = -1
	_chord_elapsed = 0.0
	_chord_triggered = false
	_chord_will_start = false
	_hold_overlay.visible = false
	_hold_ring.progress = 0.0


func _both_chord_buttons_down(buttons: Dictionary) -> bool:
	var left_down := bool(buttons.get(JOY_BUTTON_LEFT_STICK, false))
	var right_down := bool(buttons.get(JOY_BUTTON_RIGHT_STICK, false))
	return left_down and right_down


func _any_chord_button_down(buttons: Dictionary) -> bool:
	var left_down := bool(buttons.get(JOY_BUTTON_LEFT_STICK, false))
	var right_down := bool(buttons.get(JOY_BUTTON_RIGHT_STICK, false))
	return left_down or right_down


func _toggle() -> void:
	match _state:
		State.IDLE:
			_start()
		State.STARTING, State.RECORDING:
			_stop()


func _start() -> void:
	if _helper().is_empty():
		_say(_text("Recorder not running"))
		return
	_id = "%s-%04x" % [Time.get_datetime_string_from_system(true).replace(":", "").replace("-", ""), randi() % 0x10000]
	var folder := FOLDER.path_join(_id)
	DirAccess.make_dir_recursive_absolute(folder)
	_events = FileAccess.open(folder.path_join("events.jsonl"), FileAccess.WRITE)
	_input_log = FileAccess.open(folder.path_join("input.csv"), FileAccess.WRITE)
	_pointer = FileAccess.open(folder.path_join("pointer.jsonl"), FileAccess.WRITE)
	if _events == null or _input_log == null or _pointer == null:
		_close_logs()
		_say(_text("Could not record"))
		_show_center(_text("Could not record"))
		return
	_input_log.store_line("t,device,control,state")
	_held.clear()
	_sticks.clear()
	_started = _now()
	_state = State.STARTING
	var size := get_window().size
	_write_json(folder.path_join("game.json"), {"id": _id, "started": _started, "build": _build,
		"width": size.x, "height": size.y, "device": OS.get_processor_name()})
	_ask()


func _stop() -> void:
	_show_center(_text("Recording ended"))
	_log_snapshot(true)
	_note_state()
	_close_logs()
	_state = State.SAVING
	_started = _now()
	_ask()
	_say(_text("Saving the recording…"))


func _tick() -> void:
	_ask()
	if _state == State.IDLE:
		return
	for log_file: FileAccess in [_events, _input_log, _pointer]:
		if log_file != null:
			log_file.flush()
	var helper := _helper()
	var its := str(helper.get("state", "")) if str(helper.get("id", "")) == _id else ""
	match _state:
		State.STARTING:
			if its == "recording":
				_state = State.RECORDING
				note("recording_started", {"build": _build})
				_log_everything()
			elif its == "error" or _now() - _started > START_SECONDS:
				_fail(str(helper.get("message", "")))
		State.RECORDING:
			if its != "recording":
				_fail(str(helper.get("message", "")), "Recording stopped by itself.\nWhat came before is saved."
					if its == "saved" or bool(helper.get("kept", false)) else "Recording stopped by itself.")
		State.SAVING:
			if its == "saved":
				_state = State.IDLE
				_say(_text("Recording saved"))
			elif its == "error" or _now() - _started > START_SECONDS * 3.0:
				_fail(str(helper.get("message", "")))
	if _state == State.STARTING or _state == State.RECORDING:
		var seconds := int(_now() - _started)
		@warning_ignore("integer_division")
		_badge.text = (_text("Recording") if _state == State.RECORDING else "…") + "  %d:%02d" % [seconds / 60, seconds % 60]
		_badge.visible = true


func _fail(why: String, shown := "Could not record") -> void:
	push_warning("Point and Talk: %s" % (why if not why.is_empty() else "the recorder stopped answering"))
	_close_logs()
	_state = State.IDLE
	_ask()
	_say(_text(shown))
	_show_center(_text(shown))


func _ask() -> void:
	_write_json(REQUEST, {"t": _now(), "id": _id,
		"record": _state == State.STARTING or _state == State.RECORDING})


## What the recorder last said, or {} when it is not running.
func _helper() -> Dictionary:
	var file := FileAccess.open(HELPER, FileAccess.READ)
	var said: Variant = JSON.parse_string(file.get_as_text()) if file != null else null
	# One failed read means nothing: the file may be being replaced.
	if said is Dictionary:
		_helper_said = said
	return _helper_said if _now() - float(_helper_said.get("t", 0.0)) < HELPER_FRESH_SECONDS else {}


func _note_state() -> void:
	var data := {"fps": Engine.get_frames_per_second()}
	if play_state.is_valid():
		data.merge(play_state.call())
	note("state", data)


func _observe(event: InputEvent) -> void:
	var pointing := _pointer != null and (event is InputEventMouse or event is InputEventScreenTouch
		or event is InputEventScreenDrag)
	# While recording, a finger (or the mouse a trackpad moves) shows what is being talked about and
	# does nothing in the game. The window hands the event on right after this signal.
	if pointing:
		get_window().gui_disable_input = true
		get_window().set_deferred("gui_disable_input", false)
		_point(event)
	elif event is InputEventJoypadButton:
		if event.button_index in CHORD:
			var buttons: Dictionary = _chord_buttons.get(event.device, {})
			buttons[event.button_index] = event.pressed
			_chord_buttons[event.device] = buttons
			if event.device == _chord_device:
				if _chord_triggered:
					if not _any_chord_button_down(buttons):
						_release_chord()
				elif not _both_chord_buttons_down(buttons):
					_release_chord()
			elif (
				event.pressed
				and _chord_device == -1
				and _state != State.SAVING
				and _both_chord_buttons_down(buttons)
			):
				_begin_chord(event.device)
		if PAD_NAMES.has(event.button_index):
			_log_input("gamepad%d" % event.device, PAD_NAMES[event.button_index], "down" if event.pressed else "up")
	elif _input_log == null:
		return
	elif event is InputEventJoypadMotion:
		_observe_axis(event)
	elif event is InputEventKey:
		if not event.echo:
			var key := OS.get_keycode_string(event.keycode)
			# Letters stay private, as in the PC recorder's "game" setting.
			if key.length() == 1 and not key.is_valid_int():
				key = "key"
			if key == "key" or key.is_valid_int() or key in KEY_NAMES:
				_log_input("keyboard", key, "down" if event.pressed else "up")


func _point(event: InputEvent) -> void:
	var touch := not event is InputEventMouse
	var buttons := 0
	if touch:
		if event is InputEventScreenTouch and event.pressed and _finger == -1:
			_finger = event.index
		if event.index != _finger:
			return
		if event is InputEventScreenTouch and not event.pressed:
			_finger = -1
		else:
			buttons = 1
	elif event.device == InputEvent.DEVICE_ID_EMULATION or _finger != -1:
		# The same touch, as a made-up mouse.
		return
	else:
		buttons = int(event.button_mask) & 7
	_marks.point(get_window().get_final_transform().affine_inverse() * event.position, buttons & 1 == 1)
	var now := _now()
	if buttons == _pointer_buttons and now - _pointer_at < POINTER_SECONDS:
		return
	_pointer_at = now
	_pointer_buttons = buttons
	_pointer.store_line(JSON.stringify({"t": now, "x": event.position.x, "y": event.position.y,
		"b": buttons, "type": "touch" if touch else "mouse"}))


func _observe_axis(event: InputEventJoypadMotion) -> void:
	var device := "gamepad%d" % event.device
	if event.axis == JOY_AXIS_TRIGGER_LEFT or event.axis == JOY_AXIS_TRIGGER_RIGHT:
		var trigger := "LeftTrigger" if event.axis == JOY_AXIS_TRIGGER_LEFT else "RightTrigger"
		_log_change(device, trigger, "down" if event.axis_value >= TRIGGER_DOWN else "up", "up")
		return
	var right := event.axis == JOY_AXIS_RIGHT_X or event.axis == JOY_AXIS_RIGHT_Y
	var stick := "RightStick" if right else "LeftStick"
	var at: Vector2 = _sticks.get(device + stick, Vector2.ZERO)
	if event.axis == JOY_AXIS_LEFT_X or event.axis == JOY_AXIS_RIGHT_X:
		at.x = event.axis_value
	else:
		at.y = event.axis_value
	_sticks[device + stick] = at
	var toward := "center"
	if at.length() > STICK_DEADZONE:
		toward = STICK_DIRECTIONS[posmod(roundi(atan2(-at.y, at.x) / (PI / 4.0)), 8)]
	_log_change(device, stick, "dir=" + toward, "dir=center")


func _log_change(device: String, control: String, value: String, rest: String) -> void:
	var key := device + " " + control
	if _held.get(key, rest) != value:
		_held[key] = value
		_log_input(device, control, value)


func _log_input(device: String, control: String, value: String) -> void:
	if _input_log != null:
		_input_log.store_line("%.3f,%s,%s,%s" % [_now(), device, control, value])


func _close_logs() -> void:
	# Closing flushes them.
	_events = null
	_input_log = null
	_pointer = null
	_pointer_buttons = 0
	_finger = -1
	_marks.lift()


# --- the link with Point and Talk on a PC -----------------------------------------------------

## `-- --talk-link=PORT`, else the project setting in a debug build someone plays: a headless
## check must not take the port from the game being recorded. 0 for no link.
func _wanted_link_port() -> int:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--talk-link="):
			return int(arg.trim_prefix("--talk-link="))
	if not OS.is_debug_build() or OS.has_feature("web") or DisplayServer.get_name() == "headless":
		return 0
	return int(ProjectSettings.get_setting(LINK_SETTING, 0))


func _tick_link(real_delta: float) -> void:
	if _link == null:
		_link_retry_left -= real_delta
		if _link_retry_left > 0.0:
			return
		_link_retry_left = LINK_RETRY_SECONDS
		var server := TCPServer.new()
		if server.listen(_link_port, "127.0.0.1") != OK:
			return
		_link = server
	while _link.is_connection_available():
		_take_count += 1
		var take := Take.new()
		take.peer = _link.take_connection()
		take.id = "game-%d-%d" % [OS.get_process_id(), _take_count]
		_takes.append(take)
	for take in _takes.duplicate():
		for line: String in take.read_lines():
			var said: Variant = JSON.parse_string(line)
			if said is Dictionary and said.get("schema", "") == LINK_SCHEMA:
				_hear(take, said)
		if take.peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			# The recorder went away: what was logged waits for `afkmode talk attach`.
			_hand_over(take)
			_takes.erase(take)
		elif take.file != null:
			take.flush_left -= real_delta
			if take.flush_left <= 0.0:
				take.flush_left = TICK_SECONDS
				take.file.flush()


func _hear(take: Take, said: Dictionary) -> void:
	match str(said.get("type", "")):
		"hello":
			take.session = str(said.get("session_id", ""))
			_tell(take, "join", {"participant": take.id, "session_id": take.session,
				"name": str(ProjectSettings.get_setting("application/config/name", "")),
				"build": {"version": str(ProjectSettings.get_setting("application/config/version", ""))}})
		"ping":
			_tell(take, "pong", {"n": int(said.get("n", 0)), "t_unix": _now()})
		"state":
			_follow(take, str(said.get("state", "")), int(said.get("seq", 0)), said.get("intervals", []))


func _follow(take: Take, state: String, ack: int, intervals: Variant) -> void:
	match state:
		"starting", "recording":
			if take.handed_over or take.writing:
				return
			if take.file == null and not _open_take(take):
				_tell(take, "status", {"ack_seq": ack, "state": "failed", "detail": "could not write the log"})
				return
			take.writing = true
			_log_everything()
			_tell(take, "status", {"ack_seq": ack, "state": "recording"})
		"paused":
			take.writing = false
			_tell(take, "status", {"ack_seq": ack, "state": "paused"})
		"stopping":
			_tell(take, "status", {"ack_seq": ack, "state": "finalizing"})
			if take.writing and intervals is Array and not (intervals as Array).is_empty():
				var last: Variant = intervals[-1]
				if last is Dictionary and last.get("end_unix") is float:
					# Capture has just ended, and later lines are dropped: the last state goes a
					# moment before its end.
					_log_snapshot(true, float(last["end_unix"]) - TICK_SECONDS)
			if take.file == null and not take.handed_over:
				_tell(take, "finalized", {"manifest": null, "error": "nothing was logged"})
			_hand_over(take)
		"discarded":
			take.close()
			take.handed_over = true
			if not take.folder.is_empty():
				_remove_take(take.folder)


func _tell(take: Take, kind: String, fields: Dictionary) -> void:
	var line := {"schema": LINK_SCHEMA, "type": kind}
	line.merge(fields)
	take.peer.put_data((JSON.stringify(line) + "\n").to_utf8_buffer())


## Opens a log in a folder of our own naming, with a manifest already beside it: after a crash
## `afkmode talk attach` can still take it in.
func _open_take(take: Take) -> bool:
	DirAccess.make_dir_recursive_absolute(LINK_FOLDER)
	var older := DirAccess.get_directories_at(LINK_FOLDER)
	older.sort()
	for i in older.size() - LINK_KEPT + 1:
		_remove_take(LINK_FOLDER.path_join(older[i]))
	take.folder = LINK_FOLDER.path_join("%d-%s" % [int(_now()), take.id])
	DirAccess.make_dir_recursive_absolute(take.folder)
	take.file = FileAccess.open(take.folder.path_join("events.jsonl"), FileAccess.WRITE)
	if take.file == null:
		return false
	_write_manifest(take, false)
	return true


func _write_manifest(take: Take, complete: bool) -> void:
	_write_json(take.folder.path_join("manifest.json"), {"schema": LINK_SCHEMA, "participant": take.id,
		"session_id": take.session, "context": ["events.jsonl"], "attachments": [], "complete": complete,
		"notes": [] if complete else ["the game or the recorder went away before the recording ended"]})


func _hand_over(take: Take) -> void:
	if take.handed_over or take.file == null:
		return
	take.handed_over = true
	take.close()
	var connected := take.peer.get_status() == StreamPeerTCP.STATUS_CONNECTED
	_write_manifest(take, connected)
	if connected:
		_tell(take, "finalized", {"error": null,
			"manifest": ProjectSettings.globalize_path(take.folder.path_join("manifest.json"))})


## Only the two files a take holds, then its folder, which goes only when empty.
func _remove_take(folder: String) -> void:
	for file_name: String in ["events.jsonl", "manifest.json"]:
		if FileAccess.file_exists(folder.path_join(file_name)):
			DirAccess.remove_absolute(folder.path_join(file_name))
	DirAccess.remove_absolute(folder)


func _build_overlay() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 120
	add_child(layer)
	_marks = Marks.new()
	layer.add_child(_marks)
	_badge = Label.new()
	_badge.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT, Control.PRESET_MODE_MINSIZE, 20)
	_badge.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_badge.add_theme_font_size_override("font_size", BADGE_SIZE)
	_badge.add_theme_color_override("font_color", Color.WHITE)
	_badge.add_theme_color_override("font_outline_color", Color(0.55, 0.1, 0.08))
	_badge.add_theme_constant_override("outline_size", 10)
	_badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_badge.visible = false
	layer.add_child(_badge)
	_hold_overlay = CenterContainer.new()
	_hold_overlay.set_anchors_and_offsets_preset(Control.PRESET_TOP_WIDE)
	_hold_overlay.offset_top = 24
	_hold_overlay.offset_bottom = 224
	_hold_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hold_overlay.visible = false
	layer.add_child(_hold_overlay)
	var hold_panel := PanelContainer.new()
	hold_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hold_panel.add_theme_stylebox_override("panel", _overlay_style())
	_hold_overlay.add_child(hold_panel)
	var hold_stack := VBoxContainer.new()
	hold_stack.alignment = BoxContainer.ALIGNMENT_CENTER
	hold_stack.add_theme_constant_override("separation", 8)
	hold_stack.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hold_panel.add_child(hold_stack)
	_hold_ring = HoldRing.new()
	_hold_ring.custom_minimum_size = Vector2(88, 88)
	_hold_ring.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hold_stack.add_child(_hold_ring)
	_hold_label = _overlay_label(HOLD_FONT_SIZE)
	hold_stack.add_child(_hold_label)
	_center_overlay = CenterContainer.new()
	_center_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_center_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_center_overlay.visible = false
	layer.add_child(_center_overlay)
	var notice_panel := PanelContainer.new()
	notice_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	notice_panel.add_theme_stylebox_override("panel", _overlay_style())
	_center_overlay.add_child(notice_panel)
	_center_notice = _overlay_label(CENTER_FONT_SIZE)
	_center_notice.custom_minimum_size = Vector2(480, 72)
	_center_notice.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	notice_panel.add_child(_center_notice)


func _text(english: String) -> String:
	return str(translate.call(english)) if translate.is_valid() else tr(english)


func _say(text: String) -> void:
	_badge.text = text
	_badge.visible = true
	_notice_left = NOTICE_SECONDS


func _show_center(message: String) -> void:
	_center_notice.text = message
	_center_notice.visible = true
	_center_overlay.visible = true
	_center_notice_left = CENTER_NOTICE_SECONDS
	_hold_overlay.visible = false


func _overlay_label(font_size: int) -> Label:
	var label := Label.new()
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	label.add_theme_font_size_override("font_size", font_size)
	label.add_theme_color_override("font_color", Color.WHITE)
	label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 1.0))
	label.add_theme_constant_override("outline_size", 8)
	return label


func _overlay_style() -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.02, 0.035, 0.055, 0.92)
	style.border_color = Color(0.72, 0.84, 0.93, 0.95)
	style.set_border_width_all(2)
	style.set_corner_radius_all(14)
	style.set_content_margin_all(20)
	return style


## Replaces the file in one step, so the other side never reads half of it.
func _write_json(path: String, data: Dictionary) -> void:
	var file := FileAccess.open(path + ".new", FileAccess.WRITE)
	if file == null:
		return
	file.store_string(JSON.stringify(data))
	file.close()
	DirAccess.rename_absolute(path + ".new", path)


func _now() -> float:
	return Time.get_unix_time_from_system()


## One recording on the PC, as its recorder told it over one connection.
class Take extends RefCounted:
	var peer: StreamPeerTCP
	var id := ""
	var session := ""
	var folder := ""
	var file: FileAccess
	var writing := false
	var handed_over := false
	var flush_left := 0.0
	var _unread := PackedByteArray()

	func read_lines() -> PackedStringArray:
		var lines := PackedStringArray()
		peer.poll()
		var waiting := peer.get_available_bytes() if peer.get_status() == StreamPeerTCP.STATUS_CONNECTED else 0
		if waiting > 0:
			_unread.append_array(peer.get_data(waiting)[1])
		var end := _unread.find(10)
		while end >= 0:
			lines.append(_unread.slice(0, end).get_string_from_utf8())
			_unread = _unread.slice(end + 1)
			end = _unread.find(10)
		if _unread.size() > LINK_MAX_LINE:
			_unread.clear()
		return lines

	func close() -> void:
		writing = false
		file = null


## The engine's errors and warnings, from any thread. A repeated one is told again at its 10th,
## 100th... time.
class ErrorLog extends Logger:
	const MAX_WAITING := 50
	const MAX_FRAMES := 12
	var _lock := Mutex.new()
	var _new: Array[Dictionary] = []
	var _seen := {}

	func _log_error(function: String, file: String, line: int, code: String, rationale: String,
			_editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
		var message := rationale if not rationale.is_empty() else code
		var stack: Array[String] = []
		for trace in script_backtraces:
			if trace != null:
				for i in mini(trace.get_frame_count(), MAX_FRAMES):
					stack.append("%s:%d %s" % [trace.get_frame_file(i), trace.get_frame_line(i), trace.get_frame_function(i)])
		var at := stack[0] if not stack.is_empty() else "%s:%d %s" % [file, line, function]
		_lock.lock()
		var count := int(_seen.get(message + at, 0)) + 1
		_seen[message + at] = count
		if _new.size() < MAX_WAITING and count in [1, 10, 100, 1000, 10000]:
			var warning := error_type == ERROR_TYPE_WARNING
			_new.append({"t": Time.get_unix_time_from_system(), "event": "warning" if warning else "error",
				"label": message, "at": at, "stack": stack, "count": count, "notable": not warning})
		_lock.unlock()

	func take_new() -> Array[Dictionary]:
		_lock.lock()
		var found := _new
		_new = []
		_lock.unlock()
		return found


class HoldRing extends Control:
	var progress := 0.0:
		set(value):
			progress = clampf(value, 0.0, 1.0)
			queue_redraw()

	func _draw() -> void:
		var center := size / 2.0
		var radius := minf(size.x, size.y) * 0.34
		const WIDTH := 9.0
		draw_arc(center, radius, 0.0, TAU, 64, Color(0.0, 0.0, 0.0, 0.95), WIDTH + 5.0, true)
		draw_arc(center, radius, 0.0, TAU, 64, Color(0.35, 0.43, 0.50), WIDTH, true)
		if progress > 0.0:
			draw_arc(center, radius, -PI / 2.0, -PI / 2.0 + TAU * progress, 64,
				Color(0.25, 0.87, 0.98), WIDTH, true)


## What the finger drew: a ring for a tap, a line for a stroke, gone a moment after it lifts. It is
## drawn in the game, so it is in the video.
class Marks extends Node2D:
	const HOLD_SECONDS := 2.0
	const FADE_SECONDS := 0.5
	## In the game's own pixels.
	const RING := 34.0
	const WIDTH := 6.0
	const STEP := 3.0
	## A finger that stays within this is a tap.
	const TAP := 14.0
	const INK := Color(0.93, 0.13, 0.1)

	var _strokes: Array[PackedVector2Array] = []
	## Seconds each stroke has left; the one being drawn waits.
	var _left: Array[float] = []
	var _down := false

	func point(at: Vector2, down: bool) -> void:
		if down and not _down:
			_strokes.append(PackedVector2Array([at]))
			_left.append(HOLD_SECONDS + FADE_SECONDS)
		elif down and at.distance_to(_strokes[-1][-1]) >= STEP:
			_strokes[-1].append(at)
		_down = down
		queue_redraw()

	func lift() -> void:
		_down = false

	func _process(delta: float) -> void:
		if _strokes.is_empty():
			return
		for i in range(_strokes.size() - 1, -1, -1):
			if _down and i == _strokes.size() - 1:
				continue
			_left[i] -= delta
			if _left[i] <= 0.0:
				_strokes.remove_at(i)
				_left.remove_at(i)
		queue_redraw()

	func _draw() -> void:
		for i in _strokes.size():
			var points := _strokes[i]
			var fade := clampf(_left[i] / FADE_SECONDS, 0.0, 1.0)
			var box := Rect2(points[0], Vector2.ZERO)
			for p in points:
				box = box.expand(p)
			for pass_width: float in [WIDTH + 5.0, WIDTH]:
				var ink := Color(INK if pass_width == WIDTH else Color.WHITE, fade)
				if maxf(box.size.x, box.size.y) < TAP:
					draw_arc(box.get_center(), RING, 0.0, TAU, 48, ink, pass_width, true)
				else:
					draw_polyline(points, ink, pass_width, true)
