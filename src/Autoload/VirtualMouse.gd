extends Node

## Virtual Mouse (Trackpad-style cursor) Autoload for Android in Pixelorama.
## - Intercepts raw touch on root.window_input BEFORE embedded subwindows (PopupMenu/FileDialog)
##   so floating menus never freeze.
## - Smooth simultaneous Two-Finger Pan + Pinch-to-Zoom directly on Pixelorama's Camera2D.
## - True Two-Finger Drag (hold either finger still + move the other finger) with no 1-finger tap-drag.

const CURSOR_SVG_PATH := "res://assets/graphics/virtual_cursor.svg"
const CURSOR_PNG_PATH := "res://assets/graphics/virtual_cursor.png"
const FALLBACK_CURSOR_TEXTURE_PATH := "res://assets/graphics/cursor.png"
const CONFIG_PATH := "user://virtual_mouse.cfg"

const TAP_THRESHOLD_MS: int = 250
const DOUBLE_TAP_THRESHOLD_MS: int = 380
const TAP_MOVE_THRESHOLD_PX: float = 20.0
const DOUBLE_TAP_SLOP_PX: float = 40.0

const BOTH_FINGERS_MOVE_THRESHOLD_PX: float = 8.0
const DRAG_FINGER_MOVE_THRESHOLD_PX: float = 18.0
const SCROLL_PIXELS_PER_STEP: float = 36.0
const MIN_PINCH_FINGER_DIST_PX: float = 16.0

## Set to true if you only want the virtual cursor visible/active on Android devices.
const ANDROID_ONLY := false

## Multiplier applied to finger drag delta when moving the virtual cursor.
var sensitivity: float = 1.5
## Optional offset from the cursor texture's top-left corner to its active tip.
var cursor_hotspot: Vector2 = Vector2.ZERO
## Current virtual cursor position in root viewport coordinates.
var virtual_cursor_pos: Vector2 = Vector2.ZERO

var _canvas_layer: CanvasLayer
var _cursor_rect: TextureRect
var _cursor_texture: Texture2D
var _active: bool = true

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
var _pan_zoom_on_canvas: bool = false
var _had_secondary_touch: bool = false
var _pressed_button_mask: int = 0

# Two-finger pan & pinch state (flushed smoothly once per frame in _process)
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
	if _is_pan_zoom and _pan_zoom_dirty and _primary_finger_id != -1 and _secondary_finger_id != -1:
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
	# Consume raw touch events so they never leak to canvas/UI; processing already happened
	# exactly once inside _on_root_window_input.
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
	for child in node.get_children(true):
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


func _has_visible_embedded_window() -> bool:
	for win_key in _window_hooks.keys():
		if is_instance_valid(win_key):
			var win := win_key as Window
			if win.visible and win.is_embedded():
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
	var container := VBoxContainer.new()
	container.name = "SensitivityContainer"
	container.layout_direction = Control.LAYOUT_DIRECTION_LTR
	container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	container.anchor_left = 1.0
	container.anchor_right = 1.0
	container.anchor_top = 0.0
	container.anchor_bottom = 0.0
	container.offset_left = -140.0
	container.offset_right = -12.0
	container.offset_top = 40.0
	container.offset_bottom = 110.0
	_canvas_layer.add_child(container)

	var toggle_btn := Button.new()
	toggle_btn.text = "Mouse: " + str(snappedf(sensitivity, 0.1))
	toggle_btn.focus_mode = Control.FOCUS_NONE
	container.add_child(toggle_btn)

	var panel := PanelContainer.new()
	panel.visible = false
	container.add_child(panel)

	var slider := HSlider.new()
	slider.min_value = 0.5
	slider.max_value = 4.0
	slider.step = 0.1
	slider.value = sensitivity
	slider.focus_mode = Control.FOCUS_NONE
	slider.custom_minimum_size = Vector2(120.0, 26.0)
	panel.add_child(slider)

	toggle_btn.pressed.connect(func() -> void:
		panel.visible = not panel.visible
	)
	slider.value_changed.connect(func(new_val: float) -> void:
		sensitivity = new_val
		toggle_btn.text = "Mouse: " + str(snappedf(sensitivity, 0.1))
		_save_settings()
	)


func _load_settings() -> void:
	var config := ConfigFile.new()
	if config.load(CONFIG_PATH) == OK:
		var saved_val: float = float(config.get_value("virtual_mouse", "sensitivity", 1.5))
		sensitivity = clampf(saved_val, 0.5, 4.0)


func _save_settings() -> void:
	var config := ConfigFile.new()
	config.set_value("virtual_mouse", "sensitivity", sensitivity)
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
	for win_key in _window_hooks.keys():
		if not is_instance_valid(win_key):
			stale_windows.append(win_key)
			continue
		var win := win_key as Window
		if win.visible and win.is_embedded():
			_update_mirror_cursor(win)
	for stale in stale_windows:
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

		_primary_two_finger_origin = _primary_last_pos
		_last_two_finger_dist = _primary_last_pos.distance_to(_secondary_last_pos)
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

		# Single-finger cursor movement only (no 1-finger tap-drag).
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

	# 1. Both fingers moving -> Simultaneous Pan + Pinch-to-Zoom (or UI Scroll if outside canvas).
	if d1 > BOTH_FINGERS_MOVE_THRESHOLD_PX and d2 > BOTH_FINGERS_MOVE_THRESHOLD_PX:
		_is_pan_zoom = true
		_last_midpoint = (_primary_last_pos + _secondary_last_pos) * 0.5
		_last_two_finger_dist = _primary_last_pos.distance_to(_secondary_last_pos)
		_pan_zoom_dirty = false
		_ui_scroll_accum = Vector2.ZERO
		_pan_zoom_on_canvas = _can_pan_zoom_canvas(_last_midpoint)
		return

	# 2. One finger held still + the other moves -> Left-Click Drag / Continuous Drawing.
	# Works regardless of whether the first or second finger is the anchor!
	if d1 > DRAG_FINGER_MOVE_THRESHOLD_PX and d2 <= BOTH_FINGERS_MOVE_THRESHOLD_PX:
		_start_drag(_primary_finger_id)
		return
	if d2 > DRAG_FINGER_MOVE_THRESHOLD_PX and d1 <= BOTH_FINGERS_MOVE_THRESHOLD_PX:
		_start_drag(_secondary_finger_id)
		return


func _start_drag(active_drag_finger_id: int) -> void:
	_is_dragging = true
	_drag_finger_id = active_drag_finger_id
	_send_mouse_button(MOUSE_BUTTON_LEFT, true, false)


func _end_drag() -> void:
	if _is_dragging:
		_is_dragging = false
		_drag_finger_id = -1
		_send_mouse_button(MOUSE_BUTTON_LEFT, false, false)


func _get_canvas_camera_info() -> Dictionary:
	var global_node := get_node_or_null("/root/Global")
	if not global_node:
		return {}
	var cam_var: Variant = global_node.get("camera")
	if not (cam_var is Camera2D):
		return {}
	var cam := cam_var as Camera2D
	if not is_instance_valid(cam) or not cam.is_inside_tree():
		return {}
	var cam_vp := cam.get_viewport()
	if not cam_vp:
		return {}
	var container_rect := Rect2(Vector2.ZERO, cam_vp.get_visible_rect().size)
	if cam_vp is SubViewport:
		var parent_ctrl := cam_vp.get_parent() as Control
		if parent_ctrl and parent_ctrl.is_visible_in_tree():
			container_rect = parent_ctrl.get_global_rect()
	return {
		"global": global_node,
		"camera": cam,
		"viewport": cam_vp,
		"rect": container_rect,
	}


func _can_pan_zoom_canvas(midpoint: Vector2) -> bool:
	if _has_visible_embedded_window():
		return false
	var info := _get_canvas_camera_info()
	if info.is_empty():
		return false
	var rect: Rect2 = info["rect"]
	return rect.has_point(midpoint) or rect.has_point(virtual_cursor_pos)


func _flush_pan_zoom() -> void:
	var curr_midpoint := (_primary_last_pos + _secondary_last_pos) * 0.5
	var curr_dist := _primary_last_pos.distance_to(_secondary_last_pos)
	var prev_midpoint := _last_midpoint
	var prev_dist := _last_two_finger_dist
	_last_midpoint = curr_midpoint
	_last_two_finger_dist = curr_dist

	if not _pan_zoom_on_canvas:
		_ui_scroll_accum += (curr_midpoint - prev_midpoint)
		_emit_ui_scroll_events()
		return

	var info := _get_canvas_camera_info()
	if info.is_empty():
		return

	var global_node: Node = info["global"]
	var cam: Camera2D = info["camera"]
	var cam_vp: Viewport = info["viewport"]
	var rect: Rect2 = info["rect"]

	var vp_size := cam_vp.get_visible_rect().size
	if rect.size.x <= 0.0 or rect.size.y <= 0.0 or vp_size.x <= 0.0 or vp_size.y <= 0.0:
		return

	var scale_to_vp := Vector2(vp_size.x / rect.size.x, vp_size.y / rect.size.y)
	var center_offset := (
		vp_size * 0.5
		if cam.anchor_mode == Camera2D.ANCHOR_MODE_DRAG_CENTER
		else Vector2.ZERO
	)
	var p_old := (prev_midpoint - rect.position) * scale_to_vp - center_offset
	var p_new := (curr_midpoint - rect.position) * scale_to_vp - center_offset

	var old_zoom := cam.zoom
	if old_zoom.x <= 0.0 or old_zoom.y <= 0.0:
		return

	var ratio := 1.0
	if prev_dist > MIN_PINCH_FINGER_DIST_PX and curr_dist > MIN_PINCH_FINGER_DIST_PX:
		ratio = clampf(curr_dist / prev_dist, 0.75, 1.33)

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

	# Focal-point locked simultaneous Pan + Zoom (zero drift, zero stutter).
	var rot := cam.rotation
	var new_offset := cam.offset + (p_old.rotated(rot) / old_zoom) - (p_new.rotated(rot) / new_zoom)

	cam.zoom = new_zoom
	cam.offset = new_offset

	_emit_signal_if_zero_args(cam, &"zoom_changed")
	_emit_signal_if_zero_args(cam, &"offset_changed")
	if cam.has_method(&"update_transparent_checker"):
		cam.call(&"update_transparent_checker")

	var h_ruler_var: Variant = global_node.get("horizontal_ruler")
	if h_ruler_var is CanvasItem and is_instance_valid(h_ruler_var):
		(h_ruler_var as CanvasItem).queue_redraw()
	var v_ruler_var: Variant = global_node.get("vertical_ruler")
	if v_ruler_var is CanvasItem and is_instance_valid(v_ruler_var):
		(v_ruler_var as CanvasItem).queue_redraw()


func _emit_signal_if_zero_args(obj: Object, sig_name: StringName) -> void:
	if not obj.has_signal(sig_name):
		return
	for sig_info: Dictionary in obj.get_signal_list():
		if sig_info["name"] == sig_name:
			if (sig_info["args"] as Array).is_empty():
				obj.emit_signal(sig_name)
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
			_is_pan_zoom = false
			_pan_zoom_dirty = false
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

	elif finger_id == _secondary_finger_id:
		if _is_dragging:
			_end_drag()
		elif _is_pan_zoom:
			_is_pan_zoom = false
			_pan_zoom_dirty = false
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
	_is_pan_zoom = false
	_pan_zoom_dirty = false
	_ui_scroll_accum = Vector2.ZERO
	_primary_finger_id = -1
	_secondary_finger_id = -1
	_primary_moved = false
	_secondary_moved = false
	_had_secondary_touch = false


func _move_cursor(scaled_delta: Vector2) -> void:
	var prev_pos := virtual_cursor_pos
	virtual_cursor_pos = _clamp_to_viewport(virtual_cursor_pos + scaled_delta)
	var applied_delta := virtual_cursor_pos - prev_pos
	_update_cursor_visual()
	_send_mouse_motion(applied_delta)


func _send_mouse_motion(relative_delta: Vector2) -> void:
	var screen_pos := _to_screen_pos(virtual_cursor_pos)
	var motion_event := InputEventMouseMotion.new()
	motion_event.position = screen_pos
	motion_event.global_position = screen_pos
	motion_event.relative = _to_screen_delta(relative_delta)
	motion_event.button_mask = _pressed_button_mask
	Input.parse_input_event(motion_event)


func _send_mouse_button(
	button_index: MouseButton, pressed: bool, double_click: bool = false
) -> void:
	var mask_bit := _button_to_mask(button_index)
	if pressed:
		_pressed_button_mask |= mask_bit
	else:
		_pressed_button_mask &= ~mask_bit

	var screen_pos := _to_screen_pos(virtual_cursor_pos)
	var button_event := InputEventMouseButton.new()
	button_event.button_index = button_index
	button_event.pressed = pressed
	button_event.double_click = double_click
	button_event.position = screen_pos
	button_event.global_position = screen_pos
	button_event.button_mask = _pressed_button_mask
	Input.parse_input_event(button_event)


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
