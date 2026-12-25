#version 300 es
precision highp float;

uniform vec3 iResolution;
uniform vec3 iPaletteBg;
uniform int iPaletteSize;

out vec4 fragColor;

void main() {
    vec2 uv = gl_FragCoord.xy / iResolution.xy;
    vec3 col;
    if (iHasWallpaper == 1) {
        vec2 wuv = vec2(uv.x, 1.0 - uv.y);
        col = texture(iWallpaper, wuv).rgb;
    } else if (iPaletteSize > 0) {
        col = iPaletteBg;
    } else {
        col = vec3(0.0);
    }
    fragColor = vec4(col, 1.0);
}
