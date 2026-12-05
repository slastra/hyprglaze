# Probe for snow: two windows left out in it until their tops are white,
# then everything that takes snow off again: a window shaken (its snow is
# thrown off), a window thrown about (its snow streams off as powder), a cursor flick across a cap, a window
# closing (what it held breaks into clumps), and a workspace round-trip
# (the snow slides off with its window and it comes back bare).
#
#   HG_BMODE=2560x1440 scripts/hypr-harness.sh scripts/snow.probe.sh
#
# HG_GROW (30s) is how long it snows before the first transition, at
# HG_RATE (8) times the normal rate so that it is worth looking at.
# HG_ROUND (8) and HG_BORDER (1) are Hyprland's corner rounding and border.
# HG_THEME the theme; HG_AMOUNT, HG_WIND, HG_DEPTH, HG_SIZE, HG_CRYSTALS
# the [snow] knobs.
# Produces $OUT/shots/snow-*.png.

# Screenshots only, so hidden (15fps) is fine; HG_SHOW=1 to watch it.
[ -n "${HG_SHOW:-}" ] && show_harness
mkdir -p "$OUT/ccfg/hypr"
cat > "$OUT/ccfg/hypr/hyprglaze.toml" <<TOML
effect = "snow"
theme  = "${HG_THEME:-Rosé Pine}"
[transition]
duration = 0.0
fade_in = 0.0
[cursor]
smoothing = 0.001
[snow]
music = false
rate = ${HG_RATE:-8}
amount = ${HG_AMOUNT:-1.0}
wind = ${HG_WIND:-1.0}
depth = ${HG_DEPTH:-1.0}
size = ${HG_SIZE:-1.0}
crystals = ${HG_CRYSTALS:-0.3}
TOML

# Rounded corners with a border, as most desktops have them: the snow
# rests on the outline and runs off the steep end of each corner.
E "hl.config({ decoration = { rounding = ${HG_ROUND:-8} }, general = { border_size = ${HG_BORDER:-1} } })" >/dev/null
place snow-a 11 200 420 700 420
place snow-b 11 1050 650 420 380
start_effect "$MON_B" snow snow "$OUT/ccfg"
S_PID=$EFFECT_PID
move_cursor $((BX + 60)) $((BY + 60)) || true

burst() {   # PREFIX N
    local k
    for k in $(seq 1 "$2"); do grab "$1-$k" "$MON_B"; done
}

sleep 3; grab snow-start "$MON_B"
sleep "${HG_GROW:-30}"; grab snow-grown "$MON_B"

# B (focused) shaken: quick moves either way throw its snow off.
for k in 1 2 3 4 5 6; do
    E "hl.dispatch(hl.dsp.window.move({ x = $((BX + 1050 + (k % 2) * 90)), y = $((BY + 650)), relative = false }))" >/dev/null
    sleep 0.08
done
burst snow-shaken 3
E "hl.dispatch(hl.dsp.window.move({ x = $((BX + 1050)), y = $((BY + 650)), relative = false }))" >/dev/null
sleep 6; grab snow-regrown "$MON_B"

# B (focused) thrown back and forth: its cap streams off behind it.
for x in 650 1050 650 1050; do
    E "hl.dispatch(hl.dsp.window.move({ x = $((BX + x)), y = $((BY + 650)), relative = false }))" >/dev/null
    grab "snow-throw-$x-$RANDOM" "$MON_B"
done
burst snow-thrown 3
sleep 4; grab snow-after-throw "$MON_B"

# A cursor flick right across A's cap.
for x in 150 350 550 750 950; do move_cursor $((BX + x)) $((BY + 400)) || true; done
burst snow-flick 2

# A closes: what it held breaks into clumps that fall, shedding powder.
kill "${CLIENT_PIDS[0]}"
burst snow-close 5
sleep 4; grab snow-closed "$MON_B"

# Workspace round-trip: B slides off with its snow, following Hyprland's
# own slide, and comes back bare.
sleep 2; grab snow-before-away "$MON_B"
E "hl.dispatch(hl.dsp.focus({ workspace = 12 }))" >/dev/null
burst snow-sliding 4
sleep 2; grab snow-away "$MON_B"
E "hl.dispatch(hl.dsp.focus({ workspace = 11 }))" >/dev/null
burst snow-returning 4
sleep 1.5; grab snow-back "$MON_B"


echo "  cpu=$(ps -o %cpu= -p $S_PID)%"
expect "kill -0 $S_PID" "daemon still running"
expect "! grep -qiE 'error|panic' $OUT/hyprglaze-snow.log" "no errors in the daemon log"
