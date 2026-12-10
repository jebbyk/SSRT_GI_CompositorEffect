#[compute]
#version 450

#include "includes/scene_data.glsl"

struct SSRTData {
	vec4 sky_color;
	
	float rays_amount;
	float steps_per_ray;
	float bounce_intensity;
	float occlusion_intensity;
	float ray_length;
	float z_thickness;
	float sky_color_intensity;
	float far_plane;
	float normal_treshold;
	float blur_normal_treshold;
	float blur_plane_treshold;

	int blur_kernel_size;
	int blur_steps;

	bool depth_affect_ray_length;
	bool back_face_lighting;

	float offscreen_enabled;
	float face_mask;
	float face_size;
};

// Invocations in the (x, y, z) dimension
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

// Set 0
layout(set = 0, binding = 0, std140) uniform SceneDataBlock {
	SceneData data;
	SceneData prev_data;
} scene;
layout(rgba16f, set = 0, binding = 1) uniform image2D color_image;
layout(set = 0, binding = 2) uniform sampler2D depth_image;
layout(rgba16f, set = 0, binding = 3) uniform image2D normal_roughness_image;

// Set 1
layout(set = 1, binding = 0, std140) uniform SSRTDataBlock {
	SSRTData data;
} settings;
//Side capture arrays (5 layers = face index, order right,left,up,down,back):
//face_color rgb = lit color, a = linear distance along the face axis;
//face_normal = the side's raw normal_roughness gbuffer (face view space).
layout(set = 1, binding = 1) uniform sampler2DArray face_color;
layout(set = 1, binding = 2) uniform sampler2DArray face_normal;

// Set 2
layout(rgba16f, set = 2, binding = 1) uniform image2D out_image;

layout(push_constant, std430) uniform Params {
	vec2 raster_size;
	vec2 reserved;
	float fog_attenuates_gi;
	float fog_depth_mode;
	float face_yaw;
	float face_pitch;
} params;


const float PI = 3.14;

float rand(vec2 uv)
{
	return fract(sin(dot(uv.xy ,vec2(12.9898,78.233))) * 43758.5453);	
}

vec3 rand3d(vec2 uv)
{
	return vec3(
		rand(uv + vec2(0.1245, 0.2935) * vec2(1.3347, 1.90734)),
		rand(uv + vec2(0.3679, 0.86735) * vec2(1.986732, 1.347)),
		rand(uv + vec2(0.9374, 0.71653) * vec2(1.98467, 1.1903))
	);
}

vec3 randomSpherePoint(vec3 rand) {
  float ang1 = (rand.x + 1.0) * PI; // [-1..1) -> [0..2*PI)
  float u = rand.y; // [-1..1), cos and acos(2v-1) cancel each other out, so we arrive at [-1..1)
  float u2 = u * u;
  float sqrt1MinusU2 = sqrt(1.0 - u2);
  float x = sqrt1MinusU2 * cos(ang1);
  float y = sqrt1MinusU2 * sin(ang1);
  float z = u;
  return vec3(x, y, z);
}

vec3 randomHemispherePoint(vec3 rand, vec3 n) {
  vec3 v = randomSpherePoint(rand);
  return v * sign(dot(v, n));
}

bool inScreen(vec2 coord, vec2 size)
{
	return coord.x > 0.0 && coord.x < size.x &&
		coord.y > 0.0 && coord.y < size.y;
}

vec4 normal_roughness_compatibility(vec4 p_normal_roughness) {
	float roughness = p_normal_roughness.w;
	if (roughness > 0.5) {
		roughness = 1.0 - roughness;
	}
	roughness /= (127.0 / 255.0);
	
	//return vec4(normalize(p_normal_roughness.xyz * 2.0 - 1.0) * 0.5 + 0.5, roughness);
	vec4 nr = vec4(normalize(p_normal_roughness.xyz * 2.0 - 1.0), roughness);
	nr.gb = -nr.gb;
	return nr;
	//return vec4(p_normal_roughness.xyz, 1.0);
}

//Depth-probe a ray point against the offscreen side captures. The sides share the
//MAIN projection (fov/near/far/aspect copied from the source camera), so their
//frustum axes are parameterized by the face_yaw/face_pitch push constants: yaw for
//right/left, pitch for up/down, back fixed. The main path's ray space is FOV-squashed
//(x,y scaled by the projection diagonal, z true meters) — un-squash before rotating,
//rotations do not commute with squashing. First face whose frustum contains the point
//and passes the depth window + grazing test wins; a rejected face falls through to
//the next. Returns vec4(color, 1) on hit, vec4(0) on miss.
vec4 face_trace(vec3 probePosition, vec3 probeDirection, float stepLength,
	vec3 squash, float p00, float p11,
	float cy, float sy, float cp, float sp)
{
	vec3 p = probePosition * squash;
	vec3 dir_v = normalize(probeDirection * squash);
	float best_d = -1.0;
	vec4 best = vec4(0);

	//Face axes (forward, up, right) in main view space (x right, y up, z forward);
	//index order right,left,up,down,back matches the array layers and face_mask bits.
	for(int i = 0; i < 5; i++) {
		if((int(settings.data.face_mask) & (1 << i)) == 0) {
			continue;
		}

		vec3 f, u, r;
		if(i == 0) { f = vec3( sy, 0.0, cy); u = vec3(0.0, 1.0, 0.0); r = vec3( cy, 0.0, -sy); }
		if(i == 1) { f = vec3(-sy, 0.0, cy); u = vec3(0.0, 1.0, 0.0); r = vec3( cy, 0.0,  sy); }
		if(i == 2) { f = vec3(0.0,  sp, cp); u = vec3(0.0, cp, -sp); r = vec3(1.0, 0.0, 0.0); }
		if(i == 3) { f = vec3(0.0, -sp, cp); u = vec3(0.0, cp,  sp); r = vec3(1.0, 0.0, 0.0); }
		if(i == 4) { f = vec3(0.0, 0.0, -1.0); u = vec3(0.0, 1.0, 0.0); r = vec3(-1.0, 0.0, 0.0); }

		float d = dot(f, p);
		if(d <= 0.0) {
			continue;
		}
		vec2 ndc = vec2(p00 * dot(r, p), p11 * dot(u, p)) / d;
		if(abs(ndc.x) > 1.0 || abs(ndc.y) > 1.0) {
			continue;
		}

		vec4 cd = textureLod(face_color, vec3(ndc * 0.5 + 0.5, float(i)), 0.0);
		//0 = unwritten/placeholder texel: must never read as a surface at distance 0.
		if(cd.a <= 0.0 || d <= cd.a || d >= cd.a + settings.data.z_thickness * stepLength) {
			continue;
		}

		//Native side normal from the gbuffer array. normal_roughness_compatibility
		//outputs PROBE space (x right, y up, z forward), so the face axes map straight
		//through with plus signs: face-right -> r, face-up -> u, face-forward -> f.
		if(!settings.data.back_face_lighting) {
			vec4 nr = normal_roughness_compatibility(textureLod(face_normal, vec3(ndc * 0.5 + 0.5, float(i)), 0.0));
			vec3 n_main = r * nr.x + u * nr.y + f * nr.z;
			if(dot(n_main, dir_v) > -settings.data.normal_treshold / 10.0) {
				continue;
			}
		}

		//Closest accepted hit wins: in the overlap bands several faces contain the same
		//point, and the first-containing face may report a farther surface.
		//Fog stays baked into the side color (approximation vs. the main path's un-fog);
		//the GI*transmittance composite extinguishes deep-fog hits anyway.
		if(best_d < 0.0 || d < best_d) {
			best_d = d;
			best = vec4(cd.rgb, 1.0);
		}
	}
	return best;
}


#include "includes/common.glsl"
#include "includes/fog.glsl"

//The code we want to execute in each invocation
void main() {
	ivec2 uv = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = ivec2(params.raster_size);
	
	if(uv.x >= size.x || uv.y >= size.y) {
		return;
	}

	vec3 color = imageLoad(color_image, uv).rgb;
	
	float depth = get_linear_depth(uv);

	imageStore(out_image, uv, vec4(0, 0, 0, 1));
	if(depth > settings.data.far_plane) {return;}
	
	vec3 normal = normal_roughness_compatibility(imageLoad(normal_roughness_image, uv)).xyz;

	vec2 centredTexCoord = vec2(uv)/vec2(size) - 0.5;

	vec4 GI = vec4(0);


	float _rayLength = settings.data.ray_length;
	if(settings.data.depth_affect_ray_length){
		_rayLength *= depth;
	}

	float stepLength = _rayLength / settings.data.steps_per_ray;

	stepLength += (rand(scene.data.time * 0.01 * vec2(uv)/vec2(size)) - 0.5) * stepLength;

	float aspectRatio = vec2(size).y / vec2(size).x;

	//Per-pixel invariants for the face branch: the projection squash and the
	//face yaw/pitch rotation. They depend only on scene data + push constants
	//(both constant within a frame), so compute them ONCE here instead of
	//re-deriving them inside face_trace on every step x every ray.
	float p00 = scene.data.projection_matrix[0][0];
	float p11 = scene.data.projection_matrix[1][1];
	vec3 squash = vec3(2.0 / p00, 2.0 / p11, 1.0);
	float cy = cos(params.face_yaw), sy = sin(params.face_yaw);
	float cp = cos(params.face_pitch), sp = sin(params.face_pitch);

	for(float i = 1.0; i < settings.data.rays_amount + 1.0; i += 1.0){
		vec3 rayStart = vec3(
			centredTexCoord.x * depth,
			centredTexCoord.y * depth,
			depth
		);

		vec3 probePosition = rayStart;

		vec3 rand3d = (rand3d(vec2(uv)/vec2(size) + vec2(i * scene.data.time * 0.001)) - vec3(0.5)) * 2.0;
		vec3 probeDirection = randomHemispherePoint(rand3d, normal) * vec3(aspectRatio, 1.0, 1.0);

		vec3 probeStep = probeDirection * stepLength;

		bool ray_hit = false;
		bool exited_offscreen = false;
		
		for(float j = 1.0; j < settings.data.steps_per_ray + 1.0; j += 1.0){
			probePosition += probeStep;

			vec2 newUvCoord = probePosition.xy / probePosition.z + vec2(0.5);
			bool on_screen = inScreen(ivec2(newUvCoord * vec2(size)), size);

			//The face branch must also fire behind the camera plane: xy/z flips those
			//probe points back INSIDE the screen bounds and the main depth test can
			//never hit at negative probe depth — gating on !inScreen alone made rays
			//aimed at geometry behind the camera skip the side buffers entirely.
			if(!on_screen || probePosition.z <= 0.0) {
				if(settings.data.offscreen_enabled <= 0.5) {
					if(!on_screen) {
						//Sky hit: normalize the 0-100 intensity slider to a 0-1 multiplier.
						GI.rgb += settings.data.sky_color.rgb * settings.data.sky_color_intensity * 0.01;
						break;
					}
					//Capture off + behind the plane: main test could not hit here
					//anyway; keep marching exactly as before.
					continue;
				}
				//Side capture on: keep marching, probing the face buffers each step.
				exited_offscreen = true;
				vec4 face_hit = face_trace(probePosition, probeDirection, stepLength, squash, p00, p11, cy, sy, cp, sp);
				if(face_hit.a > 0.5) {
					GI.a += 1.0;
					GI.rgb += face_hit.rgb;
					ray_hit = true;
					break;
				}
				continue;
			}

			float probeTestDepth = get_linear_depth(ivec2(newUvCoord * vec2(size)));//slightly differs

			if(probePosition.z > probeTestDepth && probePosition.z < probeTestDepth + settings.data.z_thickness * stepLength) {
				GI.a += 1.0;
				vec3 probeTestNormal = normal_roughness_compatibility(
					imageLoad(normal_roughness_image, ivec2(newUvCoord * vec2(size)))
				).xyz;
				if(!settings.data.back_face_lighting) {
					if(dot(probeTestNormal, probeDirection) > -settings.data.normal_treshold / 10.0) {
						break;
					}
				}
				
				vec3 probeTestColor = imageLoad(color_image, ivec2(newUvCoord * vec2(size))).rgb;
				//The bounce source is a fog-baked pixel; un-fog it so GI carries surface
				//radiance, not fog (exact while aerial_perspective/sun_scatter are 0).
				//Where the hit is buried in fog (small T) the division amplifies buffer
				//quantization into speckle garbage along the fog edge: keep the fogged
				//color there, the GI*T composite extinguishes it anyway.
				vec4 hit_fog = get_fog_scatter_and_transmittance(ivec2(newUvCoord * vec2(size)));
				if(hit_fog.a > 0.25) {
					probeTestColor = (probeTestColor - hit_fog.rgb) / hit_fog.a;
				}
				GI.rgb += probeTestColor;
				ray_hit = true;
				break;
			}
		}

		if(!ray_hit && exited_offscreen) {
			//Left the screen, found nothing on the sides: same sky miss as the disabled path.
			GI.rgb += settings.data.sky_color.rgb * settings.data.sky_color_intensity * 0.01;
		}
	}

	GI /= settings.data.rays_amount;
	GI.rgb *= settings.data.bounce_intensity * 10.0;
	GI.a *= settings.data.occlusion_intensity * 0.2;

	imageStore(out_image, uv, GI);
}

