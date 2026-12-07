extends Node

## Virtual Mouse (Trackpad-style cursor) Autoload for Android in Pixelorama.
## - Hooks embedded subwindows (PopupMenu, FileDialog, AcceptDialog) so floating menus
##   never freeze and always show the virtual cursor on top.
## - Flushes simultaneous Pan (Middle Mouse) + continuous Pinch Zoom (MagnifyGesture)
##   once per frame to eliminate stutter and initial offset jumps.

const CURSOR_SVG_PATH := "res://assets/graphics/virtual_cursor.svg"
const CURSOR_PNG_PATH := "res://assets/graphics/virtual_cursor.png"
const FALLBACK_CURSOR_TEXTURE_PATH := "res://assets/graphics/cursor.png"
const CONFIG_PATH := "user://virtual_mouse.cfg"

const TAP_THRESHOLD_MS: int = 250
const DOUBLE_TAP_THRESHOLD_MS: int = 380
const TAP_MOVE_THRESHOLD_PX: float = 20.0
const TAP_DRAG_MOVE_THRESHOLD_PX: float = 10.0
const DOUBLE_TAP_SLOP_PX: float = 40.0

const PAN_START_THRESHOLD_PX: float = 6.0
const PINCH_START_THRESHOLD_PX: float = 10.0
const SECONDARY_STILL_THRESHOLD_PX: float = 10.0
const MIN_PINCH_FINGER_DIST_PX: float = 20.0
const MIN_ZOOM_RATIO_DEADZONE: float = 0.005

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

# Embedded subwindow proxies and mirror cursors: { Window: { "layer", "cursor", "proxy" } }
var _window_hooks: Dictionary = {}
var _last_handled_event_id: int = -1

# Active finger tracking (stored in unified root viewport coordinates)
var _primary_finger_id: int = -1
var _secondary_finger_id: int = -1

var _primary_press_pos: Vector2 = Vector2.ZERO
var _primary_last_pos: Vector2 = Vector2.ZERO
var _primary_drag_origin: Vector2 = Vector2.ZERO
var _primary_press_time_ms: int = 0
var _primary_moved: bool = false

var _secondary_press_pos: Vector2 = Vector2.ZERO
var _secondary_last_pos: Vector2 = Vector2.ZERO
var _secondary_press_time_ms: int = 0
var _secondary_moved: bool = false

# Gesture state
var _is_dragging: bool = false
var _is_pan_zoom: bool = false
var _is_middle_pressed: bool = false
var _had_secondary_touch: bool = false
var _pressed_button_mask: int = 0

# Two-finger pan & pinch tracking (flushed once per frame in _process)
var _two_finger_start_dist: float = 0.0
var _last_two_finger_dist: float = 0.0
var _last_midpoint: Vector2 = Vector2.ZERO
var _pan_zoom_dirty: bool = false

# Double-tap & 1-finger tap-drag state
var _last_tap_time_ms: int = 0
var _last_tap_pos: Vector2 = Vector2.ZERO
var _pending_tap_drag: bool = false


class _SubWindowTouchProxy extends Node:
	var owner_vm: Node
	var target_window: Window

	func _input(event: InputEvent) -> void:
		if not is_instance_valid(owner_vm) or not is_instance_valid(target_window):
			return
		if not target_window.visible or not target_window.is_embedded():
			return
		if not (event is InputEventScreenTouch or event is InputEventScreenDrag):
			return
		target_window.set_input_as_handled()
		owner_vm.call("_handle_viewport_touch_event", event, target_window)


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

	var viewport := get_viewport()
	if viewport:
		virtual_cursor_pos = viewport.get_visible_rect().size * 0.5
		viewport.size_changed.connect(_on_viewport_size_changed)

	var tree := get_tree()
	if tree:
		tree.node_added.connect(_on_tree_node_added)
		_scan_existing_windows(tree.root)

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


func _input(event: InputEvent) -> void:
	if not _active:
		return
	if not (event is InputEventScreenTouch or event is InputEventScreenDrag):
		return

	var viewport := get_viewport()
	if viewport:
		viewport.set_input_as_handled()
	_handle_viewport_touch_event(event, viewport)


func _handle_viewport_touch_event(event: InputEvent, source_viewport: Viewport) -> void:
	var event_id := event.get_instance_id()
	if event_id == _last_handled_event_id:
		return
	_last_handled_event_id = event_id

	if event is InputEventScreenTouch:
		var touch_event := event as InputEventScreenTouch
		if touch_event.canceled:
			_reset_all_touch_state()
			return
		var pos := _normalize_to_root_viewport(touch_event.position, source_viewport)
		if touch_event.pressed:
			_handle_touch_press(touch_event.index, pos)
		else:
			_handle_touch_release(touch_event.index, pos)
	elif event is InputEventScreenDrag:
		var drag_event := event as InputEventScreenDrag
		var pos := _normalize_to_root_viewport(drag_event.position, source_viewport)
		_handle_touch_drag(drag_event.index, pos)


func _normalize_to_root_viewport(local_pos: Vector2, source_viewport: Viewport) -> Vector2:
	var root_vp := get_viewport()
	if source_viewport == null or root_vp == null or source_viewport == root_vp:
		return local_pos
	var screen_pos := source_viewport.get_screen_transform() * local_pos
	return root_vp.get_screen_transform().affine_inverse() * screen_pos


func _scan_existing_windows(node: Node) -> void:
	if node is Window and node != get_tree().root:
		_attach_to_window.call_deferred(node as Window)
	for child in node.get_children():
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

	var proxy := _SubWindowTouchProxy.new()
	proxy.name = "VirtualMouseTouchProxy"
	proxy.process_mode = Node.PROCESS_MODE_ALWAYS
	proxy.owner_vm = self
	proxy.target_window = win
	win.add_child(proxy)

	var layer := CanvasLayer.new()
	layer.name = "VirtualMouseMirrorLayer"
	layer.layer = 128
	layer.visible = win.visible and win.is_embedded()
	win.add_child(layer)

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
	var proxy := entry["proxy"] as Node
	var show_mirror := win.visible and win.is_embedded()
	if is_instance_valid(layer):
		layer.visible = show_mirror
	if show_mirror:
		if is_instance_valid(proxy) and proxy.get_parent() == win:
			win.move_child.call_deferred(proxy, -1)
		_update_mirror_cursor(win)


func _on_subwindow_tree_exited(win: Window) -> void:
	_window_hooks.erase(win)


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
	var viewport := get_viewport()
	if not viewport:
		return pos
	var rect_size := viewport.get_visible_rect().size
	if rect_size.x <= 0.0 or rect_size.y <= 0.0:
		return pos
	return Vector2(
		clampf(pos.x, 0.0, rect_size.x - 1.0),
		clampf(pos.y, 0.0, rect_size.y - 1.0)
	)


func _to_screen_pos(viewport_pos: Vector2) -> Vector2:
	var viewport := get_viewport()
	if not viewport:
		return viewport_pos
	return viewport.get_screen_transform() * viewport_pos


func _to_screen_delta(viewport_delta: Vector2) -> Vector2:
	var viewport := get_viewport()
	if not viewport:
		return viewport_delta
	return viewport.get_screen_transform().basis_xform(viewport_delta)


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
		_primary_drag_origin = pos
		_primary_press_time_ms = now_ms
		_primary_moved = false
		_had_secondary_touch = false
		_is_pan_zoom = false
		_pan_zoom_dirty = false

		# Check if this touch immediately follows a quick tap (enables 1-finger Tap-and-Drag).
		_pending_tap_drag = (
			_last_tap_time_ms > 0
			and (now_ms - _last_tap_time_ms) < DOUBLE_TAP_THRESHOLD_MS
			and pos.distance_to(_last_tap_pos) < DOUBLE_TAP_SLOP_PX
		)
	elif _secondary_finger_id == -1 and finger_id != _primary_finger_id:
		_pending_tap_drag = false
		_secondary_finger_id = finger_id
		_secondary_press_pos = pos
		_secondary_last_pos = pos
		_secondary_press_time_ms = now_ms
		_secondary_moved = false
		_had_secondary_touch = true
		_is_pan_zoom = false
		_pan_zoom_dirty = false

		_primary_drag_origin = _primary_last_pos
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

		# Single-finger movement or 1-finger Tap-and-Drag
		if _secondary_finger_id == -1:
			if (
				_pending_tap_drag
				and not _is_dragging
				and pos.distance_to(_primary_press_pos) > TAP_DRAG_MOVE_THRESHOLD_PX
			):
				_pending_tap_drag = false
				_last_tap_time_ms = 0
				_is_dragging = true
				_send_mouse_button(MOUSE_BUTTON_LEFT, true, false)

			if finger_delta != Vector2.ZERO:
				_move_cursor(finger_delta * sensitivity)
			return

		# Two-finger active modes
		if _is_dragging:
			if finger_delta != Vector2.ZERO:
				_move_cursor(finger_delta * sensitivity)
		elif _is_pan_zoom:
			_pan_zoom_dirty = true
		else:
			_evaluate_two_finger_gesture(true, finger_delta)

	elif finger_id == _secondary_finger_id:
		_secondary_last_pos = pos

		if (
			not _secondary_moved
			and pos.distance_to(_secondary_press_pos) > TAP_MOVE_THRESHOLD_PX
		):
			_secondary_moved = true

		if _is_dragging:
			return
		elif _is_pan_zoom:
			_pan_zoom_dirty = true
		else:
			_evaluate_two_finger_gesture(false, Vector2.ZERO)


func _evaluate_two_finger_gesture(is_primary: bool, current_delta: Vector2) -> void:
	var primary_delta := _primary_last_pos - _primary_drag_origin
	var secondary_delta := _secondary_last_pos - _secondary_press_pos
	var curr_dist := _primary_last_pos.distance_to(_secondary_last_pos)
	var dist_change := absf(curr_dist - _two_finger_start_dist)

	var start_midpoint := (_primary_drag_origin + _secondary_press_pos) * 0.5
	var curr_midpoint := (_primary_last_pos + _secondary_last_pos) * 0.5
	var midpoint_delta := curr_midpoint - start_midpoint

	var is_pinch := dist_change > PINCH_START_THRESHOLD_PX
	var is_two_finger_pan := (
		primary_delta.dot(secondary_delta) > 0.0
		and primary_delta.length() > 3.5
		and secondary_delta.length() > 3.5
		and midpoint_delta.length() > PAN_START_THRESHOLD_PX
	)

	# Smooth simultaneous Two-Finger Pan & Pinch-to-Zoom (anchored cleanly with no initial jump).
	if is_pinch or is_two_finger_pan:
		_is_pan_zoom = true
		_last_midpoint = curr_midpoint
		_last_two_finger_dist = curr_dist
		_pan_zoom_dirty = false
		_start_pan()
		return

	# Two-Finger Left-Drag: hold secondary finger completely still while moving primary finger.
	if (
		is_primary
		and primary_delta.length() > TAP_MOVE_THRESHOLD_PX
		and secondary_delta.length() < SECONDARY_STILL_THRESHOLD_PX
	):
		_is_dragging = true
		_send_mouse_button(MOUSE_BUTTON_LEFT, true, false)
		if current_delta != Vector2.ZERO:
			_move_cursor(current_delta * sensitivity)


func _flush_pan_zoom() -> void:
	var curr_midpoint := (_primary_last_pos + _secondary_last_pos) * 0.5
	var pan_delta := curr_midpoint - _last_midpoint
	_last_midpoint = curr_midpoint

	if pan_delta.length_squared() > 0.04:
		_start_pan()
		_send_mouse_motion(pan_delta)

	var curr_dist := _primary_last_pos.distance_to(_secondary_last_pos)
	if _last_two_finger_dist > MIN_PINCH_FINGER_DIST_PX and curr_dist > MIN_PINCH_FINGER_DIST_PX:
		var ratio := curr_dist / _last_two_finger_dist
		if absf(ratio - 1.0) > MIN_ZOOM_RATIO_DEADZONE:
			_send_magnify_gesture(clampf(ratio, 0.85, 1.15))
			_last_two_finger_dist = curr_dist
	else:
		_last_two_finger_dist = curr_dist


func _start_pan() -> void:
	if not _is_middle_pressed:
		_is_middle_pressed = true
		_send_mouse_button(MOUSE_BUTTON_MIDDLE, true, false)


func _stop_pan() -> void:
	if _is_middle_pressed:
		_is_middle_pressed = false
		_send_mouse_button(MOUSE_BUTTON_MIDDLE, false, false)


func _end_pan_zoom() -> void:
	_stop_pan()
	_is_pan_zoom = false
	_pan_zoom_dirty = false


func _handle_touch_release(finger_id: int, pos: Vector2) -> void:
	var now_ms := Time.get_ticks_msec()

	if finger_id == _primary_finger_id:
		_pending_tap_drag = false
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
			_primary_drag_origin = _secondary_last_pos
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


func _end_drag() -> void:
	if _is_dragging:
		_is_dragging = false
		_send_mouse_button(MOUSE_BUTTON_LEFT, false, false)


func _reset_all_touch_state() -> void:
	_pending_tap_drag = false
	_end_drag()
	_end_pan_zoom()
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


func _send_magnify_gesture(factor: float) -> void:
	var screen_pos := _to_screen_pos(virtual_cursor_pos)
	var mag_event := InputEventMagnifyGesture.new()
	mag_event.factor = factor
	mag_event.position = screen_pos
	mag_event.global_position = screen_pos
	Input.parse_input_event(mag_event)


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
