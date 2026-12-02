#version 300 es
precision highp float;

// The dither dots are drawn one by one into their own layer (see
// src/effects/dither.zig). This pass lays that layer over the background.
uniform vec3 iResolution;
uniform sampler2D iDither;   // premultiplied ink

uniform vec3 iPaletteBg;
uniform int iPaletteSize;

out vec4 fragColor;

void main() {
    vec3 bg = (iPaletteSize > 0) ? iPaletteBg : vec3(0.118, 0.118, 0.180);
    vec4 ink = texelFetch(iDither, ivec2(gl_FragCoord.xy), 0);
    fragColor = vec4(bg * (1.0 - ink.a) + ink.rgb, 1.0);
}
