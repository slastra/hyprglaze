uniform sampler2D iWallpaper;
uniform vec2 iWallpaperSize;
uniform int iHasWallpaper;
uniform int iWallpaperFit;
vec4 sampleWallpaper(vec2 fragCoord, vec3 resolution) {
  vec2 uv = fragCoord.xy / resolution.xy;
  uv.y = 1.0 - uv.y;
  if (iWallpaperFit == 0) return texture(iWallpaper, uv);
  vec2 screen = resolution.xy;
  vec2 img = iWallpaperSize;
  if (img.x <= 0.0 || img.y <= 0.0) return texture(iWallpaper, uv);
  float sr = screen.x / screen.y;
  float ir = img.x / img.y;
  if (iWallpaperFit == 3) {
    vec2 px = fragCoord.xy; px.y = screen.y - px.y;
    return texture(iWallpaper, px / img);
  }
  vec2 scale = vec2(1.0);
  if (iWallpaperFit == 1) {
    if (sr > ir) scale = vec2(1.0, ir / sr); else scale = vec2(sr / ir, 1.0);
  } else if (iWallpaperFit == 2) {
    if (sr > ir) scale = vec2(sr / ir, 1.0); else scale = vec2(1.0, ir / sr);
  }
  vec2 tuv = (uv - 0.5) * scale + 0.5;
  if (iWallpaperFit == 2 && (tuv.x < 0.0 || tuv.x > 1.0 || tuv.y < 0.0 || tuv.y > 1.0)) return vec4(0.0,0.0,0.0,1.0);
  return texture(iWallpaper, clamp(tuv, 0.0, 1.0));
}
vec3 wallpaperBg(vec2 fragCoord, vec3 resolution, vec3 fallback) {
  if (iHasWallpaper != 1) return fallback;
  return sampleWallpaper(fragCoord, resolution).rgb;
}
