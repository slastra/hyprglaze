#version 300 es
precision highp float;

// A halo of dither dots round the focused window, as a filter
// (src/effects/dither.zig). Every pixel works out which cell of the
// window's lattice it is in, how much tone that cell has, and whether
// that is over the cell's Bayer threshold; if it is, and the pixel is in
// the cell's dot, it is inked.
//
// The halo is dealt out into LAYERS layers, each cell belonging to one,
// and each layer has a rectangle of its own to stand in for the window.
// At rest they are all the one rectangle and only the first is looked
// at. While focus is moving they are strung out between the old window
// and the new, each carrying its share of the dots.
uniform vec3 iResolution;
uniform vec4 iMouse;
uniform vec4 iWindows[32];
uniform int iWindowCount;

uniform vec3 iPalette[16];
uniform int iPaletteSize;
uniform vec3 iPaletteBg;
uniform vec3 iPaletteFg;

const int LAYERS = 24;

uniform vec4 iDitherRects[LAYERS];   // a layer's rectangle: its bottom left corner px, its size px
uniform vec2 iDitherCounts[LAYERS];  // cells across it and up it, both odd
uniform int iDitherLayers;           // 1 at rest, LAYERS while they differ
uniform vec4 iDitherBox;             // nothing is inked outside this: left, bottom, right, top
uniform vec4 iDitherLook;            // a cell's pitch px, a dot's side px, how round its corners, the halo's reach px
uniform vec3 iDitherInk;             // palette slots against the frame and at the fringe, the tone's strength
uniform float iDitherBands[6];       // bass to top, 0 in silence
uniform vec2 iDitherShape;           // how ragged the halo's edge is (0 = even), how long its lobes are px

out vec4 fragColor;

// How steeply the tone falls away from the frame.
const float GAMMA = 1.7;

// The 8x8 Bayer matrix: every number from 0 to 63 once, laid out so any
// run of them from 0 up is as evenly spread as it can be.
float bayer(ivec2 c) {
    int x = c.x & 7, y = c.y & 7;
    int v = 0;
    for (int b = 0; b < 3; b++) {
        int xb = (x >> b) & 1, yb = (y >> b) & 1;
        v |= (((xb ^ yb) << 1) | yb) << (2 * (2 - b));
    }
    return float(v);
}

// A number from 0 to 1 for each whole point.
float speck(vec2 c) {
    uint h = uint(int(c.x)) * 0x8da6b343u + uint(int(c.y)) * 0xd8163841u;
    h ^= h >> 15; h *= 0x2c1b3c6du;
    h ^= h >> 12; h *= 0x297a2d39u;
    h ^= h >> 15;
    return float(h >> 8) / 16777216.0;
}

// Smooth lumps a unit across, 0 to 1.
float lumps(vec2 q) {
    vec2 i = floor(q), f = fract(q);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(speck(i), speck(i + vec2(1.0, 0.0)), f.x),
               mix(speck(i + vec2(0.0, 1.0)), speck(i + vec2(1.0, 1.0)), f.x), f.y);
}

// How far the halo reaches out from the point `on` of the frame, as a
// share of its reach: more here and less there, in lobes, so its edge is
// ragged. The same for every layer, so they all print the one shape.
float ragged(vec2 on) {
    if (iDitherShape.x <= 0.0) return 1.0;
    vec2 q = on / iDitherShape.y;
    float n = 0.65 * lumps(q) + 0.35 * lumps(q * 2.3 + 17.0);
    n = smoothstep(0.22, 0.78, n);
    return max(0.15, 1.0 + iDitherShape.x * 1.3 * (n - 0.5));
}

// Which layer a cell belongs to.
int layerOf(ivec2 c, ivec2 half_) {
    uint h = uint(c.x) * 0x8da6b343u + uint(c.y) * 0xd8163841u + uint(half_.x + 2 * half_.y) * 0xcb1ab31fu;
    h ^= h >> 15; h *= 0x2c1b3c6du;
    h ^= h >> 12; h *= 0x297a2d39u;
    h ^= h >> 15;
    return int(h % uint(LAYERS));
}

// A window's edge would cut the dot from `lo` to `hi` in two.
bool cut(vec2 lo, vec2 hi) {
    for (int i = 0; i < iWindowCount && i < 32; i++) {
        vec4 w = iWindows[i];
        vec2 a = w.xy, b = w.xy + w.zw;
        bool touches = hi.x > a.x && lo.x < b.x && hi.y > a.y && lo.y < b.y;
        bool within = lo.x >= a.x && hi.x <= b.x && lo.y >= a.y && hi.y <= b.y;
        if (touches && !within) return true;
    }
    return false;
}

// How much of the pixel layer `k`'s dots cover, and their tone.
float layer(int k, vec2 p, out float shade) {
    vec4 r = iDitherRects[k];
    vec2 n = iDitherCounts[k];
    float pitch = iDitherLook.x, reach = iDitherLook.w;
    vec2 rel = p - r.xy;
    float out_ = reach * (1.0 + 0.65 * iDitherShape.x) + 2.0 * pitch;
    if (rel.x < -out_ || rel.y < -out_ || rel.x > r.z + out_ || rel.y > r.w + out_) return 0.0;

    // The lattice, stretched to fit the rectangle exactly.
    vec2 cell = r.zw / n;
    vec2 i = floor(rel / cell);
    // Counted in from the nearer edge: 0 just inside it, negative outside.
    vec2 f = min(i, n - 1.0 - i);
    vec2 g = max(-f, 0.0);             // how many cells out, each way
    if (g.x + g.y == 0.0) return 0.0;  // under the window

    // From the frame to the cell's middle, less the half cell that puts
    // the first ring at no distance at all, as a share of how far the
    // halo reaches from the nearest point of the frame.
    reach *= ragged(clamp((i + 0.5) * cell, vec2(0.0), r.zw));
    float d = max(length(max(g - 0.5, 0.0)) - 0.5, 0.0) * pitch / reach;
    if (d >= 1.0) return 0.0;
    float tone = pow(1.0 - d, GAMMA);
    shade = tone;

    ivec2 fi = ivec2(f);
    if (iDitherLayers > 1) {
        ivec2 far = ivec2(greaterThan(i, 0.5 * (n - 1.0)));
        if (layerOf(fi, far) != k) return 0.0;
    }

    // Each ring out hears its own band, and the cursor swells the tone
    // round itself.
    float b = d * 5.0;
    int bi = min(int(b), 4);
    float heard = mix(iDitherBands[bi], iDitherBands[bi + 1], b - float(bi));
    vec2 middle = r.xy + (i + 0.5) * cell;
    vec2 away = (middle - iMouse.xy) / (10.0 * pitch);
    tone *= 1.0 + 0.9 * heard + 1.6 * exp(-dot(away, away));
    tone *= iDitherInk.z;
    if (tone * 64.0 <= bayer(fi) + 0.5) return 0.0;

    // The cell's dot, set on whole pixels.
    float side = iDitherLook.y;
    vec2 lo = floor(r.xy + i * cell + 0.5) + floor(0.5 * (pitch - side));
    vec2 hi = lo + side;
    float rad = iDitherLook.z * 0.5 * side;
    vec2 q = abs(p - 0.5 * (lo + hi)) - (0.5 * side - rad);
    float sd = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - rad;
    float a = clamp(0.5 - sd, 0.0, 1.0);
    if (a <= 0.0) return 0.0;
    // Whole or not at all.
    if (cut(lo, hi)) return 0.0;
    return a;
}

vec3 slot(float s, vec3 otherwise) {
    int i = int(s);
    return (iPaletteSize == 0 || s < 0.0 || i >= iPaletteSize) ? otherwise : iPalette[i];
}

void main() {
    vec2 p = gl_FragCoord.xy;
    vec3 bg = (iPaletteSize > 0) ? iPaletteBg : vec3(0.118, 0.118, 0.180);
    vec3 col = bg;
    if (p.x >= iDitherBox.x && p.y >= iDitherBox.y && p.x <= iDitherBox.z && p.y <= iDitherBox.w) {
        float cover = 0.0;
        float shade = 0.0;
        for (int k = 0; k < iDitherLayers && k < LAYERS; k++) {
            float s = 0.0;
            float a = layer(k, p, s);
            if (a > cover) {
                cover = a;
                shade = s;
            }
        }
        if (cover > 0.0) {
            vec3 fg = (iPaletteSize > 0) ? iPaletteFg : vec3(0.9);
            vec3 ink = mix(slot(iDitherInk.y, vec3(0.43, 0.58, 0.70)), slot(iDitherInk.x, fg), shade);
            col = mix(bg, ink, cover);
        }
    }
    fragColor = vec4(col, 1.0);
}
