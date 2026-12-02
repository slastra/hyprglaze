# Probe for dither: the halo at rest round the focused window, focus moved
# to the other window with a run of grabs while the layers fly, the
# focused window resized, and the cursor brought up to the halo.
#
#   HG_BMODE=2560x1440 scripts/hypr-harness.sh scripts/dither.probe.sh
#
# HG_MUSIC=true HG_SINK=<null sink> lets it hear a track played into that
# sink (see voltaic.probe.sh). HG_SHOTS (6) grabs of the flight, HG_GAP
# (0.12s) apart; HG_THEME the theme; HG_SIZE, HG_DOT, HG_REACH, HG_SPEED,
# HG_CHAOS, HG_RAGGED, HG_LOBE, HG_ROUND, HG_FROM and HG_TO the [dither]
# knobs.
# Produces $OUT/shots/dither-*.png.

# Screenshots only, so hidden (15fps) is fine; HG_SHOW=1 to watch it.
[ -n "${HG_SHOW:-}" ] && show_harness
mkdir -p "$OUT/ccfg/hypr"
cat > "$OUT/ccfg/hypr/hyprglaze.toml" <<TOML
effect = "dither"
theme  = "${HG_THEME:-Rosé Pine}"
[transition]
duration = 0.0
fade_in = 0.0
[cursor]
smoothing = 0.001
[dither]
music = ${HG_MUSIC:-false}
size = ${HG_SIZE:-1.0}
dot = ${HG_DOT:-0.5}
reach = ${HG_REACH:-1.0}
speed = ${HG_SPEED:-1.0}
chaos = ${HG_CHAOS:-1.0}
ragged = ${HG_RAGGED:-1.0}
lobe = ${HG_LOBE:-1.0}
round = ${HG_ROUND:-0.0}
from = ${HG_FROM:-5}
to = ${HG_TO:-4}
TOML
[ -n "${HG_SINK:-}" ] && echo "sink = \"$HG_SINK\"" >> "$OUT/ccfg/hypr/hyprglaze.toml"
[ -f "$HOME/.config/hyprglaze/themes.json" ] && mkdir -p "$OUT/ccfg/hyprglaze" &&
    cp "$HOME/.config/hyprglaze/themes.json" "$OUT/ccfg/hyprglaze/"

place fx-a 11 ${HG_AX:-300} ${HG_AY:-260} 620 440
place fx-b 11 ${HG_BX:-1500} ${HG_BY:-800} 520 380
start_effect "$MON_B" fx dither "$OUT/ccfg"
C_PID=$EFFECT_PID
move_cursor $((BX + 40)) $((BY + 40)) || true
sleep 3
grab dither-rest "$MON_B"

# Focus moves from the second window to the first, and the layers fly.
ADDR_A=$(hcj clients | jq -r '.[]|select(.class=="fx-a")|.address')
ADDR_B=$(hcj clients | jq -r '.[]|select(.class=="fx-b")|.address')
E "hl.dispatch(hl.dsp.focus({ window = 'address:$ADDR_A' }))" >/dev/null
for i in $(seq 1 "${HG_SHOTS:-6}"); do
    sleep "${HG_GAP:-0.12}"
    grab "dither-fly-$(printf %02d "$i")" "$MON_B"
done
sleep 2; grab dither-landed "$MON_B"

# The focused window grows, which shakes the halo loose, and it gathers
# round the window again.
E "hl.dispatch(hl.dsp.window.resize({ x = 780, y = 520, relative = false }))" >/dev/null
sleep 0.15; grab dither-resizing "$MON_B"
sleep 0.25; grab dither-resizing-2 "$MON_B"
sleep 2; grab dither-resized "$MON_B"

# And is moved, the same.
E "hl.dispatch(hl.dsp.window.move({ x = $((BX + ${HG_AX:-300} + 500)), y = $((BY + ${HG_AY:-260} + 240)), relative = false }))" >/dev/null
sleep 0.15; grab dither-moving "$MON_B"
sleep 0.25; grab dither-moving-2 "$MON_B"
sleep 2; grab dither-moved "$MON_B"
E "hl.dispatch(hl.dsp.window.move({ x = $((BX + ${HG_AX:-300} - 80)), y = $((BY + ${HG_AY:-260} - 40)), relative = false }))" >/dev/null
sleep 2

# The cursor against the halo swells the dots it is over.
move_cursor $((BX + ${HG_AX:-300} - 60)) $((BY + ${HG_AY:-260} + 200)) || true
sleep 0.6; grab dither-cursor "$MON_B"

# And back again, twice over, faster than the layers can land.
E "hl.dispatch(hl.dsp.focus({ window = 'address:$ADDR_B' }))" >/dev/null; sleep 0.3
E "hl.dispatch(hl.dsp.focus({ window = 'address:$ADDR_A' }))" >/dev/null; sleep 0.3
E "hl.dispatch(hl.dsp.focus({ window = 'address:$ADDR_B' }))" >/dev/null; sleep 0.25
grab dither-hopping "$MON_B"
sleep 2.5; grab dither-hopped "$MON_B"

echo "  cpu=$(ps -o %cpu= -p $C_PID)%"
expect "kill -0 $C_PID" "daemon still running"
expect "! grep -qiE 'error|panic' $OUT/hyprglaze-fx.log" "no errors in the daemon log"
