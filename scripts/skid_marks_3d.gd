class_name SkidMarks3D
extends Node3D

## Drives two Trail3D nodes from the rear tyre contact patches.
##
## Trail3D owns the point history, geometry, fading and mesh uploads. This
## script only decides *when* to emit and *where* the trail heads are:
##  - emitting follows the same lateral-slip test the old custom mesh used;
##  - each trail head sits on its rear wheel's contact patch;
##  - the node's local Y is aligned to the ground and local Z to the wheel's
##    travel direction (Trail3D uses those axes for the ribbon plane/width);
##  - the trail nodes are top-level, so a trail left behind keeps its world pose.

@export var drift_threshold: float = 5.5
@export var min_speed: float = 4.0
## Start/stop radius around the active camera. Far cars never emit; their
## existing trails simply fade out.
@export var max_render_distance: float = 50.0
## Extra distance kept after entering range, so a car hovering at the boundary
## does not flicker between emitting and clearing its trail.
@export var render_distance_hysteresis: float = 10.0
@export var trail_lifetime: float = 1.5
@export var trail_width: float = 0.32
@export var min_section_length: float = 0.2
## Distance above the contact patch, along the ground normal. Avoids z-fighting.
@export var ground_offset: float = 0.02
## Keep emitting briefly after the drift test goes false. Trail3D clears the
## whole trail when emission resumes, so a single noisy frame must not stop it.
@export var drift_release_delay: float = 0.12
## Keep emitting briefly after a tyre loses contact. Same reason as above: one
## bumpy frame must not clear the whole trail.
@export var contact_release_delay: float = 0.1
@export var orientation_smoothing: float = 12.0

class Anchor:
	var up := Vector3.UP
	var dir := Vector3.FORWARD
	var point := Vector3.ZERO
	var has_point: bool = false
	var off_contact_time: float = 0.0

@onready var vehicle: VehicleBody3D = get_parent() as VehicleBody3D
@onready var left: Trail3D = $Left
@onready var right: Trail3D = $Right

var _wheels: Array[VehicleWheel3D] = []
var _rear_left: VehicleWheel3D
var _rear_right: VehicleWheel3D
var _left_anchor := Anchor.new()
var _right_anchor := Anchor.new()
var _camera: Camera3D
var _min_speed_sq: float
var _max_distance_sq: float
var _in_range: bool = false
var _was_drifting: bool = false
var _off_timer: float = 0.0

func _ready() -> void:
	_min_speed_sq = min_speed * min_speed
	_max_distance_sq = max_render_distance * max_render_distance

	for trail in [left, right]:
		trail.emitting = false
		trail.lifetime = trail_lifetime
		trail.width = trail_width
		trail.min_section_length = min_section_length
		# The ribbon maths below assumes LOCAL alignment (local Y = plane normal,
		# local Z = tangent); the default is BILLBOARD.
		trail.mesh_alignment = LineBase3D.MESH_ALIGNMENT_LOCAL

	_find_wheels()
	_camera = get_viewport().get_camera_3d()

func _process(delta: float) -> void:
	if not vehicle:
		return

	# Same fast path as before: parked/idle cars do almost no work.
	if vehicle.linear_velocity.length_squared() < _min_speed_sq \
			and not left.emitting and not right.emitting:
		_was_drifting = false
		_off_timer = 0.0
		# Drop cached contact points so a later drift can never start from a
		# stale position (e.g. after a jump or a long time parked).
		_left_anchor.has_point = false
		_right_anchor.has_point = false
		return

	if not _camera:
		_camera = get_viewport().get_camera_3d()

	_in_range = _check_in_range()
	var drifting: bool = _in_range and is_drifting()

	if drifting:
		_off_timer = 0.0
		_was_drifting = true
	else:
		_off_timer += delta
		if _off_timer >= drift_release_delay:
			_was_drifting = false

	# A tyre that is airborne when a new drift begins must not reuse the contact
	# point from the previous drift; otherwise the ribbon would connect across
	# the gap. Keep the cache only while a segment is active.
	if not _was_drifting:
		_left_anchor.has_point = false
		_right_anchor.has_point = false

	# Out of range with nothing emitting: no wheel work needed at all.
	if not _in_range and not _was_drifting \
			and not left.emitting and not right.emitting:
		return

	var emitting: bool = _was_drifting and _in_range
	var left_ok: bool = false
	var right_ok: bool = false
	if emitting:
		left_ok = _track_wheel(_left_anchor, _rear_left, delta)
		right_ok = _track_wheel(_right_anchor, _rear_right, delta)

	var left_on: bool = emitting and left_ok
	var right_on: bool = emitting and right_ok

	# Only move a trail while it is emitting. The trail nodes are top-level, so
	# an idle one keeps its last transform and Trail3D stops rebuilding it.
	if left_on:
		_place_trail(left, _left_anchor, delta)
	if right_on:
		_place_trail(right, _right_anchor, delta)

	# Assigning true while already true does nothing; a false -> true transition
	# clears the old trail, which is exactly the segment break we want.
	left.emitting = left_on
	right.emitting = right_on

func _check_in_range() -> bool:
	if not _camera:
		_in_range = true
		return true
	var dist_sq: float = global_position.distance_squared_to(_camera.global_position)
	if _in_range:
		var exit_distance: float = max_render_distance + render_distance_hysteresis
		_in_range = dist_sq <= exit_distance * exit_distance
	else:
		_in_range = dist_sq <= _max_distance_sq
	return _in_range

func _find_wheels() -> void:
	if not vehicle:
		return
	for child in vehicle.get_children():
		if child is VehicleWheel3D:
			_wheels.append(child)
	if _wheels.size() < 2:
		return

	var rear: Array[VehicleWheel3D] = _wheels.duplicate()
	rear.sort_custom(func(a: VehicleWheel3D, b: VehicleWheel3D) -> bool:
		return a.position.z > b.position.z)

	if rear[0].position.x < rear[1].position.x:
		_rear_left = rear[0]
		_rear_right = rear[1]
	else:
		_rear_left = rear[1]
		_rear_right = rear[0]

func is_drifting() -> bool:
	var vel: Vector3 = vehicle.linear_velocity
	if vel.length_squared() < _min_speed_sq:
		return false

	var on_ground: bool = false
	for wheel in _wheels:
		if wheel.is_in_contact():
			on_ground = true
			break
	if not on_ground:
		return false

	var lateral_velocity: float = vel.dot(vehicle.global_transform.basis.x)
	return abs(lateral_velocity) > drift_threshold

## Refreshes the cached contact state for one wheel and reports whether its
## trail may emit: while the tyre is in contact, or for a short grace period
## after it leaves the ground.
func _track_wheel(anchor: Anchor, wheel: VehicleWheel3D, delta: float) -> bool:
	if wheel == null:
		return false

	if wheel.is_in_contact():
		anchor.point = wheel.get_contact_point()
		anchor.has_point = true
		anchor.off_contact_time = 0.0
		var contact_normal: Vector3 = wheel.get_contact_normal()
		if contact_normal.length_squared() > 0.001:
			var k: float = 1.0 - exp(-orientation_smoothing * delta)
			anchor.up = anchor.up.lerp(contact_normal, k).normalized()
	else:
		anchor.off_contact_time += delta

	return anchor.has_point and anchor.off_contact_time < contact_release_delay

func _place_trail(trail: Trail3D, anchor: Anchor, delta: float) -> void:
	var k: float = 1.0 - exp(-orientation_smoothing * delta)

	# Trail3D uses the node's local Z as the section tangent, so follow the
	# direction the tyre is actually travelling. Using the car's nose here would
	# make the ribbon edge-on during a sideways drift.
	var vel: Vector3 = vehicle.linear_velocity
	var planar: Vector3 = vel - anchor.up * vel.dot(anchor.up)
	if planar.length_squared() > 0.01:
		anchor.dir = anchor.dir.lerp(planar.normalized(), k).normalized()

	var dir: Vector3 = anchor.dir - anchor.up * anchor.dir.dot(anchor.up)
	if dir.length_squared() < 0.001:
		dir = -vehicle.global_transform.basis.z
		dir = dir - anchor.up * dir.dot(anchor.up)
	dir = dir.normalized()

	var right: Vector3 = anchor.up.cross(dir)
	trail.global_transform = Transform3D(
		Basis(right, anchor.up, dir),
		anchor.point + anchor.up * ground_offset
	)
