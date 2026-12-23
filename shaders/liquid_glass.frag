#include <flutter/runtime_effect.glsl>

uniform vec2 u_size;
uniform sampler2D u_backdrop;

out vec4 frag_color;

vec4 readBackdrop(vec2 uv) {
  return texture(u_backdrop, clamp(uv, vec2(0.0), vec2(1.0)));
}

void main() {
  vec2 size = max(u_size, vec2(1.0));
  vec2 uv = FlutterFragCoord().xy / size;
#ifdef IMPELLER_TARGET_OPENGLES
  uv.y = 1.0 - uv.y;
#endif

  // The curved part of a capsule bends incoming light at its rim.
  vec2 center = (uv - 0.5) * size;
  float radius = size.y * 0.5;
  float halfSpan = max(0.0, size.x * 0.5 - radius);
  vec2 fromSpine = center - vec2(clamp(center.x, -halfSpan, halfSpan), 0.0);
  float distanceToSpine = length(fromSpine);
  vec2 normal = fromSpine / max(distanceToSpine, 1.0);
  float curve = smoothstep(0.48, 1.0, distanceToSpine / radius);
  float bend = curve * min(radius * 0.30, 11.0);
  vec2 refracted = uv - normal * bend / size;

  vec2 spread = mix(vec2(3.2), vec2(1.2), curve) / size;
  vec4 glass = 0.30 * readBackdrop(refracted);
  glass += 0.175 * readBackdrop(refracted + vec2(spread.x, spread.y));
  glass += 0.175 * readBackdrop(refracted + vec2(-spread.x, spread.y));
  glass += 0.175 * readBackdrop(refracted + vec2(spread.x, -spread.y));
  glass += 0.175 * readBackdrop(refracted - spread);
  float luminance = dot(glass.rgb, vec3(0.2126, 0.7152, 0.0722));
  vec3 saturated = clamp(mix(vec3(luminance), glass.rgb, 1.15), 0.0, glass.a);
  frag_color = vec4(saturated, glass.a);
}
