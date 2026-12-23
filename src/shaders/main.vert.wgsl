// The same as main.vert.glsl, where what the parts are is written down.

struct Corner {
	@location(0) unit: vec2f,
	@location(1) scale: vec2f,
}

struct Quad {
	@location(2) corner01: vec4f,
	@location(3) corner23: vec4f,
	@location(4) box: vec4f,
	@location(5) part: vec4f,
	@location(6) cut: vec3f,
	@location(7) colour: vec4f,
	@location(8) texture: f32,
	@location(9) depth: f32,
	@location(10) own: f32,
	@location(11) border: f32,
	@location(12) clip: vec4f,
}

struct Pixel {
	@builtin(position) position: vec4f,
	@location(0) @interpolate(flat) colour: vec4f,
	@location(1) uv: vec2f,
	@location(2) @interpolate(flat) picture: i32,
	@location(3) corner: vec2f,
	@location(4) @interpolate(flat) inner: vec2f,
	@location(5) @interpolate(flat) edge: vec2f,
	@location(6) @interpolate(flat) own: f32,
	@location(7) @interpolate(flat) uvRect: vec4f,
	@location(8) @interpolate(flat) blur: f32,
	@location(9) @interpolate(flat) border: f32,
	@location(10) clipCorner: vec2f,
	@location(11) @interpolate(flat) clipInner: vec2f,
	@location(12) @interpolate(flat) clipRadius: f32,
}

@vertex
fn main(vertex: Corner, quad: Quad) -> Pixel {
	let across = mix(quad.corner01.xy, quad.corner01.zw, vertex.unit.x);
	let below = mix(quad.corner23.zw, quad.corner23.xy, vertex.unit.x);
	let position = mix(across, below, vertex.unit.y);
	let corner = (position - quad.box.xy) * vertex.scale;

	let clipCentre = (quad.clip.xy + quad.clip.zw) * 0.5;
	let clipHalf = abs(quad.clip.zw - quad.clip.xy) * 0.5 * vertex.scale;
	let clipRadius = min(quad.cut.x, min(clipHalf.x, clipHalf.y));
	let isClipped = quad.clip.z > quad.clip.x && quad.clip.y > quad.clip.w && clipRadius > 0.0;

	let halfBox = quad.box.zw + vec2f(quad.cut.x);
	let along = (corner + halfBox) / max(2.0 * halfBox, vec2f(1.0));

	var out: Pixel;
	out.position = vec4f(position, quad.depth, 1.0);
	out.corner = corner;
	out.clipCorner = (position - clipCentre) * vertex.scale;
	out.clipInner = clipHalf - vec2f(clipRadius);
	out.clipRadius = select(0.0, clipRadius, isClipped);
	out.uv = vec2f(
		quad.part.x + along.x * (quad.part.z - quad.part.x),
		quad.part.w - along.y * (quad.part.w - quad.part.y));
	out.colour = quad.colour;
	out.picture = i32(quad.texture);
	out.inner = quad.box.zw;
	out.edge = quad.cut.xy;
	out.blur = quad.cut.z;
	out.uvRect = quad.part;
	out.own = quad.own * 255.0;
	out.border = quad.border * 255.0;
	return out;
}
