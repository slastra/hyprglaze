#version 300 es
precision highp float;

// A halo of dither dots round the focused window, as a filter
// (src/effects/dither.zig). Every pixel works out which cell of the
// window's lattice it is in and whether it is in that cell's dot. If it
// is, it asks how much tone the cell has and whether that is over the
// cell's Bayer threshold, and if so it is inked.
//
// The halo is dealt out into LAYERS layers, each cell belonging to one,
// and each layer has a rectangle of its own to stand in for the window:
// so many whole cells of the one lattice, so many cells along from the
// window. At rest every layer's is the window itself and only the first
// is looked at. While focus is moving they are strung out between the old
// window and the new, each carrying its share of the dots.
uniform vec3 iResolution;
uniform vec4 iMouse;
uniform vec4 iWindows[32];
uniform int iWindowCount;

uniform vec3 iPalette[16];
uniform int iPaletteSize;
uniform vec3 iPaletteBg;
uniform vec3 iPaletteFg;

const int LAYERS = 24;

uniform vec4 iDitherRect;            // the focused window: its bottom left corner px, its size px
uniform vec2 iDitherCount;           // cells across it and up it, both odd
uniform vec4 iDitherCells[LAYERS];   // a layer's rectangle in cells: how many along and up from the window's, how many across and up
uniform int iDitherLayers;           // 1 at rest, LAYERS while they differ
uniform vec4 iDitherBox;             // nothing is inked outside this: left, bottom, right, top
uniform vec4 iDitherHole;            // nor inside this, which is under every layer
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

uint scramble(uint h) {
    h ^= h >> 15; h *= 0x2c1b3c6du;
    h ^= h >> 12; h *= 0x297a2d39u;
    h ^= h >> 15;
    return h;
}

// A number from 0 to 1 for each whole point.
float speck(vec2 c) {
    return float(scramble(uint(int(c.x)) * 0x8da6b343u + uint(int(c.y)) * 0xd8163841u) >> 8) / 16777216.0;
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
    return int(scramble(h) % uint(LAYERS));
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

// The tone layer `k` gives the cell `at` of the lattice (0 if the cell is
// not the layer's to light), and through `lit` whether that is over the
// cell's threshold.
float layer(int k, vec2 at, vec2 cell, out bool lit) {
    lit = false;
    float pitch = iDitherLook.x, reach = iDitherLook.w;
    vec2 i = at - iDitherCells[k].xy;
    vec2 n = iDitherCells[k].zw;
    // Counted in from the nearer edge: 0 just inside it, negative outside.
    vec2 f = min(i, n - 1.0 - i);
    vec2 g = max(-f, 0.0);             // how many cells out, each way
    if (g.x + g.y == 0.0) return 0.0;  // under the layer's window
    // Further out than the halo ever reaches, ragged and drawn out
    // toward the cursor as it may be.
    float most = reach * (1.0 + 0.65 * iDitherShape.x) * 2.5 / pitch + 1.0;
    if (max(g.x, g.y) > most) return 0.0;

    ivec2 fi = ivec2(f);
    if (iDitherLayers > 1) {
        ivec2 far = ivec2(greaterThan(i, 0.5 * (n - 1.0)));
        if (layerOf(fi, far) != k) return 0.0;
    }

    // From the frame to the cell's middle, less the half cell that puts
    // the first ring at no distance at all, as a share of how far the
    // halo reaches from the nearest point of the frame. It reaches
    // further toward the cursor: up to half as far again and more, where
    // the cursor is right on it.
    vec2 away = (iDitherRect.xy + (at + 0.5) * cell - iMouse.xy) / (12.0 * pitch);
    float near = exp(-dot(away, away));
    reach *= ragged(clamp((i + 0.5) * cell, vec2(0.0), n * cell)) * (1.0 + 1.5 * near);
    float d = max(length(max(g - 0.5, 0.0)) - 0.5, 0.0) * pitch / reach;
    if (d >= 1.0) return 0.0;
    float shade = pow(1.0 - d, GAMMA);

    // Each ring out hears its own band, and the tone is fuller round
    // the cursor.
    float b = d * 5.0;
    int bi = min(int(b), 4);
    float heard = mix(iDitherBands[bi], iDitherBands[bi + 1], b - float(bi));
    float tone = shade * (1.0 + 0.9 * heard + 0.8 * near) * iDitherInk.z;
    lit = tone * 64.0 > bayer(fi) + 0.5;
    return shade;
}

vec3 slot(float s, vec3 otherwise) {
    int i = int(s);
    return (iPaletteSize == 0 || s < 0.0 || i >= iPaletteSize) ? otherwise : iPalette[i];
}

void main() {
    vec2 p = gl_FragCoord.xy;
    vec3 bg = (iHasWallpaper == 1) ? texture(iWallpaper, vec2(gl_FragCoord.x / iResolution.x, 1.0 - (gl_FragCoord.y / iResolution.y))).rgb : ((iPaletteSize > 0) ? iPaletteBg : vec3(0.118, 0.118, 0.180));
    fragColor = vec4(bg, 1.0);
    if (p.x < iDitherBox.x || p.y < iDitherBox.y || p.x > iDitherBox.z || p.y > iDitherBox.w) return;
    if (p.x > iDitherHole.x && p.y > iDitherHole.y && p.x < iDitherHole.z && p.y < iDitherHole.w) return;

    // The lattice, stretched to fit the window exactly, and this pixel's
    // cell of it. Most pixels are in the gaps between dots, and are done.
    vec2 cell = iDitherRect.zw / iDitherCount;
    vec2 at = floor((p - iDitherRect.xy) / cell);
    float pitch = iDitherLook.x, side = iDitherLook.y;
    vec2 lo = floor(iDitherRect.xy + at * cell + 0.5) + floor(0.5 * (pitch - side));
    vec2 hi = lo + side;
    if (p.x < lo.x || p.y < lo.y || p.x > hi.x || p.y > hi.y) return;

    float shade = 0.0;
    bool inked = false;
    for (int k = 0; k < iDitherLayers && k < LAYERS; k++) {
        bool lit;
        float s = layer(k, at, cell, lit);
        if (lit) {
            inked = true;
            shade = max(shade, s);
        }
    }
    if (!inked) return;

    // The dot, its corners rounded, and whole or not at all.
    float rad = iDitherLook.z * 0.5 * side;
    vec2 q = abs(p - 0.5 * (lo + hi)) - (0.5 * side - rad);
    float sd = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - rad;
    float cover = clamp(0.5 - sd, 0.0, 1.0);
    if (cover <= 0.0 || cut(lo, hi)) return;

    vec3 fg = (iPaletteSize > 0) ? iPaletteFg : vec3(0.9);
    vec3 ink = mix(slot(iDitherInk.y, vec3(0.43, 0.58, 0.70)), slot(iDitherInk.x, fg), shade);
    fragColor = vec4(mix(bg, ink, cover), 1.0);
}
