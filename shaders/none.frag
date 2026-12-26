#version 300 es
precision highp float;

uniform vec3 iResolution;
uniform vec3 iPaletteBg;
uniform int iPaletteSize;

out vec4 fragColor;

void main() {
    vec3 fallback = (iPaletteSize > 0) ? iPaletteBg : vec3(0.0);
    vec3 col = wallpaperBg(gl_FragCoord.xy, iResolution, fallback);
    fragColor = vec4(col, 1.0);
}
