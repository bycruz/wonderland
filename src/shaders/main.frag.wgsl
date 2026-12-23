// The same as main.frag.glsl, where what the parts are is written down.

@group(0) @binding(0) var pictures: texture_2d_array<f32>;
@group(0) @binding(1) var pictureSampler: sampler;
@group(0) @binding(2) var<storage, read> pictureBand: array<vec4f>;

struct Pixel {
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

const TAPS = 12;
const TAP_AT = array<vec2f, TAPS>(
	vec2f(1, 0), vec2f(-1, 0), vec2f(0, 1), vec2f(0, -1),
	vec2f(1, 1), vec2f(-1, 1), vec2f(1, -1), vec2f(-1, -1),
	vec2f(2, 0), vec2f(-2, 0), vec2f(0, 2), vec2f(0, -2));
const TAP_WEIGHT = array<f32, TAPS>(
	0.105, 0.105, 0.105, 0.105,
	0.072, 0.072, 0.072, 0.072,
	0.035, 0.035, 0.035, 0.035);
const TAP_CENTRE = 0.152;
const TAP_STRIDE = 0.8;
const TEXT_GAMMA = 1.8;

fn fetch(pixel: Pixel, uv: vec2f, band: vec4f) -> vec4f {
	if (pixel.picture == 0) {
		return vec4f(1.0);
	}

	let down = uv.y * band.y;
	var at = vec2f(uv.x, fract(down));

	if (pixel.own > 1.5 && pixel.blur <= 0.0) {
		let size = vec2f(textureDimensions(pictures, 0));
		at = (floor(at * size) + 0.5) / size;
	}

	// By level, which is allowed in a branch. The pictures only have one.
	let layer = i32(min(band.x + floor(down), band.z) + 0.5);
	let texel = textureSampleLevel(pictures, pictureSampler, at, layer, 0.0);
	return select(texel, texel.rrrr, band.w > 0.5);
}

fn tap(pixel: Pixel, uv: vec2f, band: vec4f) -> vec4f {
	if (any(uv < pixel.uvRect.xy) || any(uv > pixel.uvRect.zw)) {
		return vec4f(0.0);
	}

	let texel = fetch(pixel, uv, band);
	return vec4f(texel.rgb * texel.a, texel.a);
}

@fragment
fn main(pixel: Pixel) -> @location(0) vec4f {
	let band = pictureBand[pixel.picture];
	var texel: vec4f;

	if (pixel.blur > 0.0) {
		let span = pixel.uvRect.zw - pixel.uvRect.xy;
		let box = 2.0 * (pixel.inner + vec2f(pixel.edge.x));
		let stride = pixel.blur * TAP_STRIDE * span / max(box, vec2f(1.0));

		var sum = tap(pixel, pixel.uv, band) * TAP_CENTRE;
		for (var index = 0; index < TAPS; index++) {
			sum += tap(pixel, pixel.uv + TAP_AT[index] * stride, band) * TAP_WEIGHT[index];
		}
		texel = vec4f(sum.rgb / max(sum.a, 0.004), sum.a);
	} else {
		texel = fetch(pixel, pixel.uv, band);
	}

	var colour: vec4f;
	if (pixel.own > 1.5) {
		let coverage = texel.a;
		let light = pow(coverage, 1.0 / TEXT_GAMMA);
		let dark = 1.0 - pow(1.0 - coverage, 1.0 / TEXT_GAMMA);
		let luma = dot(pixel.colour.rgb, vec3f(0.2126, 0.7152, 0.0722));
		colour = vec4f(pixel.colour.rgb, pixel.colour.a * mix(dark, light, luma));
	} else if (pixel.own > 0.5) {
		colour = vec4f(texel.rgb, texel.a * pixel.colour.a);
	} else {
		colour = texel * pixel.colour;
	}

	if (pixel.edge.y > 0.0) {
		var corner = pixel.corner;
		var inner = pixel.inner;
		var radius = pixel.edge.x;

		if (pixel.clipRadius > 0.0) {
			corner = pixel.clipCorner;
			inner = pixel.clipInner;
			radius = pixel.clipRadius;
		}

		let q = abs(corner) - inner;
		let outside = length(max(q, vec2f(0.0))) + min(max(q.x, q.y), 0.0) - radius;
		colour.a *= clamp(0.5 - outside * pixel.edge.y, 0.0, 1.0);

		if (pixel.border > 0.5) {
			colour.a *= clamp(0.5 + (outside + pixel.border) * pixel.edge.y, 0.0, 1.0);
		}
	}

	return colour;
}
