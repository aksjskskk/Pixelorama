extends Node

## Virtual Mouse (Trackpad-style cursor) Autoload for Android in Pixelorama.
## - Hooks root.window_input BEFORE embedded subwindows so Main Menu & FileDialog never freeze.
## - Instant 2-Finger Pan + Pinch Zoom activation with configurable Cam speed slider.
## - Motion-triggered grace window before locking 2-Finger Drag so pausing with 2 fingers
##   before panning/zooming never misfires into drawing.

const CURSOR_SVG_PATH := "res://assets/graphics/virtual_cursor.svg"
const CURSOR_PNG_PATH := "res://assets/graphics/virtual_cursor.png"
const FALLBACK_CURSOR_TEXTURE_PATH := "res://assets/graphics/cursor.png"
const CONFIG_PATH := "user://virtual_mouse.cfg"

const TAP_THRESHOLD_MS: int = 250
const DOUBLE_TAP_THRESHOLD_MS: int = 380
const TAP_MOVE_THRESHOLD_PX: float = 20.0
const DOUBLE_TAP_SLOP_PX: float = 40.0

# Gesture disambiguation tuning (viewport coordinates)
const DRAG_LOCK_DELAY_MS: int = 75
const BOTH_FINGERS_MOVE_THRESHOLD_PX: float = 2.5
const PINCH_START_DELTA_PX: float = 6.0
const PINCH_MIN_EACH_FINGER_PX: float = 1.5
const DRAG_FINGER_MOVE_THRESHOLD_PX: float = 12.0
const ANCHOR_STILL_THRESHOLD_PX: float = 6.0

const SCROLL_PIXELS_PER_STEP: float = 36.0
const MIN_PINCH_FINGER_DIST_PX: float = 14.0
const MIN_ZOOM_RATIO_DEADZONE: float = 0.002

## Set to true if you only want the virtual cursor visible/active on Android devices.
const ANDROID_ONLY := false

## Multiplier applied to finger drag delta when moving the virtual cursor.
var sensitivity: float = 1.5
## Multiplier applied to 2-finger camera pan and pinch-zoom speed.
var cam_speed: float = 1.6
## Optional offset from the cursor texture's top-left corner to its active tip.
var cursor_hotspot: Vector2 = Vector2.ZERO
## Current virtual cursor position in root viewport coordinates.
var virtual_cursor_pos: Vector2 = Vector2.ZERO

var _canvas_layer: CanvasLayer
var _cursor_rect: TextureRect
var _toggle_btn: Button
var _cursor_texture: Texture2D
var _active: bool = true

# Cached main canvas camera reference (Camera2D or custom CanvasCamera node)
var _cached_camera: Node

# Embedded subwindow hooks: { Window: { "layer", "cursor", "proxy" } }
var _window_hooks: Dictionary = {}

# Active finger tracking (stored in root viewport coordinates)
var _primary_finger_id: int = -1
var _secondary_finger_id: int = -1

var _primary_press_pos: Vector2 = Vector2.ZERO
var _primary_last_pos: Vector2 = Vector2.ZERO
var _primary_two_finger_origin: Vector2 = Vector2.ZERO
var _primary_press_time_ms: int = 0
var _primary_moved: bool = false

var _secondary_press_pos: Vector2 = Vector2.ZERO
var _secondary_last_pos: Vector2 = Vector2.ZERO
var _secondary_two_finger_origin: Vector2 = Vector2.ZERO
var _secondary_press_time_ms: int = 0
var _secondary_moved: bool = false

# Gesture state
var _is_dragging: bool = false
var _drag_finger_id: int = -1
var _is_pan_zoom: bool = false
var _pan_zoom_mode: String = "" # "camera", "gesture", or "ui_scroll"
var _is_middle_pressed: bool = false
var _had_secondary_touch: bool = false
var _pressed_button_mask: int = 0
var _two_finger_first_move_time_ms: int = 0

# Two-finger pan & pinch state (flushed smoothly once per frame in _process)
var _two_finger_start_dist: float = 0.0
var _last_two_finger_dist: float = 0.0
var _last_midpoint: Vector2 = Vector2.ZERO
var _pan_zoom_dirty: bool = false
var _ui_scroll_accum: Vector2 = Vector2.ZERO

# Double-tap state
var _last_tap_time_ms: int = 0
var _last_tap_pos: Vector2 = Vector2.ZERO


class _SubWindowTouchBlocker extends Node:
	var target_window: Window

	func _input(event: InputEvent) -> void:
		if not is_instance_valid(target_window) or not target_window.visible:
			return
		if event is InputEventScreenTouch or event is InputEventScreenDrag:
			target_window.set_input_as_handled()


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_active = (OS.get_name() == "Android") if ANDROID_ONLY else true
	if not _active:
		set_process(false)
		set_process_input(false)
		return

	_load_settings()
	_cursor_texture = _load_cursor_texture()
	_setup_ui()

	var tree := get_tree()
	var root := tree.root if tree else null
	if root:
		virtual_cursor_pos = root.get_visible_rect().size * 0.5
		root.size_changed.connect(_on_viewport_size_changed)
		# Capture ALL hardware touch events BEFORE embedded PopupMenu / FileDialog subwindows.
		root.window_input.connect(_on_root_window_input)
		tree.node_added.connect(_on_tree_node_added)
		_scan_existing_windows(root)

	_update_cursor_visual()


func _process(_delta: float) -> void:
	if not _active:
		return
	if _primary_finger_id != -1 and _secondary_finger_id != -1:
		if not _is_dragging and not _is_pan_zoom:
			_evaluate_two_finger_gesture()
		if _is_pan_zoom and _pan_zoom_dirty:
			_pan_zoom_dirty = false
			_flush_pan_zoom()


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT or what == NOTIFICATION_WM_WINDOW_FOCUS_OUT:
		_reset_all_touch_state()


func _on_root_window_input(event: InputEvent) -> void:
	if not _active:
		return
	if not (event is InputEventScreenTouch or event is InputEventScreenDrag):
		return

	var root := get_tree().root
	if root:
		root.set_input_as_handled()

	if event is InputEventScreenTouch:
		var touch_event := event as InputEventScreenTouch
		if touch_event.canceled:
			_reset_all_touch_state()
			return
		var pos := _screen_to_root_viewport(touch_event.position)
		if touch_event.pressed:
			_handle_touch_press(touch_event.index, pos)
		else:
			_handle_touch_release(touch_event.index, pos)
	elif event is InputEventScreenDrag:
		var drag_event := event as InputEventScreenDrag
		var pos := _screen_to_root_viewport(drag_event.position)
		_handle_touch_drag(drag_event.index, pos)


func _input(event: InputEvent) -> void:
	if not _active:
		return
	if event is InputEventScreenTouch or event is InputEventScreenDrag:
		var viewport := get_viewport()
		if viewport:
			viewport.set_input_as_handled()


func _screen_to_root_viewport(screen_pos: Vector2) -> Vector2:
	var root := get_tree().root
	if not root:
		return screen_pos
	return root.get_screen_transform().affine_inverse() * screen_pos


func _to_screen_pos(viewport_pos: Vector2) -> Vector2:
	var root := get_tree().root
	if not root:
		return viewport_pos
	return root.get_screen_transform() * viewport_pos


func _to_screen_delta(viewport_delta: Vector2) -> Vector2:
	var root := get_tree().root
	if not root:
		return viewport_delta
	return root.get_screen_transform().basis_xform(viewport_delta)


func _scan_existing_windows(node: Node) -> void:
	if node is Window and node != get_tree().root:
		_attach_to_window.call_deferred(node as Window)
	for child: Node in node.get_children(true):
		_scan_existing_windows(child)


func _on_tree_node_added(node: Node) -> void:
	if node is Window and node != get_tree().root:
		_attach_to_window.call_deferred(node as Window)


func _attach_to_window(win: Window) -> void:
	if not is_instance_valid(win) or not win.is_inside_tree():
		return
	if win == get_tree().root or win.has_meta("_vm_attached"):
		return
	win.set_meta("_vm_attached", true)

	var proxy := _SubWindowTouchBlocker.new()
	proxy.name = "VirtualMouseTouchBlocker"
	proxy.process_mode = Node.PROCESS_MODE_ALWAYS
	proxy.target_window = win
	win.add_child(proxy, false, Node.INTERNAL_MODE_BACK)

	var layer := CanvasLayer.new()
	layer.name = "VirtualMouseMirrorLayer"
	layer.layer = 128
	layer.visible = win.visible and win.is_embedded()
	win.add_child(layer, false, Node.INTERNAL_MODE_BACK)

	var mirror_cursor := TextureRect.new()
	mirror_cursor.name = "VirtualCursorMirror"
	mirror_cursor.mouse_filter = Control.MOUSE_FILTER_IGNORE
	mirror_cursor.expand_mode = TextureRect.EXPAND_KEEP_SIZE
	mirror_cursor.stretch_mode = TextureRect.STRETCH_KEEP
	mirror_cursor.texture = _cursor_texture
	mirror_cursor.z_index = 100
	mirror_cursor.visible = true
	layer.add_child(mirror_cursor)

	_window_hooks[win] = {
		"layer": layer,
		"cursor": mirror_cursor,
		"proxy": proxy,
	}

	win.visibility_changed.connect(_on_subwindow_visibility_changed.bind(win))
	win.tree_exited.connect(_on_subwindow_tree_exited.bind(win))

	if win.visible and win.is_embedded():
		_update_mirror_cursor(win)


func _on_subwindow_visibility_changed(win: Window) -> void:
	if not is_instance_valid(win) or not _window_hooks.has(win):
		return
	var entry: Dictionary = _window_hooks[win]
	var layer := entry["layer"] as CanvasLayer
	var show_mirror := win.visible and win.is_embedded()
	if is_instance_valid(layer):
		layer.visible = show_mirror
	if show_mirror:
		_update_mirror_cursor(win)


func _on_subwindow_tree_exited(win: Window) -> void:
	_window_hooks.erase(win)


func _has_blocking_popup() -> bool:
	for win_key: Variant in _window_hooks.keys():
		if not is_instance_valid(win_key):
			continue
		var win := win_key as Window
		if not win.visible or not win.is_embedded():
			continue
		if win is PopupMenu or win is AcceptDialog or win is FileDialog:
			return true
	return false


func _setup_ui() -> void:
	_canvas_layer = CanvasLayer.new()
	_canvas_layer.name = "VirtualMouseCanvasLayer"
	_canvas_layer.layer = 128
	_canvas_layer.visible = true
	add_child(_canvas_layer)

	_setup_sensitivity_ui()

	_cursor_rect = TextureRect.new()
	_cursor_rect.name = "VirtualCursor"
	_cursor_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_cursor_rect.expand_mode = TextureRect.EXPAND_KEEP_SIZE
	_cursor_rect.stretch_mode = TextureRect.STRETCH_KEEP
	_cursor_rect.texture = _cursor_texture
	_cursor_rect.z_index = 100
	_cursor_rect.visible = true
	_canvas_layer.add_child(_cursor_rect)


func _setup_sensitivity_ui() -> void:
	# Compact top-bar placement in the empty gap between "Current Frame" (left) and "Alt".
	var container := VBoxContainer.new()
	container.name = "SensitivityContainer"
	container.layout_direction = Control.LAYOUT_DIRECTION_LTR
	container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	container.anchor_left = 0.145
	container.anchor_right = 0.145
	container.anchor_top = 0.0
	container.anchor_bottom = 0.0
	container.offset_left = 0.0
	container.offset_right = 64.0
	container.offset_top = 2.0
	container.offset_bottom = 26.0
	_canvas_layer.add_child(container)

	_toggle_btn = Button.new()
	_toggle_btn.text = _format_sensitivity_label()
	_toggle_btn.focus_mode = Control.FOCUS_NONE
	_toggle_btn.custom_minimum_size = Vector2(56.0, 22.0)
	_toggle_btn.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	_toggle_btn.add_theme_font_size_override(&"font_size", 11)
	container.add_child(_toggle_btn)

	var panel := PanelContainer.new()
	panel.visible = false
	panel.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	container.add_child(panel)

	var sliders_box := VBoxContainer.new()
	sliders_box.add_theme_constant_override(&"separation", 4)
	panel.add_child(sliders_box)

	var mouse_label := Label.new()
	mouse_label.text = "Mouse: " + str(snappedf(sensitivity, 0.1))
	mouse_label.add_theme_font_size_override(&"font_size", 11)
	sliders_box.add_child(mouse_label)

	var mouse_slider := HSlider.new()
	mouse_slider.min_value = 0.5
	mouse_slider.max_value = 4.0
	mouse_slider.step = 0.1
	mouse_slider.value = sensitivity
	mouse_slider.focus_mode = Control.FOCUS_NONE
	mouse_slider.custom_minimum_size = Vector2(132.0, 22.0)
	sliders_box.add_child(mouse_slider)

	var cam_label := Label.new()
	cam_label.text = "Cam: " + str(snappedf(cam_speed, 0.1))
	cam_label.add_theme_font_size_override(&"font_size", 11)
	sliders_box.add_child(cam_label)

	var cam_slider := HSlider.new()
	cam_slider.min_value = 0.8
	cam_slider.max_value = 3.0
	cam_slider.step = 0.1
	cam_slider.value = cam_speed
	cam_slider.focus_mode = Control.FOCUS_NONE
	cam_slider.custom_minimum_size = Vector2(132.0, 22.0)
	sliders_box.add_child(cam_slider)

	_toggle_btn.pressed.connect(func() -> void:
		panel.visible = not panel.visible
	)
	mouse_slider.value_changed.connect(func(new_val: float) -> void:
		sensitivity = new_val
		mouse_label.text = "Mouse: " + str(snappedf(sensitivity, 0.1))
		_set_status_badge("")
		_save_settings()
	)
	cam_slider.value_changed.connect(func(new_val: float) -> void:
		cam_speed = new_val
		cam_label.text = "Cam: " + str(snappedf(cam_speed, 0.1))
		_save_settings()
	)


func _format_sensitivity_label() -> String:
	return "M:" + str(snappedf(sensitivity, 0.1))


func _set_status_badge(status: String) -> void:
	if not is_instance_valid(_toggle_btn):
		return
	if status.is_empty():
		_toggle_btn.text = _format_sensitivity_label()
	else:
		_toggle_btn.text = status


func _load_settings() -> void:
	var config := ConfigFile.new()
	if config.load(CONFIG_PATH) == OK:
		var saved_val: float = float(config.get_value("virtual_mouse", "sensitivity", 1.5))
		sensitivity = clampf(saved_val, 0.5, 4.0)
		var saved_cam: float = float(config.get_value("virtual_mouse", "cam_speed", 1.6))
		cam_speed = clampf(saved_cam, 0.8, 3.0)


func _save_settings() -> void:
	var config := ConfigFile.new()
	config.set_value("virtual_mouse", "sensitivity", sensitivity)
	config.set_value("virtual_mouse", "cam_speed", cam_speed)
	config.save(CONFIG_PATH)


func _load_cursor_texture() -> Texture2D:
	for path: String in [CURSOR_SVG_PATH, CURSOR_PNG_PATH, FALLBACK_CURSOR_TEXTURE_PATH]:
		if ResourceLoader.exists(path):
			var loaded := load(path)
			if loaded is Texture2D:
				return loaded
	return _create_default_cursor_texture()


func _create_default_cursor_texture() -> ImageTexture:
	var img := Image.create_empty(16, 16, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	for y in range(14):
		for x in range(y + 1):
			if x < 10 and (y < 10 or x < 4):
				var is_border := (x == 0 or x == y or y == 13 or (y == 9 and x >= 4))
				img.set_pixel(x, y, Color.BLACK if is_border else Color.WHITE)
	return ImageTexture.create_from_image(img)


func _on_viewport_size_changed() -> void:
	virtual_cursor_pos = _clamp_to_viewport(virtual_cursor_pos)
	_update_cursor_visual()


func _clamp_to_viewport(pos: Vector2) -> Vector2:
	var root := get_tree().root
	if not root:
		return pos
	var rect_size := root.get_visible_rect().size
	if rect_size.x <= 0.0 or rect_size.y <= 0.0:
		return pos
	return Vector2(
		clampf(pos.x, 0.0, rect_size.x - 1.0),
		clampf(pos.y, 0.0, rect_size.y - 1.0)
	)


func _update_cursor_visual() -> void:
	if _cursor_rect:
		_cursor_rect.position = virtual_cursor_pos - cursor_hotspot
		_cursor_rect.visible = true

	var stale_windows: Array = []
	for win_key: Variant in _window_hooks.keys():
		if not is_instance_valid(win_key):
			stale_windows.append(win_key)
			continue
		var win := win_key as Window
		if win.visible and win.is_embedded():
			_update_mirror_cursor(win)
	for stale: Variant in stale_windows:
		_window_hooks.erase(stale)


func _update_mirror_cursor(win: Window) -> void:
	if not _window_hooks.has(win):
		return
	var entry: Dictionary = _window_hooks[win]
	var mirror_cursor := entry["cursor"] as TextureRect
	var layer := entry["layer"] as CanvasLayer
	if not is_instance_valid(mirror_cursor) or not is_instance_valid(layer):
		return
	layer.visible = true
	var screen_pos := _to_screen_pos(virtual_cursor_pos)
	var local_pos := win.get_screen_transform().affine_inverse() * screen_pos
	mirror_cursor.position = local_pos - cursor_hotspot


func _handle_touch_press(finger_id: int, pos: Vector2) -> void:
	var now_ms := Time.get_ticks_msec()
	if _primary_finger_id == -1:
		_primary_finger_id = finger_id
		_primary_press_pos = pos
		_primary_last_pos = pos
		_primary_two_finger_origin = pos
		_primary_press_time_ms = now_ms
		_primary_moved = false
		_had_secondary_touch = false
		_is_pan_zoom = false
		_pan_zoom_dirty = false
		_ui_scroll_accum = Vector2.ZERO
		_two_finger_first_move_time_ms = 0
	elif _secondary_finger_id == -1 and finger_id != _primary_finger_id:
		_secondary_finger_id = finger_id
		_secondary_press_pos = pos
		_secondary_last_pos = pos
		_secondary_two_finger_origin = pos
		_secondary_press_time_ms = now_ms
		_secondary_moved = false
		_had_secondary_touch = true
		_is_pan_zoom = false
		_pan_zoom_dirty = false
		_ui_scroll_accum = Vector2.ZERO
		_two_finger_first_move_time_ms = 0

		_primary_two_finger_origin = _primary_last_pos
		_two_finger_start_dist = _primary_last_pos.distance_to(_secondary_last_pos)
		_last_two_finger_dist = _two_finger_start_dist
		_last_midpoint = (_primary_last_pos + _secondary_last_pos) * 0.5


func _handle_touch_drag(finger_id: int, pos: Vector2) -> void:
	if finger_id == _primary_finger_id:
		var finger_delta := pos - _primary_last_pos
		_primary_last_pos = pos

		if (
			not _primary_moved
			and pos.distance_to(_primary_press_pos) > TAP_MOVE_THRESHOLD_PX
		):
			_primary_moved = true

		# Single-finger pointer movement only.
		if _secondary_finger_id == -1:
			if finger_delta != Vector2.ZERO:
				_move_cursor(finger_delta * sensitivity)
			return

		if _is_dragging:
			if finger_id == _drag_finger_id and finger_delta != Vector2.ZERO:
				_move_cursor(finger_delta * sensitivity)
		elif _is_pan_zoom:
			_pan_zoom_dirty = true
		else:
			_evaluate_two_finger_gesture()

	elif finger_id == _secondary_finger_id:
		var finger_delta := pos - _secondary_last_pos
		_secondary_last_pos = pos

		if (
			not _secondary_moved
			and pos.distance_to(_secondary_press_pos) > TAP_MOVE_THRESHOLD_PX
		):
			_secondary_moved = true

		if _is_dragging:
			if finger_id == _drag_finger_id and finger_delta != Vector2.ZERO:
				_move_cursor(finger_delta * sensitivity)
		elif _is_pan_zoom:
			_pan_zoom_dirty = true
		else:
			_evaluate_two_finger_gesture()


func _evaluate_two_finger_gesture() -> void:
	var d1 := _primary_last_pos.distance_to(_primary_two_finger_origin)
	var d2 := _secondary_last_pos.distance_to(_secondary_two_finger_origin)
	var curr_dist := _primary_last_pos.distance_to(_secondary_last_pos)
	var dist_change := absf(curr_dist - _two_finger_start_dist)

	# 1. Both fingers moving (even slightly) or clear pinch -> INSTANT Pan + Pinch Zoom (0ms delay).
	var both_moving := (
		d1 > BOTH_FINGERS_MOVE_THRESHOLD_PX
		and d2 > BOTH_FINGERS_MOVE_THRESHOLD_PX
	)
	var clear_pinch := (
		dist_change > PINCH_START_DELTA_PX
		and d1 > PINCH_MIN_EACH_FINGER_PX
		and d2 > PINCH_MIN_EACH_FINGER_PX
	)
	if both_moving or clear_pinch:
		_start_pan_zoom()
		return

	# 2. Start the short grace timer only once a finger actually begins moving,
	#    so pausing with 2 fingers on screen never falsely triggers Drag on the first move event.
	if d1 > BOTH_FINGERS_MOVE_THRESHOLD_PX or d2 > BOTH_FINGERS_MOVE_THRESHOLD_PX:
		if _two_finger_first_move_time_ms == 0:
			_two_finger_first_move_time_ms = Time.get_ticks_msec()

	if _two_finger_first_move_time_ms == 0:
		return
	if (Time.get_ticks_msec() - _two_finger_first_move_time_ms) < DRAG_LOCK_DELAY_MS:
		return

	# 3. One finger held firmly still + the other moving -> Left-Click Drag / Drawing.
	if d1 > DRAG_FINGER_MOVE_THRESHOLD_PX and d2 <= ANCHOR_STILL_THRESHOLD_PX:
		_start_drag(_primary_finger_id)
		return
	if d2 > DRAG_FINGER_MOVE_THRESHOLD_PX and d1 <= ANCHOR_STILL_THRESHOLD_PX:
		_start_drag(_secondary_finger_id)
		return


func _start_drag(active_drag_finger_id: int) -> void:
	_is_dragging = true
	_drag_finger_id = active_drag_finger_id
	_set_status_badge("Drg")
	_send_mouse_button(MOUSE_BUTTON_LEFT, true, false)


func _end_drag() -> void:
	if _is_dragging:
		_is_dragging = false
		_drag_finger_id = -1
		_send_mouse_button(MOUSE_BUTTON_LEFT, false, false)
		_set_status_badge("")


func _start_pan_zoom() -> void:
	_is_pan_zoom = true
	# Start from the exact touch origin and flush immediately so zero initial movement is lost.
	_last_midpoint = (_primary_two_finger_origin + _secondary_two_finger_origin) * 0.5
	_last_two_finger_dist = _two_finger_start_dist
	_pan_zoom_dirty = false
	_ui_scroll_accum = Vector2.ZERO

	if _has_blocking_popup():
		_pan_zoom_mode = "ui_scroll"
		_set_status_badge("Scr")
		_flush_pan_zoom()
		return

	var info := _get_canvas_camera_info()
	if not info.is_empty():
		var rect: Rect2 = info["rect"]
		if rect.has_point(_last_midpoint) or rect.has_point(virtual_cursor_pos):
			_pan_zoom_mode = "camera"
			_set_status_badge("Cam")
		else:
			_pan_zoom_mode = "ui_scroll"
			_set_status_badge("Scr")
		_flush_pan_zoom()
		return

	_pan_zoom_mode = "gesture"
	_set_status_badge("P/Z")
	_start_middle_pan_at(_last_midpoint)
	_flush_pan_zoom()


func _end_pan_zoom() -> void:
	if _is_pan_zoom:
		var used_gesture_mode := (_pan_zoom_mode == "gesture")
		_stop_middle_pan_at(_last_midpoint)
		_is_pan_zoom = false
		_pan_zoom_mode = ""
		_pan_zoom_dirty = false
		_ui_scroll_accum = Vector2.ZERO
		if used_gesture_mode:
			_send_mouse_motion_at(virtual_cursor_pos, Vector2.ZERO)
		_set_status_badge("")


func _start_middle_pan_at(target_vp_pos: Vector2) -> void:
	if not _is_middle_pressed:
		_is_middle_pressed = true
		_send_mouse_button_at(target_vp_pos, MOUSE_BUTTON_MIDDLE, true, false)


func _stop_middle_pan_at(target_vp_pos: Vector2) -> void:
	if _is_middle_pressed:
		_is_middle_pressed = false
		_send_mouse_button_at(target_vp_pos, MOUSE_BUTTON_MIDDLE, false, false)


func _is_valid_canvas_camera(node: Node) -> bool:
	if not is_instance_valid(node) or not node.is_inside_tree():
		return false
	if node is Camera2D:
		return (node as Camera2D).enabled
	var z: Variant = node.get("zoom")
	var o: Variant = node.get("offset")
	return z is Vector2 and o is Vector2


func _get_viewport_display_rect(vp: Viewport) -> Rect2:
	if vp is SubViewport:
		var p: Node = vp.get_parent()
		while p != null:
			if p is Control:
				var ctrl := p as Control
				if ctrl.is_visible_in_tree():
					return ctrl.get_global_rect()
				return Rect2()
			p = p.get_parent()
	return Rect2(Vector2.ZERO, vp.get_visible_rect().size)


func _get_canvas_camera_info() -> Dictionary:
	var global_node := get_node_or_null("/root/Global")
	var cam: Node = null

	if global_node:
		for prop_name: String in ["camera", "canvas_camera", "main_camera"]:
			var cam_var: Variant = global_node.get(prop_name)
			if cam_var is Node and _is_valid_canvas_camera(cam_var as Node):
				cam = cam_var as Node
				break

	if cam == null and is_instance_valid(_cached_camera) and _is_valid_canvas_camera(_cached_camera):
		cam = _cached_camera

	if cam == null:
		var root := get_tree().root
		if root:
			cam = _find_best_canvas_camera(root)
			_cached_camera = cam

	if cam == null:
		return {}

	var cam_vp := cam.get_viewport()
	if not cam_vp:
		return {}

	var container_rect := _get_viewport_display_rect(cam_vp)
	if container_rect.size.x <= 0.0 or container_rect.size.y <= 0.0:
		container_rect = Rect2(Vector2.ZERO, cam_vp.get_visible_rect().size)

	return {
		"global": global_node,
		"camera": cam,
		"viewport": cam_vp,
		"rect": container_rect,
	}


func _find_best_canvas_camera(root_node: Node) -> Node:
	var best_cam: Node = null
	var best_score: float = -1.0
	var stack: Array[Node] = [root_node]

	while not stack.is_empty():
		var current: Node = stack.pop_back()
		var is_cam := false
		if current is Camera2D and (current as Camera2D).enabled:
			is_cam = true
		elif current.get_script() != null:
			var script_res := current.get_script() as Resource
			if (
				script_res
				and script_res.resource_path.to_lower().contains("camera")
				and _is_valid_canvas_camera(current)
			):
				is_cam = true

		if is_cam:
			var vp := current.get_viewport()
			if vp:
				var r := _get_viewport_display_rect(vp)
				var area := r.size.x * r.size.y
				if area > 0.0:
					var score := area + (100000000.0 if vp is SubViewport else 0.0)
					if score > best_score:
						best_score = score
						best_cam = current

		for child: Node in current.get_children(true):
			stack.append(child)

	return best_cam


func _flush_pan_zoom() -> void:
	var curr_midpoint := (_primary_last_pos + _secondary_last_pos) * 0.5
	var curr_dist := _primary_last_pos.distance_to(_secondary_last_pos)
	var prev_midpoint := _last_midpoint
	var prev_dist := _last_two_finger_dist
	_last_midpoint = curr_midpoint
	_last_two_finger_dist = curr_dist

	if _pan_zoom_mode == "ui_scroll":
		_ui_scroll_accum += (curr_midpoint - prev_midpoint)
		_emit_ui_scroll_events()
		return

	if _pan_zoom_mode == "gesture":
		var pan_delta := (curr_midpoint - prev_midpoint) * cam_speed
		if pan_delta.length_squared() > 0.01:
			_start_middle_pan_at(curr_midpoint)
			_send_mouse_motion_at(curr_midpoint, pan_delta)

		if prev_dist > MIN_PINCH_FINGER_DIST_PX and curr_dist > MIN_PINCH_FINGER_DIST_PX:
			var zoom_exp := 1.0 + (cam_speed - 1.0) * 0.8
			var ratio := clampf(pow(curr_dist / prev_dist, zoom_exp), 0.70, 1.45)
			if absf(ratio - 1.0) > MIN_ZOOM_RATIO_DEADZONE:
				_send_magnify_gesture_at(curr_midpoint, ratio)
		return

	# Mode "camera": Direct focal-point-locked simultaneous Pan + Pinch-to-Zoom with cam_speed boost.
	var info := _get_canvas_camera_info()
	if info.is_empty():
		return

	var global_node: Node = info["global"]
	var cam: Node = info["camera"]
	var cam_vp: Viewport = info["viewport"]
	var rect: Rect2 = info["rect"]

	var vp_size := cam_vp.get_visible_rect().size
	if rect.size.x <= 0.0 or rect.size.y <= 0.0 or vp_size.x <= 0.0 or vp_size.y <= 0.0:
		return

	var scale_to_vp := Vector2(vp_size.x / rect.size.x, vp_size.y / rect.size.y)
	var is_drag_center := true
	if cam is Camera2D:
		is_drag_center = (cam as Camera2D).anchor_mode == Camera2D.ANCHOR_MODE_DRAG_CENTER
	var center_offset := vp_size * 0.5 if is_drag_center else Vector2.ZERO

	var p_old := (prev_midpoint - rect.position) * scale_to_vp - center_offset
	var p_new := (curr_midpoint - rect.position) * scale_to_vp - center_offset

	var old_zoom_var: Variant = cam.get("zoom")
	var old_offset_var: Variant = cam.get("offset")
	if not (old_zoom_var is Vector2) or not (old_offset_var is Vector2):
		return
	var old_zoom := old_zoom_var as Vector2
	var old_offset := old_offset_var as Vector2
	if old_zoom.x <= 0.0 or old_zoom.y <= 0.0:
		return

	var ratio := 1.0
	if prev_dist > MIN_PINCH_FINGER_DIST_PX and curr_dist > MIN_PINCH_FINGER_DIST_PX:
		var zoom_exp := 1.0 + (cam_speed - 1.0) * 0.8
		ratio = clampf(pow(curr_dist / prev_dist, zoom_exp), 0.65, 1.55)

	var min_zoom := 0.05
	var max_zoom := 500.0
	var z_out: Variant = cam.get("zoom_out_max")
	if z_out is Vector2 and z_out.x > 0.0:
		min_zoom = z_out.x
	elif (z_out is float or z_out is int) and float(z_out) > 0.0:
		min_zoom = float(z_out)
	var z_in: Variant = cam.get("zoom_in_max")
	if z_in is Vector2 and z_in.x > min_zoom:
		max_zoom = z_in.x
	elif (z_in is float or z_in is int) and float(z_in) > min_zoom:
		max_zoom = float(z_in)

	var new_zoom_scalar := clampf(old_zoom.x * ratio, min_zoom, max_zoom)
	var new_zoom := Vector2(new_zoom_scalar, new_zoom_scalar)

	var rot := 0.0
	if cam is Node2D:
		rot = (cam as Node2D).rotation

	# Separate amplified pan from focal-point-locked zoom so zooming stays anchored to the midpoint.
	var pan_offset := -((p_new - p_old).rotated(rot) / old_zoom) * cam_speed
	var zoom_offset := (p_new.rotated(rot) / old_zoom) - (p_new.rotated(rot) / new_zoom)
	var new_offset := old_offset + pan_offset + zoom_offset

	cam.set("zoom", new_zoom)
	cam.set("offset", new_offset)

	_emit_signal_smart(cam, &"zoom_changed", new_zoom)
	_emit_signal_smart(cam, &"offset_changed", new_offset)
	if cam.has_method(&"update_transparent_checker"):
		cam.call(&"update_transparent_checker")

	if global_node:
		var h_ruler_var: Variant = global_node.get("horizontal_ruler")
		if h_ruler_var is CanvasItem and is_instance_valid(h_ruler_var):
			(h_ruler_var as CanvasItem).queue_redraw()
		var v_ruler_var: Variant = global_node.get("vertical_ruler")
		if v_ruler_var is CanvasItem and is_instance_valid(v_ruler_var):
			(v_ruler_var as CanvasItem).queue_redraw()


func _emit_signal_smart(obj: Object, sig_name: StringName, vec_arg: Vector2) -> void:
	if not obj.has_signal(sig_name):
		return
	for sig_info: Dictionary in obj.get_signal_list():
		if sig_info["name"] == sig_name:
			var args: Array = sig_info["args"]
			if args.is_empty():
				obj.emit_signal(sig_name)
			elif args.size() == 1:
				var first_arg: Dictionary = args[0]
				if int(first_arg.get("type", TYPE_NIL)) == TYPE_VECTOR2:
					obj.emit_signal(sig_name, vec_arg)
			return


func _emit_ui_scroll_events() -> void:
	while _ui_scroll_accum.y >= SCROLL_PIXELS_PER_STEP:
		_send_wheel_step(MOUSE_BUTTON_WHEEL_UP)
		_ui_scroll_accum.y -= SCROLL_PIXELS_PER_STEP
	while _ui_scroll_accum.y <= -SCROLL_PIXELS_PER_STEP:
		_send_wheel_step(MOUSE_BUTTON_WHEEL_DOWN)
		_ui_scroll_accum.y += SCROLL_PIXELS_PER_STEP
	while _ui_scroll_accum.x >= SCROLL_PIXELS_PER_STEP:
		_send_wheel_step(MOUSE_BUTTON_WHEEL_LEFT)
		_ui_scroll_accum.x -= SCROLL_PIXELS_PER_STEP
	while _ui_scroll_accum.x <= -SCROLL_PIXELS_PER_STEP:
		_send_wheel_step(MOUSE_BUTTON_WHEEL_RIGHT)
		_ui_scroll_accum.x += SCROLL_PIXELS_PER_STEP


func _handle_touch_release(finger_id: int, pos: Vector2) -> void:
	var now_ms := Time.get_ticks_msec()

	if finger_id == _primary_finger_id:
		if _is_dragging:
			_end_drag()
		elif _is_pan_zoom:
			_end_pan_zoom()
		elif not _had_secondary_touch and _secondary_finger_id == -1:
			var elapsed_ms := now_ms - _primary_press_time_ms
			var total_dist := pos.distance_to(_primary_press_pos)
			if (
				not _primary_moved
				and elapsed_ms < TAP_THRESHOLD_MS
				and total_dist < TAP_MOVE_THRESHOLD_PX
			):
				_perform_left_tap(now_ms, pos)

		if _secondary_finger_id != -1:
			_primary_finger_id = _secondary_finger_id
			_primary_press_pos = _secondary_press_pos
			_primary_last_pos = _secondary_last_pos
			_primary_two_finger_origin = _secondary_last_pos
			_primary_press_time_ms = _secondary_press_time_ms
			_primary_moved = true
			_had_secondary_touch = true
			_secondary_finger_id = -1
		else:
			_primary_finger_id = -1
			_primary_moved = false
			_had_secondary_touch = false
		_two_finger_first_move_time_ms = 0

	elif finger_id == _secondary_finger_id:
		if _is_dragging:
			_end_drag()
		elif _is_pan_zoom:
			_end_pan_zoom()
		else:
			var sec_elapsed_ms := now_ms - _secondary_press_time_ms
			var sec_dist := pos.distance_to(_secondary_press_pos)
			if (
				not _secondary_moved
				and sec_elapsed_ms < TAP_THRESHOLD_MS
				and sec_dist < TAP_MOVE_THRESHOLD_PX
			):
				_send_mouse_button(MOUSE_BUTTON_RIGHT, true, false)
				_send_mouse_button(MOUSE_BUTTON_RIGHT, false, false)

		_secondary_finger_id = -1
		_secondary_moved = false
		_primary_moved = true
		_two_finger_first_move_time_ms = 0


func _perform_left_tap(now_ms: int, tap_pos: Vector2) -> void:
	var is_double_click := (
		_last_tap_time_ms > 0
		and (now_ms - _last_tap_time_ms) < DOUBLE_TAP_THRESHOLD_MS
		and tap_pos.distance_to(_last_tap_pos) < DOUBLE_TAP_SLOP_PX
	)
	_send_mouse_button(MOUSE_BUTTON_LEFT, true, is_double_click)
	_send_mouse_button(MOUSE_BUTTON_LEFT, false, false)

	if is_double_click:
		_last_tap_time_ms = 0
	else:
		_last_tap_time_ms = now_ms
		_last_tap_pos = tap_pos


func _reset_all_touch_state() -> void:
	_end_drag()
	_end_pan_zoom()
	_primary_finger_id = -1
	_secondary_finger_id = -1
	_primary_moved = false
	_secondary_moved = false
	_had_secondary_touch = false
	_two_finger_first_move_time_ms = 0


func _move_cursor(scaled_delta: Vector2) -> void:
	var prev_pos := virtual_cursor_pos
	virtual_cursor_pos = _clamp_to_viewport(virtual_cursor_pos + scaled_delta)
	var applied_delta := virtual_cursor_pos - prev_pos
	_update_cursor_visual()
	_send_mouse_motion(applied_delta)


func _send_mouse_motion(relative_delta: Vector2) -> void:
	_send_mouse_motion_at(virtual_cursor_pos, relative_delta)


func _send_mouse_motion_at(target_vp_pos: Vector2, relative_delta: Vector2) -> void:
	var screen_pos := _to_screen_pos(target_vp_pos)
	var motion_event := InputEventMouseMotion.new()
	motion_event.position = screen_pos
	motion_event.global_position = screen_pos
	motion_event.relative = _to_screen_delta(relative_delta)
	motion_event.button_mask = _pressed_button_mask
	Input.parse_input_event(motion_event)


func _send_mouse_button(
	button_index: MouseButton, pressed: bool, double_click: bool = false
) -> void:
	_send_mouse_button_at(virtual_cursor_pos, button_index, pressed, double_click)


func _send_mouse_button_at(
	target_vp_pos: Vector2, button_index: MouseButton, pressed: bool, double_click: bool = false
) -> void:
	var mask_bit := _button_to_mask(button_index)
	if pressed:
		_pressed_button_mask |= mask_bit
	else:
		_pressed_button_mask &= ~mask_bit

	var screen_pos := _to_screen_pos(target_vp_pos)
	var button_event := InputEventMouseButton.new()
	button_event.button_index = button_index
	button_event.pressed = pressed
	button_event.double_click = double_click
	button_event.position = screen_pos
	button_event.global_position = screen_pos
	button_event.button_mask = _pressed_button_mask
	Input.parse_input_event(button_event)


func _send_magnify_gesture_at(target_vp_pos: Vector2, factor: float) -> void:
	var screen_pos := _to_screen_pos(target_vp_pos)
	var mag_event := InputEventMagnifyGesture.new()
	mag_event.factor = factor
	mag_event.position = screen_pos
	mag_event.global_position = screen_pos
	Input.parse_input_event(mag_event)


func _send_wheel_step(button_index: MouseButton) -> void:
	var screen_pos := _to_screen_pos(virtual_cursor_pos)
	var press_event := InputEventMouseButton.new()
	press_event.button_index = button_index
	press_event.pressed = true
	press_event.factor = 1.0
	press_event.position = screen_pos
	press_event.global_position = screen_pos
	press_event.button_mask = 0
	Input.parse_input_event(press_event)

	var release_event := InputEventMouseButton.new()
	release_event.button_index = button_index
	release_event.pressed = false
	release_event.factor = 1.0
	release_event.position = screen_pos
	release_event.global_position = screen_pos
	release_event.button_mask = 0
	Input.parse_input_event(release_event)


func _button_to_mask(button_index: MouseButton) -> int:
	match button_index:
		MOUSE_BUTTON_LEFT:
			return MOUSE_BUTTON_MASK_LEFT
		MOUSE_BUTTON_RIGHT:
			return MOUSE_BUTTON_MASK_RIGHT
		MOUSE_BUTTON_MIDDLE:
			return MOUSE_BUTTON_MASK_MIDDLE
		_:
			return 0
