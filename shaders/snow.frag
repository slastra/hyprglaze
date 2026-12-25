#version 300 es
precision highp float;

// The snow is drawn flake by flake, and the lying snow column by column,
// into its own layer (see src/effects/snow.zig). This pass lays that
// layer over a winter night, lit by the windows.
uniform vec3 iResolution;
uniform sampler2D iSnow;    // premultiplied
uniform vec3 iSnowInk;
uniform vec3 iSnowWarm;     // the windows' lamplight
uniform vec2 iSnowLamp;     // how strong it is, how far it reaches (px)

uniform vec4 iWindows[32];
uniform int iWindowCount;
uniform int iFocusedIndex;

uniform vec3 iPaletteBg;
uniform int iPaletteSize;

out vec4 fragColor;

// Integer hash for the dither: a fract-multiply hash lines up into
// streaks on a pixel lattice.
float dither(ivec2 p) {
    uint h = uint(p.x) * 0x8da6b343u + uint(p.y) * 0xd8163841u;
    h ^= h >> 15; h *= 0x2c1b3c6du;
    h ^= h >> 12; h *= 0x297a2d39u;
    h ^= h >> 15;
    return float(h >> 8) / 16777216.0;
}

// How much lamplight reaches a point: each window glows from its edges,
// falling away over the reach, the focused one brightest.
float lamplight(vec2 p) {
    if (iSnowLamp.x <= 0.0) return 0.0;
    float reach = iSnowLamp.y;
    float sum = 0.0;
    for (int i = 0; i < iWindowCount && i < 32; i++) {
        vec4 w = iWindows[i];
        vec2 q = abs(p - (w.xy + w.zw * 0.5)) - w.zw * 0.5;
        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
        if (d > reach * 5.0) continue;
        sum += exp(-max(d, 0.0) / reach) * (i == iFocusedIndex ? 1.0 : 0.55);
    }
    // Overlapping glows add up but never past full.
    return (1.0 - exp(-sum * 1.4)) * iSnowLamp.x;
}

void main() {
    vec2 fc = gl_FragCoord.xy;
    vec2 uv = fc / iResolution.xy;

    // The theme's background, with the faint light snow throws up from
    // the ground on a winter night.
    vec3 bg = (iHasWallpaper == 1) ? texture(iWallpaper, vec2(gl_FragCoord.x / iResolution.x, 1.0 - (gl_FragCoord.y / iResolution.y))).rgb : ((iPaletteSize > 0) ? iPaletteBg : vec3(0.03, 0.035, 0.05));
    float glow = pow(1.0 - uv.y, 2.5);
    vec3 col = bg + (iSnowInk - bg) * 0.045 * glow;

    // Lamplight spilling from the windows onto the night round them.
    float lamp = lamplight(fc);
    col += iSnowWarm * lamp * 0.07;

    // A static half-step of dither, added: the gradients are too shallow
    // for 8 bits and would band.
    col += (dither(ivec2(fc)) - 0.5) / 255.0;

    // The snow takes the warmth where the light falls on it: lit
    // through the lamp's color, scaled to its brightest channel, so it
    // warms without dimming.
    vec4 snow = texelFetch(iSnow, ivec2(fc), 0);
    vec3 tint = iSnowWarm / max(max(iSnowWarm.r, iSnowWarm.g), max(iSnowWarm.b, 1e-3));
    snow.rgb *= mix(vec3(1.0), tint, clamp(lamp * 0.4, 0.0, 1.0));
    col = col * (1.0 - snow.a) + snow.rgb;

    fragColor = vec4(col, 1.0);
}
