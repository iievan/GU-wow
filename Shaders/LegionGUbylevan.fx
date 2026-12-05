/*
 * LegionGUbylevan.fx for ReShade 6.8 (Direct3D 11)
 * GU-WOW by levan, based on comfyatmosphere by aloofbit, GPL-3.0 with additional terms under section 7 (NOTICE.txt), modified in 2026. ReShade is not included.
 * Made for the Tauri World of Warcraft client: Legion 7.3.5, build 26972, Wow-64.exe.
 *
 * Two techniques in one self-contained file (no #include, no shader pack needed):
 *   LegionGUFog   thicker fog from the depth buffer, like the original's. Its dial is "Густота тумана"
 *              (FogThickness, squared by FogDial so the slider feels even): a haze already at the camera and
 *              a climb with distance to a solid wall, both growing with the dial. "Дальность тумана"
 *              (FogDistance) moves the wall nearer or farther. Far land stays nine tenths under the fog, a
 *              little more for the farthest ranges, so distant ranges keep a hint of their relief. The colour is the engine's fog as seen on the
 *              horizon away from the sun, on the far land or on the sky in view, lit at least like the sky
 *              around it, so the distance dissolves into a pale, bright haze of the zone's colour. Toward the
 *              sun the haze is brighter and warmer (the sun comes from LegionGURays). In the open the haze at the
 *              camera is weaker, so the ground at the player's feet keeps its colour. Without depth it is off
 *              and the frame passes through untouched.
 *   LegionGURays  sun shafts as light in hazy air: a radial blur of the bright sky toward the sun (GPU Gems 3,
 *              chapter 13) with the brightness threshold easing after the scene. The bright sky is averaged
 *              by area on a small light buffer and blurred in angle around the sun, so only broad beams
 *              survive and nothing crawls when the camera turns. The light is scaled by the air in front of
 *              each pixel and added as a screen blend: the ground at the player's feet has little air in
 *              front of it and gets little light. Works from brightness alone; depth keeps snow and water
 *              from casting and gives the air.
 *
 * Origin and licence:
 *   Derived from comfyatmosphere by aloofbit, https://github.com/aloofbit/comfyatmosphere (commit bf9740c),
 *   a Direct3D 9 hook for the WoW 1.12 client, licensed GPL-3.0. The fog dial (haze at the camera, the
 *   gentler climb, the colour formula with desaturate, darken and tint) and the rays pipeline (peak easing,
 *   mask, three radial blur passes with growing stride, fading the shafts out in the open) follow its
 *   sources, and the mask and blur shader code is adapted from its rays.cpp. This file is therefore licensed
 *   under the GNU General Public License, version 3 (see LICENSE next to this pack).
 *
 * What does not carry over, because an effect only sees the finished frame and the depth buffer:
 *   - Engine fog control (FOGSTART, FOGEND, FOGCOLOR and the c30 constant of the M2 shaders). The fog here is
 *     a post-process layer on top of the engine's own fog, which stays where the engine puts it.
 *   - The sun taken from the sky draw or from a fixed world direction, and maxAngle and viewFalloff. They need
 *     the camera. Instead, Auto finds the visible sun as the densest, almost white patch of sky and falls back
 *     to the pinned "12 o'clock" point at reduced strength (the original's rays weakened when the camera
 *     looked away from the sun). Auto needs depth to tell the sky; without it Auto is the pinned mode.
 *   - The engine's fog colour. Auto estimates it from the sky right above far land, which WoW paints in its
 *     fog colour, and falls back to the farthest, brightest land and then to the frame's average.
 *   - Volumetric light and the sun shadow map. They replay the frame's draws from the sun.
 *   - Cloud removal. An effect cannot skip a draw.
 *   - Drawing between the world and the UI. ReShade runs at Present, so the UI gets fog and rays too, unless
 *     LEGIONGU_UI_MASK is turned on. The shipped Textures/LegionGUMask.png covers the standard Legion layout.
 *
 * Player controls: the overlay shows only the category "Атмосфера" (fog density, fog distance, ray strength)
 * and the closed category "Проверка установки" (debug view and depth type). Every other setting is hidden,
 * keeps its tuned default and still loads from the preset.
 *
 * Toggle keys: Shift+F11 fog, Ctrl+F11 rays, Alt+F11 the night of LegionGUNightsbylevan.fx (stored in the shipped preset LegionGUbylevan.ini). F11 switches
 * the whole mod: that is ReShade's own effect toggle key, which a preset cannot carry. It is set once in
 * ReShade.ini, [INPUT] KeyEffects=122,0,0,0, or on the overlay's Settings tab. The keys do not collide while
 * ReShade's ForceShortcutModifiers is on (the default): then F11 fires only without Ctrl, Shift or Alt.
 */

// Settings that need a recompile. ReShade lists them under "Preprocessor definitions" of this effect.

// 1 = the Lite build (GU-WOW-Lite.exe sets it): the same look for less heat. The rays read a quarter of the frame,
// the fog and the ground mist read depth at two points of a pixel instead of four and one instead of two, the
// shadows in crevices take 12 samples instead of 24, the unused motion blur pass is not run. The night, the lights
// and the shape of the rays are untouched.
#ifndef LEGIONGU_LITE
	#define LEGIONGU_LITE 0
#endif
#if LEGIONGU_LITE
	#undef LEGIONGU_RAYS_DOWNSCALE
	#define LEGIONGU_RAYS_DOWNSCALE 4
#endif

// The rays work at 1/N resolution per axis: 2 = half (as the original), 4 = quarter (cheaper). Whole numbers
// 2..8. Even values average every pixel of their block; odd values above 2 read only part of it. 1 is not
// offered: the light buffer has a fixed size, so full resolution gives no sharper shafts, and without the
// averaging thin bright gaps between leaves pass for the sun.
#ifndef LEGIONGU_RAYS_DOWNSCALE
	#define LEGIONGU_RAYS_DOWNSCALE 2
#endif
#if LEGIONGU_RAYS_DOWNSCALE < 2 || LEGIONGU_RAYS_DOWNSCALE > 8
	#error "LEGIONGU_RAYS_DOWNSCALE must be a whole number from 2 to 8"
#endif

// Direct3D 9 (shader model 3) allows 4096 instructions per shader: the unrolled grids of the fog state and the
// sun search went past that and the pass was refused, so there these loops stay loops.
#if __RENDERER__ < 0xa000
	#define LEGIONGU_UNROLL [loop]
#else
	#define LEGIONGU_UNROLL [unroll]
#endif

// 1 = load Textures/LegionGUMask.png. White means "UI here", black means "world": no fog is drawn on white, and
// white pixels cast no rays. The light of the rays itself falls on the UI too, so the glow around the sun has
// no edge where a mask area begins. The shipped mask is soft and fits the standard Legion layout at 21:9: the
// bars at the bottom centre, the chat, the frames at the top left, the minimap and one row of buffs at the top
// right, each with a soft edge of 0.04 screen heights. A fifth of the fog stays on the bars, the frames, the
// minimap and the buffs. The chat is masked only by a little under half: the world shows through it, and a
// stronger mask left a patch of clearer ground there in open views. Check it with the view "Сколько тумана":
// the UI is dark there. On by default (the lead's decision, round 3). The sun finder reads the frame without
// the mask, so a sun under or next to a masked corner is found as with 0 (round 3 lost it there, and with it
// the rays and the sunlit side of the fog). Outside the painted areas the fog is the same as with 0; the rays
// may differ slightly, because masked pixels cast no rays. 0 turns the mask off, for another layout or another
// aspect ratio (see the README: the mask is stretched to the screen).
#ifndef LEGIONGU_UI_MASK
	#define LEGIONGU_UI_MASK 1
#endif

// The global depth input settings of ReShade.fxh, honoured the same way. RESHADE_DEPTH_INPUT_IS_REVERSED is
// not used: the "Depth type" setting of this effect replaces it and can detect the type by itself.
#ifndef RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN
	#define RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN 0
#endif
#ifndef RESHADE_DEPTH_INPUT_IS_MIRRORED
	#define RESHADE_DEPTH_INPUT_IS_MIRRORED 0
#endif
#ifndef RESHADE_DEPTH_INPUT_IS_LOGARITHMIC
	#define RESHADE_DEPTH_INPUT_IS_LOGARITHMIC 0
#endif
#ifndef RESHADE_DEPTH_MULTIPLIER
	#define RESHADE_DEPTH_MULTIPLIER 1
#endif
#ifndef RESHADE_DEPTH_INPUT_Y_SCALE
	#define RESHADE_DEPTH_INPUT_Y_SCALE 1
#endif
#ifndef RESHADE_DEPTH_INPUT_X_SCALE
	#define RESHADE_DEPTH_INPUT_X_SCALE 1
#endif
#ifndef RESHADE_DEPTH_INPUT_Y_OFFSET
	#define RESHADE_DEPTH_INPUT_Y_OFFSET 0
#endif
#ifndef RESHADE_DEPTH_INPUT_Y_PIXEL_OFFSET
	#define RESHADE_DEPTH_INPUT_Y_PIXEL_OFFSET 0
#endif
#ifndef RESHADE_DEPTH_INPUT_X_OFFSET
	#define RESHADE_DEPTH_INPUT_X_OFFSET 0
#endif
#ifndef RESHADE_DEPTH_INPUT_X_PIXEL_OFFSET
	#define RESHADE_DEPTH_INPUT_X_PIXEL_OFFSET 0
#endif

// Size of the downsampled scene the rays work on.
#define LEGIONGU_SCENE_W (BUFFER_WIDTH / LEGIONGU_RAYS_DOWNSCALE)
#define LEGIONGU_SCENE_H (BUFFER_HEIGHT / LEGIONGU_RAYS_DOWNSCALE)

// The light buffer (source, softening, radial blur, arc blur) has a fixed number of rows at any resolution, so
// the shafts have the same shape at 720p and at 1440p and the blur costs the same.
#define LEGIONGU_LIGHT_H 270  // 180 until 1.6.5: the quality build draws the shafts half again finer
#define LEGIONGU_LIGHT_W (LEGIONGU_LIGHT_H * BUFFER_WIDTH / BUFFER_HEIGHT)
// Scene texels per light texel and axis, at most 4 point taps per axis.
#if (BUFFER_HEIGHT / (LEGIONGU_LIGHT_H * LEGIONGU_RAYS_DOWNSCALE)) >= 4
	#define LEGIONGU_SRC_TAPS 4
#elif (BUFFER_HEIGHT / (LEGIONGU_LIGHT_H * LEGIONGU_RAYS_DOWNSCALE)) >= 1
	#define LEGIONGU_SRC_TAPS (BUFFER_HEIGHT / (LEGIONGU_LIGHT_H * LEGIONGU_RAYS_DOWNSCALE))
#else
	#define LEGIONGU_SRC_TAPS 1
#endif

// Taps per axis of the downsample. A bilinear colour tap averages 2 x 2 pixels, so N / 2 of them cover a
// block of N x N. The sky share takes single depth taps, at most 4 x 4.
#define LEGIONGU_COLOUR_TAPS (LEGIONGU_RAYS_DOWNSCALE / 2)
#if LEGIONGU_RAYS_DOWNSCALE >= 4
	#define LEGIONGU_SKY_TAPS 4
#else
	#define LEGIONGU_SKY_TAPS LEGIONGU_RAYS_DOWNSCALE
#endif

// ---------------------------------------------------------------------------------------------------
// The in-game panel (the GU-WOW addon, folder LegionGU: Interface > AddOns > GU-WOW, or /gu). The addon paints a strip of
// coded cells in the top left corner; LegionGUBridge (in LegionGUbylevan.fx) reads it after the interface is
// drawn and keeps the values in LegionGUCtlTex. Both effect files declare the texture with the same name, so
// ReShade shares it, and the effects read it on the next frame. Without the addon, or two seconds after the
// strip was last seen, every setting falls back to its ReShade slider.
// Texel 0: x = 1 while the panel is live, y = seconds since the strip was last read, z = 1 if read this frame.
// Texels 1 to 17: the settings and what the game tells, 0..1, in the order of LEGIONGU_CTL_* below.
// ---------------------------------------------------------------------------------------------------

#define LEGIONGU_CTL_FLAGS 1     // 1 the whole mod, 2 fog, 4 rays, 8 night and lights, 16 weather mood, 32 eye adaptation
#define LEGIONGU_CTL_FOG 2
#define LEGIONGU_CTL_REACH 3
#define LEGIONGU_CTL_MIST 4
#define LEGIONGU_CTL_RAYS 5
#define LEGIONGU_CTL_NIGHT 6
#define LEGIONGU_CTL_GLOW 7
#define LEGIONGU_CTL_CAVE 8
#define LEGIONGU_CTL_SHARP 9
#define LEGIONGU_CTL_GRADE 10
#define LEGIONGU_CTL_VIGNETTE 11
#define LEGIONGU_CTL_MIST_DENSITY 12
#define LEGIONGU_CTL_STATE 13    // from the game: 1 live, 2 indoors, 4 flying, 8 photo mode, 16 wet ground on, 32 world map open
#define LEGIONGU_CTL_TIME 14     // the game's time of day, 0..1 for 0..24 hours
#define LEGIONGU_CTL_NIGHT_DEPTH 15
#define LEGIONGU_CTL_AO 16
#define LEGIONGU_CTL_STYLE 17    // the colour style 0..7, plus 8 for the cinema frame in photo mode
#define LEGIONGU_CTL_GRAIN 18    // film grain
#define LEGIONGU_CTL_PHOTO_BLUR 19 // the photo mode blur
#define LEGIONGU_CTL_EXTRA 20    // 1 heat haze, 2 a hot zone (desert, fire), 4 cinema HDR, 8 bokeh in photo mode
#define LEGIONGU_CTL_HAZE 21     // heat haze strength, 50 the look of 1.5.4
#define LEGIONGU_CTL_HDR 22      // cinema HDR strength, 50 the look of 1.5.4
#define LEGIONGU_CTL_FACING 23   // the player's facing, 0..1 for a full turn counterclockwise from north
#define LEGIONGU_CTL_MIST_HIGH 24 // how much of the low mist stays seen from above, 1.6.0
#define LEGIONGU_CTL_RAY_DEF 25  // ray definition: 0 a soft glow, 1 separate wide beams
#define LEGIONGU_CTL_MIST_FLOW 26 // the drift of the ground mist, 0 still, 1.6.8
#define LEGIONGU_CTL_BRIGHT 27   // brightness, 50 the game's own picture, 1.7.0
#define LEGIONGU_CTL_CONTRAST 28 // contrast, 50 neutral
#define LEGIONGU_CTL_SAT 29      // colour saturation, 50 neutral
#define LEGIONGU_CTL_WARMTH 30   // white balance, 50 neutral, lower cold, higher warm
#define LEGIONGU_CTL_RAYS_OPEN 31 // rays in the open, percent of the full strength; the old fixed cut was 22, 1.7.1
#define LEGIONGU_CTL_RAYS_REACH 32 // ray length, 50 neutral
#define LEGIONGU_CTL_SUN_GLOW 33 // the sun's glow in the fog, 50 neutral, 0 off, 100 double
#define LEGIONGU_CTL_MIST_NEAR 34 // reserved: the mist at the feet, taken out in 2.0 until it is done right
#define LEGIONGU_CTL_CHAT_L 35   // the chat window in uv, for the heat haze to leave alone (beta-1.0)
#define LEGIONGU_CTL_CHAT_T 36
#define LEGIONGU_CTL_CHAT_R 37
#define LEGIONGU_CTL_CHAT_B 38
#define LEGIONGU_CTL_LIGHT_THR 39 // which bright spots count as a light at night, 50 as before (1.7.3)
#define LEGIONGU_CTL_LIGHT_R 40  // how far a light's glow spreads, 50 as before (1.7.3)
#define LEGIONGU_CTL_MOTION_BLUR 41 // the smear along a camera turn, 0 off (1.7.3)
#define LEGIONGU_CTL_PLAY_BLUR 42 // the far land softly blurred in normal play, 0 off (1.7.3)
#define LEGIONGU_CTL_GI 43       // the light bounced off nearby surfaces, 0 off (15.11.2026)
#define LEGIONGU_CTL_MOON_TINT 44 // the moonlight tint, 50 the look of 27.11 (27.11.2026)
#define LEGIONGU_CTL_STARS 45    // the stars and the moon against the darkened sky, 0 as the night curve leaves them
#define LEGIONGU_CTL_FOG_MORNING 46 // «Утренний туман»: thicker fog at dawn and dusk, 0 off (05.12.2026)
#define LEGIONGU_CTL_NIGHT_MIST 47 // the moonlit mist, 50 the old fixed half
#define LEGIONGU_CTL_FLICKER 48  // the firelight flickers, 0 steady
#define LEGIONGU_CTL_NIGHT_EYE 49 // night vision: soft dark corners and grain in the dark, 0 off
#define LEGIONGU_CTL_FOG_VALLEY 50 // «Туман в долинах»: the far fog lies low, peaks stand over it, 0 off (05.12.2026)
#define LEGIONGU_CTL_FOG_PATCHES 51 // «Клочья тумана»: uneven fog, thicker here, thinner there, 0 even (05.12.2026)
#define LEGIONGU_CTL_CELL 4      // pixels per cell side
#define LEGIONGU_CTL_CELLS 107   // black, white, the signature, two cells per setting, two for the checksum
#if __RENDERER__ < 0xa000
// Direct3D 9 (1.12, 3.3.5): the addons lay a cell out as 3 interface units, and the screen is 768 units high
// whatever its pixels, so a cell is BUFFER_HEIGHT / 256 pixels. The addons cannot know the pixels of a maximized
// window (the title bar and the taskbar take their share): a strip of 4 pixels for a guessed height drifted off the
// cells there, and the effects never started.
#define LEGIONGU_CTL_PITCH (float(BUFFER_HEIGHT) / 256.0)
#endif

// 1: the effects run only while the addon's strip is seen, that is in the game world. The login and character screens
// and the loading screens have their own scenes the effects are not made for. The installer sets 0 for clients
// without the addon (Classic 1.12, TBC 2.4.3).
#ifndef LEGIONGU_NEED_PANEL
#define LEGIONGU_NEED_PANEL 1
#endif

texture2D LegionGUCtlTex { Width = 52; Height = 1; Format = RGBA32F; };
sampler2D LegionGUCtl { Texture = LegionGUCtlTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

// The camera's motion this frame, shared between the effect files like the strip: xy = how far the picture
// moved on screen (uv), z = the confidence 0..1, w = the frame it was written in (see LegionGUFog).
texture2D LegionGUMotionTex { Width = 1; Height = 1; Format = RGBA32F; };
sampler2D LegionGUMotionS { Texture = LegionGUMotionTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

// The camera's motion eased over a few frames, for the motion blur (see MotionSmoothPS): xy = the shift in uv,
// w = the frame it was written in.
texture2D LegionGUMoSmoothTex { Width = 1; Height = 1; Format = RGBA32F; };
sampler2D LegionGUMoSmoothS { Texture = LegionGUMoSmoothTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

// The addon paints a second strip row with the rectangles of the interface on screen (see BridgeUIReadPS), the
// bridge draws them into LegionGUUITex at a quarter of the screen, and every effect leaves those pixels as they
// are, like the strip's. Direct3D 9 (the 1.12 to 3.3.5 clients) has no REST, so the effects always run over the
// drawn interface. On Direct3D 11 REST starts them before the interface in most frames and misses in some, and then
// the blur of distance and of motion smeared the panels with the world (Legion, 29.09). Both effect files declare
// the textures with the same names, so ReShade shares them.
#define LEGIONGU_UI_RECTS 20
#define LEGIONGU_UI_CELLS 243    // the signature, three cells per coordinate 0..511, two for the checksum

// Rectangle i in texel i (left, top, right, bottom in uv), texel LEGIONGU_UI_RECTS: x = 1 if the row was read,
// y = the frame the bridge read it in.
texture2D LegionGUUIRectTex { Width = LEGIONGU_UI_RECTS + 1; Height = 1; Format = RGBA32F; };
sampler2D LegionGUUIRect { Texture = LegionGUUIRectTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };
texture2D LegionGUUITex { Width = BUFFER_WIDTH / 4; Height = BUFFER_HEIGHT / 4; Format = R8; };
sampler2D LegionGUUI { Texture = LegionGUUITex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };
uniform uint LegionGUFrame < source = "framecount"; >;

// Direct3D 9: raised by the GU-WOW module while it runs the effects under the interface (before the first window is
// drawn). The windows are not on screen yet, so the effects cover their rectangles too: the see-through chat and
// frames kept a clear box of the bare world in the fog under water and in caves (30.09). The source is one ReShade
// does not know, so the value stays with the module and the preset never saves it.
uniform bool LegionGUUnderUI < source = "guwow_under_ui"; > = false;

// Whether LegionGUBridge has run this frame, that is the strip is read and covered and the interface drawn.
bool LegionGUBridgeDone()
{
	return abs(tex2Dfetch(LegionGUUIRect, int2(LEGIONGU_UI_RECTS, 0)).y - float(LegionGUFrame % 8388608u)) <= 0.5;
}

// 1 on the interface, 0 on the world. Direct3D 11: only once the bridge has run this frame. Before it (REST caught
// the start of the interface) the effects run on the bare world, and a kept rectangle would stay a clear patch
// behind the see-through quest tracker. Direct3D 9: 0 while the module runs the effects under the interface, for
// the same reason.
float LegionGUUIAt(float2 uv)
{
#if __RENDERER__ >= 0xa000
	if (!LegionGUBridgeDone())
		return 0.0;
#else
	if (LegionGUUnderUI)
		return 0.0;
#endif
	return tex2Dlod(LegionGUUI, float4(uv, 0.0, 0.0)).x;
}

// The strip's corner. Every effect leaves these pixels as they are, so the strip reaches LegionGUBridge unchanged
// whatever runs before it.
bool LegionGUInStrip(float2 p)
{
#if __RENDERER__ < 0xa000
	// Direct3D 9: the interface only. The strip needs no guard here: with the glow the effects run before the
	// interface draws it, without the glow LegionGUBridge stands first and has covered it already. A guarded corner
	// stayed a band of the bare game over the covered strip, and on 3.3.5, with no second row, under it (29.09).
	return LegionGUUIAt(p * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT)) > 0.5;
#else
	// Direct3D 11: the interface once the bridge has drawn its mask. Until then, row 0 and row 1 stay untouched while
	// the addon paints them for the bridge. REST normally runs the effects under the interface. If it misses a frame,
	// every pixel of an open window stays exactly as the game composited it; depth from the world cannot draw fog,
	// shadows or distant silhouettes over the window (01.10). Row 1 starts at its own four pixels, so its guarded top
	// does not stand over the uncovered end of row 0 as a bright line (30.09).
	if (LegionGUBridgeDone())
		return LegionGUUIAt(p * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT)) > 0.5;
	return (p.x < float(LEGIONGU_CTL_CELLS * LEGIONGU_CTL_CELL) && p.y < float(LEGIONGU_CTL_CELL))
		|| (p.x < float(LEGIONGU_UI_CELLS * LEGIONGU_CTL_CELL) && p.y >= float(LEGIONGU_CTL_CELL) && p.y < float(2 * LEGIONGU_CTL_CELL)
			&& tex2Dfetch(LegionGUUIRect, int2(LEGIONGU_UI_RECTS, 0)).x > 0.5);
#endif
}

bool LegionGUPanel()
{
	return tex2Dfetch(LegionGUCtl, int2(0, 0)).x > 0.5;
}

// A player setting 0..100: the panel's value while it is live, else the ReShade slider.
float LegionGUValue(int i, float slider)
{
	return LegionGUPanel() ? tex2Dfetch(LegionGUCtl, int2(i, 0)).x * 100.0 : slider;
}

#if __RENDERER__ < 0xa000
// Direct3D 9 (shader model 3, the 1.12 to 3.3.5 clients) has no integer bit operations: a bit of a cell's
// value 0..63 is read with float maths.
bool LegionGUBit(float cell, float bit)
{
	return floor(floor(tex2Dfetch(LegionGUCtl, int2(cell, 0)).x * 63.0 + 0.5) / bit) % 2.0 >= 1.0;
}
#endif

// A part switched on in the panel: the whole mod and the part. Without the panel the technique's own switch
// (its ReShade checkbox and hotkey) decides, so this is true, unless LEGIONGU_NEED_PANEL asks for the addon.
bool LegionGUOn(uint bit)
{
	if (!LegionGUPanel())
		return LEGIONGU_NEED_PANEL == 0;
	// With the world map open (state bit 32) everything is off: part of the map was drawn before REST started the
	// effects, and the night darkened it along the hidden land behind it.
#if __RENDERER__ < 0xa000
	return !LegionGUBit(LEGIONGU_CTL_STATE, 32.0) && LegionGUBit(LEGIONGU_CTL_FLAGS, 1.0) && LegionGUBit(LEGIONGU_CTL_FLAGS, float(bit));
#else
	if ((uint(tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_STATE, 0)).x * 63.0 + 0.5) & 32u) != 0u)
		return false;
	uint f = uint(tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_FLAGS, 0)).x * 63.0 + 0.5);
	return (f & 1u) != 0u && (f & bit) != 0u;
#endif
}

// A part with a ReShade checkbox of its own: the panel while it is live, else the checkbox.
bool LegionGUFlag(uint bit, bool checkbox)
{
	return LegionGUPanel() ? LegionGUOn(bit) : checkbox;
}

// What the game tells (see LEGIONGU_CTL_STATE); false without the panel.
bool LegionGUState(uint bit)
{
	if (!LegionGUPanel())
		return false;
#if __RENDERER__ < 0xa000
	return LegionGUBit(LEGIONGU_CTL_STATE, float(bit));
#else
	uint s = uint(tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_STATE, 0)).x * 63.0 + 0.5);
	return (s & bit) != 0u;
#endif
}

// The game's time of day in hours, while LegionGUState(1u).
float LegionGUHour()
{
	return tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_TIME, 0)).x * 24.0;
}

// The raw style value 0..63 from the panel (see LEGIONGU_CTL_STYLE), -1 without it.
int LegionGUStyleValue()
{
	return LegionGUPanel() ? int(tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_STYLE, 0)).x * 63.0 + 0.5) : -1;
}

// A switch carried in the style cell (8 the cinema frame, 16 the fire smoke, 32 the rain mist); without the panel
// the answer is noPanel.
bool LegionGUStyleBit(int bit, bool noPanel)
{
	int v = LegionGUStyleValue();
	return v < 0 ? noPanel : (v / bit) % 2 == 1;
}

// The depth check view (/gu check in the game chat, extra bit 16): the effects draw the depth instead of the
// picture, so a player sees in one look whether the depth works.
bool LegionGUCheckView()
{
#if __RENDERER__ < 0xa000
	return LegionGUPanel() && LegionGUBit(LEGIONGU_CTL_EXTRA, 16.0);
#else
	return LegionGUPanel() && (uint(tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_EXTRA, 0)).x * 63.0 + 0.5) & 16u) != 0u;
#endif
}

// The player's facing in radians, counterclockwise from north, quantised to a 64th of a turn; 0 without the panel.
float LegionGUFacingRad()
{
	return tex2Dfetch(LegionGUCtl, int2(LEGIONGU_CTL_FACING, 0)).x * 63.0 * (6.28318531 / 64.0);
}

// How much it is night by the game's clock, 0..1 (indoors too: the street is seen through the door): 21 to 5 o'clock with an hour of fade; 0 without the panel.
float LegionGUNight()
{
	if (!LegionGUState(1u))
		return 0.0;
	float h = LegionGUHour();
	return saturate(1.0 - smoothstep(4.5, 6.0, h) + smoothstep(20.0, 21.5, h));
}


namespace LegionGU
{
	// ---------------------------------------------------------------------------------------------------
	// Settings: the player controls. Only these three and the two install check combos below are shown.
	// Every other setting is hidden, keeps its tuned default and still loads from the preset.
	// ---------------------------------------------------------------------------------------------------

	// The original's dial. At the shipped 60, under trees: about 34% fog at 40 yards, 58% at 100, 89% at 250 and
	// 91% at 1500 (with the shipped reach, see FogAt); in the open 25%, 52%, 88%, 90%. More adds haze at the camera
	// and pulls the wall in. The slider is reshaped by FogDial, so equal steps give similar steps on screen.
	uniform float FogThickness <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Атмосфера";
		ui_label = "Густота тумана";
		ui_tooltip = "Насколько густой туман: 0 без тумана, 100 очень густой.";
	> = 60.0;

	// Moves the solid wall nearer or farther around the tuned FogReach, see FogNearness: 50 keeps it.
	uniform float FogDistance <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Атмосфера";
		ui_label = "Дальность тумана";
		ui_tooltip = "Где начинается сплошной туман: левее ближе, правее дальше.";
	> = 50.0;

	uniform float RaysStrength <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Атмосфера";
		ui_label = "Сила лучей";
		ui_tooltip = "Яркость солнечных лучей: 0 без лучей.";
	> = 100.0;

	uniform float MistAmount <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Атмосфера";
		ui_label = "Низовой туман";
		ui_tooltip = "Сколько дымки стелется по низинам, над водой и под кронами: выше слой и ближе к вам. 0 без неё.";
	> = 50.0;

	uniform float MistDensity <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Атмосфера";
		ui_label = "Плотность низового тумана";
		ui_tooltip = "Насколько плотная дымка у земли: 100 как вата, почти непрозрачная в низинах и под кронами.";
	> = 50.0;

	uniform float MistHighAmount <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Атмосфера";
		ui_label = "Туман с высоты";
		ui_tooltip = "Сколько стелющегося тумана видно сверху: с горы, с обрыва и с полёта.\n0: сверху воздух чистый. 100: туман лежит в низинах и под вами.";
	> = 50.0;

	uniform bool WetGround <
		ui_category = "Атмосфера";
		ui_label = "Мокрая земля в дождь";
		ui_tooltip = "В дождь и пасмурную погоду земля темнее и слегка блестит.";
	> = true;

	uniform float AOStrength <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Картинка";
		ui_label = "Тени в щелях";
		ui_tooltip = "Мягкие тени в щелях, под камнями и травой, у стен: предметы садятся на землю. 0 без них.";
	> = 35.0;

	uniform float GIStrength <
		ui_type = "slider"; ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
		ui_category = "Картинка";
		ui_label = "Отражённый свет";
		ui_tooltip = "Свет отражается от соседних поверхностей и окрашивает модели: от травы зеленоватый, от камня серый. 0 без него.";
	> = 50.0;

	uniform bool WeatherMood <
		ui_category = "Атмосфера";
		ui_label = "Погодное настроение";
		ui_tooltip = "В пасмурную погоду и в дождь цвет холоднее, дымка гуще, контраст мягче.";
	> = true;

	// ---------------------------------------------------------------------------------------------------
	// Settings: fog (hidden)
	// ---------------------------------------------------------------------------------------------------

	uniform float FogHaze <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 0.9; ui_step = 0.01;
		ui_category = "Туман";
		ui_label = "Дымка у камеры";
		ui_tooltip = "Сколько дымки в 9 ярдах от камеры при густоте около 77, где ручка тумана равна 1.\n"
		             "Ближе к камере дымка сходит на нет: свой персонаж и маунт не выцветают. В помещении её нет.\n"
		             "При густоте 60 её в 0.6 раза меньше.\n"
		             "На открытом месте, где виден горизонт, дымка в 2.5 раза слабее: трава у ног не выцветает.";
	> = 0.30;

	uniform float FogReach <
		hidden = true;
		ui_type = "slider"; ui_min = 20.0; ui_max = 3000.0; ui_step = 5.0; ui_units = " ярд";
		ui_category = "Туман";
		ui_label = "Сплошной туман с";
		ui_tooltip = "С этого расстояния туман почти сплошной при густоте около 77 и дальности 50.\n"
		             "При густоте 60 стена дальше в 1.3 раза.\n"
		             "За стеной земля закрыта туманом почти на девять десятых, самые дальние горы чуть сильнее.\n"
		             "Так дальние горы не сливаются в одно пятно.\n"
		             "Меньше: стена тумана ближе.\n"
		             "Родной туман игры остаётся под этим слоем. Работает только с глубиной.";
	> = 160.0;

	uniform float FogDesaturate <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Туман";
		ui_label = "Обесцвечивание";
		ui_tooltip = "Тянет цвет тумана к серому. Растёт вместе с густотой.";
	> = 0.15;

	uniform float FogDarken <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Туман";
		ui_label = "Затемнение";
		ui_tooltip = "Тянет цвет тумана к чёрному. Растёт вместе с густотой.\n"
		             "0: туман светлый, как небо у горизонта.";
	> = 0.0;

	uniform float3 FogTint <
		hidden = true;
		ui_type = "color";
		ui_category = "Туман";
		ui_label = "Оттенок";
		ui_tooltip = "Цвет, к которому тянет туман ручка «Сила оттенка». По умолчанию холодный сланцевый.";
	> = float3(0.352941, 0.392157, 0.439216);

	uniform float FogTintAmount <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Туман";
		ui_label = "Сила оттенка";
		ui_tooltip = "0: оттенок не используется. Растёт вместе с густотой.";
	> = 0.0;

	uniform float FogSky <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Туман";
		ui_label = "Туман на небе";
		ui_tooltip = "0: небо не трогается, как в оригинале.\n"
		             "Больше 0: небо тоже слегка тонет в тумане.";
	> = 0.0;

	uniform int FogColourMode <
		hidden = true;
		ui_type = "combo"; ui_items = "Авто, по кадру\0Вручную\0";
		ui_category = "Туман";
		ui_label = "Цвет тумана";
		ui_tooltip = "Авто: цвет берётся с неба у горизонта над дальней землёй и меняется плавно.\n"
		             "WoW красит там небо в цвет своего тумана.\n"
		             "Самый яркий горизонт у солнца я пропускаю: это свечение солнца, его туман добавляет сам.\n"
		             "Если горизонта не видно, цвет берётся с самой дальней и светлой земли.\n"
		             "Если и дальней земли почти нет, как в густом лесу, цвет берётся с видимого неба, наполовину обесцвеченного.\n"
		             "Если видно небо, туман не темнее трёх четвертей его яркости: днём воздух светлый и в лесу.\n"
		             "В помещении неба и дальней земли нет, и туман берёт тон самого кадра.\n"
		             "Вручную: цвет из поля ниже.\n"
		             "В обоих режимах туман к солнцу светлее и теплее. Солнце ищут лучи, без них этого нет.";
	> = 0;

	uniform float3 FogColourManual <
		hidden = true;
		ui_type = "color";
		ui_category = "Туман";
		ui_label = "Ручной цвет";
		ui_tooltip = "Работает в режиме «Вручную».\n"
		             "Обесцвечивание, затемнение и оттенок применяются и к нему.";
	> = float3(0.501961, 0.650980, 0.800000);

	uniform float FogSampleFrom <
		hidden = true;
		ui_type = "slider"; ui_min = 20.0; ui_max = 2000.0; ui_step = 5.0; ui_units = " ярд";
		ui_category = "Туман";
		ui_label = "Дальняя геометрия с";
		ui_tooltip = "Геометрия дальше этого расстояния считается дальней.\n"
		             "Небо прямо над ней я считаю горизонтом и беру с него цвет тумана.\n"
		             "Без горизонта цвет берётся с земли дальше четверти этого расстояния: туман игры её уже окрасил.";
	> = 250.0;

	uniform float FogColourAdapt <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1; ui_units = " с";
		ui_category = "Туман";
		ui_label = "Сглаживание цвета";
		ui_tooltip = "За сколько секунд автоцвет догоняет новую картинку.\n"
		             "Меньше: быстрее, но цвет может дёргаться при повороте камеры.";
	> = 2.0;

	// ---------------------------------------------------------------------------------------------------
	// Settings: rays (hidden). RaysStrength (with the player controls above) scales them: 100 gives
	// RaysMaxExposure. The rays live in the air: brighter on the far haze, weaker on near objects. In the open
	// only a soft glow is left, under leaves they run at full strength. Without depth leaves cannot be told
	// from text over the sky, and the soft glow is left.
	// ---------------------------------------------------------------------------------------------------

	uniform float RaysMaxExposure <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 20.0; ui_step = 0.1;
		ui_category = "Лучи";
		ui_label = "Яркость на 100";
		ui_tooltip = "Во сколько раз усилены лучи при силе 100.";
	> = 2.0;

	uniform float RaysRelThreshold <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 0.99; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Порог от самого яркого";
		ui_tooltip = "Пиксель даёт луч, если он не темнее этой доли от самого яркого места у солнца.\n"
		             "Так просветы неба в тёмном лесу тоже светят.\n"
		             "Меньше: светится больше.";
	> = 0.60;

	uniform float RaysThreshold <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 0.99; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Порог яркости";
		ui_tooltip = "Абсолютный минимум яркости.\n"
		             "Не даёт тусклым огням в тёмных сценах тянуть полосы.";
	> = 0.20;

	uniform float RaysRadius <
		hidden = true;
		ui_type = "slider"; ui_min = 0.05; ui_max = 10.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Радиус у солнца";
		ui_tooltip = "До какого расстояния от солнца пиксели ещё дают лучи. Меряется в высотах экрана.\n"
		             "Шире: яркие облака в стороне от солнца тоже начнут светить.";
	> = 0.5;

	uniform float RaysFalloff <
		hidden = true;
		ui_type = "slider"; ui_min = 0.25; ui_max = 8.0; ui_step = 0.05;
		ui_category = "Лучи";
		ui_label = "Спад к краю радиуса";
		ui_tooltip = "1: ровный спад.\n"
		             "2 и больше: лучи жмутся к солнцу.";
	> = 3.0;

	uniform float RaysLength <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Длина";
		ui_tooltip = "Длина луча как доля пути от пикселя до солнца.";
	> = 0.85;

	uniform float RaysMaxLength <
		hidden = true;
		ui_type = "slider"; ui_min = 0.05; ui_max = 3.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Предел длины";
		ui_tooltip = "Лучи не длиннее этого числа высот экрана.\n"
		             "Это важно, когда солнце далеко за краем.";
	> = 0.6;

	uniform float RaysParallel <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Параллельность";
		ui_tooltip = "0: лучи расходятся от солнца, как настоящие.\n"
		             "1: параллельные полосы в одну сторону, это стилизация.";
	> = 0.0;

	uniform float RaysAdaptTime <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.05; ui_units = " с";
		ui_category = "Лучи";
		ui_label = "Привыкание к свету";
		ui_tooltip = "За сколько секунд порог яркости догоняет сцену.\n"
		             "0: сразу, лучи будут мигать.";
	> = 0.5;

	uniform float RaysDecay <
		hidden = true;
		ui_type = "slider"; ui_min = 0.5; ui_max = 1.0; ui_step = 0.005;
		ui_category = "Лучи";
		ui_label = "Затухание вдоль луча";
		ui_tooltip = "Меньше: лучи короче и мягче.";
	> = 0.96;

	uniform float3 RaysColour <
		hidden = true;
		ui_type = "color";
		ui_category = "Лучи";
		ui_label = "Цвет света";
		ui_tooltip = "По умолчанию тёплый свет позднего утра.";
	> = float3(1.000000, 0.901961, 0.745098);

	uniform float RaysDefinition <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
		ui_category = "Лучи";
		ui_label = "Чёткость лучей";
		ui_tooltip = "0: мягкое свечение в дымке.\n"
		             "1: отдельные широкие лучи с тенью между ними.\n"
		             "Тонкие спицы я убираю при любом значении.\n"
		             "Чем чётче лучи, тем заметнее дрожат их края при повороте камеры.";
	> = 0.25;

	uniform bool RaysSkyOnly <
		hidden = true;
		ui_category = "Лучи";
		ui_label = "Лучи только от неба";
		ui_tooltip = "Лучи дают только пиксели неба по глубине.\n"
		             "Так не светятся снег, вода и блики на броне.\n"
		             "Без глубины настройка не действует.";
	> = true;

	uniform bool RaysNeedDepth <
		hidden = true;
		ui_category = "Лучи";
		ui_label = "Лучи только с глубиной";
		ui_tooltip = "Включить в сборке с аддонами, когда глубина работает.\n"
		             "Тогда лучи гаснут, если глубины нет или она пустая дольше секунды.\n"
		             "Обычно так бывает на экранах загрузки и в роликах.\n"
		             "Если игра держит там глубину прошлого кадра, лучи останутся.\n"
		             "Экраны входа и выбора персонажа в Legion это 3D-сцены с глубиной, лучи на них есть.\n"
		             "Чистое небо без земли в центре кадра тоже гасит лучи через секунду.\n"
		             "В обычной сборке не включать: там глубины нет, и лучи пропадут совсем.";
	> = true;

	uniform int SunMode <
		hidden = true;
		ui_type = "combo"; ui_items = "Авто\0Закреплено\0";
		ui_category = "Лучи";
		ui_label = "Солнце";
		ui_tooltip = "Авто: я ищу солнце как самое плотное яркое пятно неба. Для этого нужна глубина.\n"
		             "Если солнца нет на экране, лучи идут из точки ниже и слабее.\n"
		             "Без глубины «Авто» работает как «Закреплено».\n"
		             "Закреплено: лучи всегда идут из точки ниже, на полной силе.";
	> = 0;

	uniform float SunX <
		hidden = true;
		ui_type = "slider"; ui_min = -2.0; ui_max = 3.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Точка солнца X";
		ui_tooltip = "0: левый край экрана, 1: правый.";
	> = 0.5;

	uniform float SunY <
		hidden = true;
		ui_type = "slider"; ui_min = -3.0; ui_max = 2.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Точка солнца Y";
		ui_tooltip = "0: верхний край экрана, 1: нижний.\n"
		             "-0.30 это «12 часов» над краем: лучи падают сверху, как сквозь кроны.";
	> = -0.30;

	uniform float SunMinLuma <
		hidden = true;
		ui_type = "slider"; ui_min = 0.5; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Авто: яркость солнца";
		ui_tooltip = "С какой яркости пиксель неба считается частью солнца.\n"
		             "Середина пятна должна быть ещё ярче, почти белой.\n"
		             "Так освещённое облако не сходит за солнце.";
	> = 0.9;

	uniform float SunMinFill <
		hidden = true;
		ui_type = "slider"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Авто: плотность солнца";
		ui_tooltip = "Какая доля клетки экрана должна быть залита ярким небом.\n"
		             "Отсекает белый текст и таблички имён.";
	> = 0.3;

	uniform float SunAdapt <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 5.0; ui_step = 0.05; ui_units = " с";
		ui_category = "Лучи";
		ui_label = "Авто: сглаживание солнца";
		ui_tooltip = "За сколько секунд лучи переходят от солнца к запасной точке и обратно.\n"
		             "Лучи гаснут в старой точке и загораются в новой, поэтому не скользят по пустому небу.\n"
		             "За солнцем на экране точка идёт почти сразу, с задержкой в десятую долю секунды.";
	> = 0.08;

	uniform float RaysNoSunGain <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
		ui_category = "Лучи";
		ui_label = "Авто: сила без солнца";
		ui_tooltip = "Доля силы лучей, когда солнца на экране нет.\n"
		             "В оригинале лучи тоже слабели, когда камера смотрит от солнца, в среднем до 0.4.\n"
		             "Работает только с глубиной. Без неё «Авто» работает как «Закреплено».";
	> = 0.45;

	// ---------------------------------------------------------------------------------------------------
	// Settings: install check (a closed category). The first four views are drawn by the fog, the last three
	// by the rays. "Где солнце" also shows the radius (white ring: where it is measured from, yellow circle:
	// its edge) and the canopy estimate as a bar along the top edge: left of the left red tick the rays are
	// weak, right of the right tick at full strength.
	// ---------------------------------------------------------------------------------------------------

	uniform int DebugView <
		ui_type = "combo";
		ui_items = "Выкл\0Глубина\0Полосы по 25 ярдов\0Сколько тумана\0Цвет тумана\0"
		           "Что даёт лучи\0Только лучи\0Где солнце\0";
		ui_category = "Проверка установки"; ui_category_closed = true;
		ui_label = "Вид проверки";
		ui_tooltip = "Глубина: близкое светлое, дальнее темнее, небо чёрное.\n"
		             "Полосы по 25 ярдов: земля в серых полосах, небо сплошь синее.\n"
		             "Сколько тумана: чем белее, тем гуще туман.\n"
		             "Где солнце: зелёная точка на солнце. Оранжевая точка значит, что солнца не видно.\n"
		             "Красная рамка в первых трёх видах: глубины нет, и тумана не будет.\n"
		             "Остальные виды нужны для разбора ошибок. После проверки вернуть «Выкл».";
	> = 0;

	uniform int DepthType <
		ui_type = "combo"; ui_items = "Авто\0Обычная\0Обратная\0";
		ui_category = "Проверка установки"; ui_category_closed = true;
		ui_label = "Тип глубины";
		ui_tooltip = "«Авто» подходит почти всегда.\n"
		             "Если в виде «Глубина» почти весь экран белый, выбрать «Обычная» или «Обратная».\n"
		             "Верная та, где небо чёрное.";
	> = 0;

	// ---------------------------------------------------------------------------------------------------
	// Settings: debug and depth (hidden)
	// ---------------------------------------------------------------------------------------------------

	uniform float DebugRange <
		hidden = true;
		ui_type = "slider"; ui_min = 25.0; ui_max = 2000.0; ui_step = 5.0; ui_units = " ярд";
		ui_category = "Отладка";
		ui_label = "Полосы до";
		ui_tooltip = "Вид «Полосы по 25 ярдов» рисует полосы до этого расстояния.";
	> = 150.0;

	uniform float DepthNear <
		hidden = true;
		ui_type = "slider"; ui_min = 0.01; ui_max = 2.0; ui_step = 0.01; ui_units = " ярд";
		ui_category = "Глубина";
		ui_label = "Ближняя плоскость";
		ui_tooltip = "Масштаб всех расстояний.\n"
		             "Вдвое меньше: все ярды вдвое меньше.\n"
		             "Если полосы по 25 ярдов не сходятся с игрой, подстроить здесь.";
	> = 0.2;

	uniform float DepthFar <
		hidden = true;
		ui_type = "slider"; ui_min = 0.0; ui_max = 20000.0; ui_step = 10.0; ui_units = " ярд";
		ui_category = "Глубина";
		ui_label = "Дальняя плоскость";
		ui_tooltip = "0: бесконечная.\n"
		             "Влияет только на дальнюю половину расстояния.";
	> = 0.0;

	uniform float SkyFrom <
		hidden = true;
		ui_type = "slider"; ui_min = 500.0; ui_max = 100000.0; ui_step = 100.0; ui_units = " ярд";
		ui_category = "Глубина";
		ui_label = "Небо с";
		ui_tooltip = "С этого расстояния всё считается небом.\n"
		             "Это нужно, если небо Legion пишет глубину.\n"
		             "Проверка: в виде «Полосы по 25 ярдов» небо должно быть сплошь синим.\n"
		             "Небо серое: уменьшить. Дальние горы стали синими: увеличить.";
	> = 10000.0;

	uniform float FrameTime < source = "frametime"; >;
	uniform uint FrameCount < source = "framecount"; >;

	// The camera's motion this frame in screen uv, from LegionGUMotionTex (LegionGUFog writes it): zero while
	// the estimate is stale (the fog technique is off) or unsure (a teleport, a loading screen).
	float2 LegionGUMotionUV()
	{
		float4 m = tex2Dfetch(LegionGUMotionS, int2(0, 0));
		float age = float((FrameCount % 8388608u + 8388608u - uint(m.w + 0.5) % 8388608u) % 8388608u);
		return age <= 2.0 ? m.xy * m.z : float2(0.0, 0.0);
	}

	// ---------------------------------------------------------------------------------------------------
	// Constants
	// ---------------------------------------------------------------------------------------------------

	static const float ASPECT = BUFFER_WIDTH * BUFFER_RCP_HEIGHT;
	static const float3 LUMA601 = float3(0.299, 0.587, 0.114);

	// The light added over the picture (the rays, the glow in the air) rises as it is up to ADD_KNEE and then bends
	// softly toward 1 and never reaches it: the screen blend c + add (1 - c) with add at 1 or more turned the sun
	// through leaves into flat white patches (2.0). A soft cap after a knee is modern-wow-renderer's bloom idea; the
	// form here is linear below the knee, so the dim rays and the small fires keep the strength they had.
	static const float ADD_KNEE = 0.5;
	float3 SoftAdd(float3 a)
	{
		float3 over = max(a - ADD_KNEE, 0.0);
		return min(a, ADD_KNEE) + (1.0 - ADD_KNEE) * (1.0 - exp(-over / (1.0 - ADD_KNEE)));
	}

	// A rays source that has just passed the threshold counts little and a clear gap in full: x^2 / (x + 0.5), scaled
	// to 1 at the top (2.0). A leaf that shivers around the threshold does not switch a shaft on and off.
	float SourceKnee(float x)
	{
		x = saturate(x);
		return 1.5 * x * x / (x + 0.5);
	}

	// A pixel is sky when its depth is the far-plane clear value (next to the far plane one D24 step already
	// means millions of yards, so no real geometry is caught), or when it is at SkyFrom or beyond, in case
	// the sky writes depth. The fog fades to the sky's treatment over the last SKY_RAMP share before SkyFrom,
	// so far land that crosses the limit gets no hard edge.
	static const float SKY_EPSILON = 1e-7;
	static const float SKY_RAMP = 0.2;

	// Grid over the centre of the frame used to probe depth and estimate the fog colour. It skips most of
	// the default UI: action bars, unit frames, minimap and chat.
	static const int GRID_X = 32;
	static const int GRID_Y = 18;

	// Seconds for the depth-present fade and for the automatic depth type decision. The depth comes back at
	// DEPTH_RISE_TIME: after the map, a look at the minimap or a short gap in the depth the effects are there at once;
	// at DEPTH_FADE_TIME they stood a second off the screen after every map (2.0).
	static const float DEPTH_FADE_TIME = 1.0;
	static const float DEPTH_RISE_TIME = 0.15;
	static const float DEPTH_TYPE_TIME = 1.0;
	// "Rays only with depth" keeps the rays this many seconds after the depth last differed across the grid,
	// then fades them out over DEPTH_FADE_TIME. A cleared buffer (a loading screen) then gets no rays.
	static const float DEPTH_HOLD_TIME = 1.0;

	// The sun statistics grid: each cell holds the brightest pixel and the share of bright sky.
	static const int STATS_W = 64;
	static const int STATS_H = 32;
	static const int STATS_TAPS = 16;

	// A bright patch counts as the sun only when all of these hold, in screen heights:
	//   its weighted spread (RMS radius) is at most SUN_MAX_SPREAD, so glimpses of glow scattered behind a
	//   canopy are not a sun. A patch that fills at least SUN_SOLID of the disc its spread describes is one
	//   solid glow (the sun in a bright hazy sky) and may spread up to SUN_MAX_SPREAD_SOLID;
	//   no cell with at least SunMinFill lies farther than SUN_STRAY spreads (at least SUN_STRAY_MIN) from
	//   its centre, so it is the only dense patch in view;
	//   its brightest cell reaches lerp(SunMinLuma, 1, SUN_CORE), 0.97 by default: the sun disc clips to
	//   white, a sunlit cloud usually does not.
	static const float SUN_MAX_SPREAD = 0.10;
	static const float SUN_MAX_SPREAD_SOLID = 0.20;
	static const float SUN_SOLID = 0.6;
	static const float SUN_STRAY = 3.0;
	static const float SUN_STRAY_MIN = 0.15;
	static const float SUN_CORE = 0.7;
	static const float STATS_CELL_AREA = ASPECT / float(STATS_W * STATS_H);
	// A found patch is the sun in open sky when the ring from SUN_RING_IN to SUN_RING_OUT spreads around it
	// (at least SUN_RING_IN_MIN and SUN_RING_OUT_MIN screen heights) is at least SUN_RING_SKY sky. Otherwise
	// it is a bright hole in leaves or rock next to the hidden sun, and the rays converge GAP_LIFT screen
	// heights above it; the lift eases in and out over GAP_LIFT_TIME seconds.
	static const float SUN_RING_IN = 1.5;
	static const float SUN_RING_IN_MIN = 0.05;
	static const float SUN_RING_OUT = 3.0;
	static const float SUN_RING_OUT_MIN = 0.12;
	static const float SUN_RING_SKY = 0.45;
	static const float GAP_LIFT = 0.0;
	static const float GAP_LIFT_TIME = 0.15;
	static const bool SUN_ALLOW_GAPS = true;
	static const float SUN_HOT = 0.92; // a channel this bright means the sun disc clips (rain clouds stay below)
	static const float SUN_REL = 0.9; // a sky cell counts as bright from this share of the brightest sky on
	static const float SUN_FADE_OUT = 0.35; // seconds for the rays to fade when the sun is lost (they come in at SunAdapt)

	// Auto sun. The share of frames with a found sun is smoothed over SUN_FOUND_TIME seconds. The rays start
	// following the sun when the share rises above SUN_FOLLOW_ON and go back to the pinned point only when it
	// drops below SUN_FOLLOW_OFF, so a sun that flickers behind leaves keeps one target.
	static const float SUN_FOUND_TIME = 0.08;
	static const float SUN_FOLLOW_ON = 0.5;
	static const float SUN_FOLLOW_OFF = 0.3;
	// A found sun within max(SUN_TRACK_STEP, SUN_TRACK_SPEED * frame time) screen heights of the followed one
	// is the same sun: a camera turn moves it a little each frame, more at a low frame rate. A farther one must
	// hold for SUN_JUMP_TIME seconds, like the original's 10 frames, so a stray bright patch does not pull the
	// rays away.
	static const float SUN_TRACK_STEP = 0.08;
	static const float SUN_TRACK_SPEED = 20.0; // fast mouse turns move the sun several screen heights a second
	static const float SUN_JUMP_TIME = 0.06;
	// The point the rays use eases after the followed sun over SUN_SMOOTH_TIME seconds, so a sun glimpsed
	// through moving leaves does not make the rays wander.
	static const float SUN_SMOOTH_TIME = 0.03;
	// A sun lost for SUN_LOST_TIME seconds within SUN_EDGE screen heights of the edge has left the screen: the
	// followed point moves out to SUN_EXIT times its edge crossing, so the rays keep coming from beyond the
	// edge. A sun lost farther inside is behind a tree or a cloud, and the point stays.
	static const float SUN_LOST_TIME = 0.1;
	static const float SUN_EDGE = 0.15;
	static const float SUN_EXIT = 1.1;

	// Fog opacity. Beyond the old solid wall far land is never quite solid, so a range of mountains keeps a hint of
	// its relief and its layers instead of one flat colour: Legion draws much farther than the original's client.
	// The distance fog is capped at FOG_FAR_CAP up to the climb FOG_FAR_FROM (250 yards at the shipped settings),
	// and the cap rises by FOG_FAR_RISE per doubling of the distance up to FOG_FAR_TOP (1500 yards): a farther
	// range is a little paler than a nearer one. The sliders scale these distances like the wall. The rise is
	// small on purpose. The dusk bench view has nearer hills at its left edge under a bright sky and the farthest
	// hills at its right edge under a darker one, and one fog colour meets both only near 0.88: a cap of 0.80 at
	// 250 yards rising to 0.95 at 1500 left the far right hills 12.5 levels lighter than the sky above them (limit
	// 10). With this cap the worst far ridge away from the sun is within 10 levels on field, snow, dusk, offscreen
	// and nameplates, with and without the rays (the flat 0.88 of round 3 gave 10.1 on nameplates). The climb bends into the
	// cap over FOG_FAR_KNEE (a smooth minimum), so no ring shows where it stops growing. In the open, when the
	// horizon is in view, the haze at the camera is FOG_HAZE_OPEN of FogHaze: open air is clear near the camera,
	// and the grass at the player's feet keeps its colour (bench field: saturation 0.46 in round 2, now 0.51,
	// before 0.65; dusk ground +44% in round 2, now +29%). Under trees and indoors it keeps the full haze.
	static const float FOG_FAR_CAP = 0.87;
	static const float FOG_FAR_FROM = 1.2;
	static const float FOG_FAR_RISE = 0.01;
	static const float FOG_FAR_TOP = 0.895;
	static const float FOG_FAR_KNEE = 0.15;
	static const float FOG_HAZE_OPEN = 0.4;
	// The haze grows from 0 at the camera to its full value at HAZE_RAMP yards (a smoothstep), so the player's own
	// character and mount, 2 to 8 yards in front of the third-person camera, stay crisp (owner's test: the near haze
	// washed them out). The distance fog is untouched, so from 10 yards on nothing changes.
	static const float HAZE_RAMP = 9.0;
	// Enclosure (fog state texel 3, y): 1 inside a building or a cave, 0 in the open. A grid tap counts as far when it
	// is sky or from ENCL_NEAR to ENCL_FAR yards on (a ramp). The view is open when some grid row is at least
	// ENCL_ROW_HI far, or when ENCL_SKY of the grid is sky (a forest shows sky only in small gaps), and enclosed
	// when no row reaches ENCL_ROW_LO and no sky shows. The best row, not the whole grid: in a corridor only the
	// few taps at its end are far. The value rises over ENCL_TIME seconds and falls over ENCL_OPEN_TIME, and holds
	// without depth. So a short look down at the ground outdoors (with the bench's low camera the whole grid is
	// then nearer than 30 yards) changes nothing, and after a long one the fog is back half a second after the
	// camera looks up; while it looks down there is almost no fog to change (bench: under 2 levels).
	// Enclosed, the distance fog keeps ENCL_FOG of its amount and the haze goes (owner's test: interiors looked foggy).
	static const float ENCL_NEAR = 30.0;
	static const float ENCL_FAR = 40.0;
	static const float ENCL_ROW_LO = 0.15;
	static const float ENCL_ROW_HI = 0.5;
	static const float ENCL_SKY = 0.04;
	static const float ENCL_TIME = 0.8;
	static const float ENCL_OPEN_TIME = 0.3;
	static const float ENCL_FOG = 0.2;
	// Fog colour estimate. Far land starts at FAR_LAND_SHARE of FogSampleFrom and counts with a weight that
	// grows with distance, capped at FAR_WEIGHT_CAP times that start, and with the square of its brightness,
	// so the farthest and brightest land (the most fogged by the engine, not the shaded side of a tree) wins.
	// HORIZON_FULL horizon taps (grid columns) give full confidence in the horizon colour. The second pass over
	// the horizon taps leaves out a tap more than FOG_OUTLIER (RGB length) from the first average (a window over
	// the sky) and a tap more than FOG_GLOW_KEEP brighter than it: the glow of the sun. The fog colour is then
	// the horizon away from the sun, where far land has to meet the sky, and SunInFog adds the glow back toward
	// the sun. If less than FOG_KEPT_MIN of the weight is kept, the first average stays. Bench: the far hills on
	// the side away from the sun sit within 9 levels of the sky above them in field and snow, with and without
	// the rays (round 2: 23 levels without, 55 with the rays).
	static const float FAR_LAND_SHARE = 0.25;
	static const float FAR_WEIGHT_CAP = 16.0;
	static const float HORIZON_FULL = 3.0;
	static const float FOG_OUTLIER = 0.2;
	static const float FOG_GLOW_KEEP = 0.02;
	static const float FOG_KEPT_MIN = 0.25;
	// Daylight in the air. Without a horizon the fog takes the far land, and where little far land is in view
	// (a dense forest) the sky in view, paled by FOG_SKY_PALE toward its own grey: the sky near the horizon is
	// paler than the sky overhead. The colour is lifted to at least FOG_SKY_FLOOR of the mean brightness of the
	// sky in view, at most FOG_LIFT_MAX times: dark trees seen through the engine fog carry its hue but not its
	// brightness. Sky taps at SKY_WHITE and brighter (the sun and its glow) are left out, SKY_TAPS_FULL sky taps
	// give full confidence. Bench: the canopy's far wall (62, 77, 57) becomes (133, 166, 122) against the
	// scene's engine fog (128, 153, 117); the forest (141, 159, 190) against (143, 161, 178), where round 2 took
	// the lifted frame average (105, 128, 144).
	static const float FOG_SKY_FLOOR = 0.75;
	static const float FOG_LIFT_MAX = 5.0;
	static const float SKY_WHITE = 0.95;
	static const float SKY_TAPS_FULL = 8.0;
	static const float FOG_SKY_PALE = 0.5;
	// The haze layer (see FogHazeColour) goes HAZE_SHADE of the way to the key, the mean colour of the land
	// nearer than NEAR_LAND yards. It needs more than FOG_KEY_TAPS grid taps of such land, else it keeps the
	// fog colour. A fog darker than the land under it gives back FOG_KEEP of the brightness it took (see FogBlend).
	static const float HAZE_SHADE = 0.5;
	static const float FOG_KEEP = 0.5;
	static const float NEAR_LAND = 30.0;
	static const float FOG_KEY_TAPS = 2.0;
	// Sunlight in the fog: toward the sun the fog colour rises by up to INSCATTER_GAIN and takes on the light
	// colour (share INSCATTER_WARM). The closeness falls from 1 at the sun to 0 at INSCATTER_RADIUS screen
	// heights as (1 - d / radius)^INSCATTER_POWER, about like the sky's own glow (bench field, sky above the
	// ridge against the far side: 1.21 at 0.25 and 1.13 at 0.36 screen heights; the fog gets 1.38 and 1.23).
	// Away from the sun the haze layer drops by INSCATTER_DIM and turns a little cooler (INSCATTER_COOL). The
	// distance fog does not: it is what far land dissolves into, and it has to meet the horizon sky. The pinned
	// point, when no sun is found, gives INSCATTER_PINNED of it. The lit colour stays below INSCATTER_KNEE
	// luminance (or the fog's own), so the haze next to the sun never clips to white. The rays state is fresh
	// when it was written at most STAMP_LAG frames ago. STAMP_MOD is 2^23: the stamp is kept in a float, exact
	// up to there. A small modulus wraps while LegionGURays is switched off, and the old sun would then flash in
	// the fog for a few frames every STAMP_MOD frames.
	static const float INSCATTER_RADIUS = 1.0;
	static const float INSCATTER_POWER = 3.0;
	static const float INSCATTER_GAIN = 0.9;
	static const float INSCATTER_WARM = 0.6;
	static const float INSCATTER_DIM = 0.2;
	static const float INSCATTER_COOL = 0.5;
	static const float INSCATTER_PINNED = 0.0; // 0: no made-up glow while the sun is not seen, Legion's own shafts cover that case
	static const float INSCATTER_KNEE = 0.9;
	static const float SUN_GLIDE_POS = 0.4; // seconds for the glow in the fog to follow the sun point: the camera's
	                                        // share of the travel rides the frame motion already, so what is left is
	                                        // a genuine jump — a re-found sun, or a lost one pushed beyond the edge —
	                                        // and at 0.05 s that snap dragged the frame-wide glow in one frame (1.6.9)
	static const float SUN_GLIDE_STR = 0.6; // seconds for the strength and the sun-or-pinned share to rise: the sun
	                                        // flickers behind trees, and a slow rise kept the glow at half force
	                                        // through a whole ride (1.7.0)
	static const float SUN_GLIDE_OUT = 2.0; // and to fall: losing the sun dims the frame-wide glow like light
	                                        // through clouds, not in a step
	static const float3 COOL_TINT = float3(0.93, 1.0, 1.10);
	static const uint STAMP_MOD = 8388608u;
	static const float STAMP_LAG = 2.0;

	// Rays as light in the air. The added light is scaled by the air in front of the pixel: for land none up
	// to AIR_NEAR yards and AIR_LAND from AIR_FULL yards on, 1 for the sky, AIR_NO_DEPTH without depth. A shaft
	// from a gap high in the canopy crosses the line of sight far from the camera, so the ground at the
	// player's feet (the third-person camera stands 5 to 15 yards behind him) stays out of the light, while a
	// mound 20 yards out still catches it. AIR_GAIN offsets the air and the screen blend, so the beams below a
	// canopy gap are as bright as the old additive rays.
	static const float AIR_NEAR = 7.0;
	static const float AIR_FULL = 18.0;
	static const float AIR_LAND = 0.55;
	static const float AIR_NO_DEPTH = 0.6;
	static const float AIR_GAIN = 5.0;
	// Canopy estimate: sky edges between neighbouring stats taps per tap pair, weighted by the proximity to the
	// sun like the mask. Below CANOPY_LO the view is open and the rays keep RAYS_OPEN_GAIN of their strength,
	// above CANOPY_HI the view is under leaves and they run at full strength. Bench values: canopy 0.0131,
	// forest 0.0039, field 0.0023, snow and dusk 0.0020, offscreen 0.0016. Without depth no tap is known to be
	// sky, the estimate is 0 and the rays keep the open strength: brightness alone took text over the sky for
	// leaves. The debug bar of "Где солнце" shows the estimate times BAR_SCALE.
	static const float CANOPY_LO = 0.0045;
	static const float CANOPY_HI = 0.0105;
	static const float RAYS_OPEN_GAIN = 0.22;
	static const float BAR_SCALE = 50.0;
	// Arc blur around the point the rays converge on, half widths in degrees. A spoke narrower than the fine
	// arc spreads out and fades; the wide arc is the glow the beams stand out of (see RaysDefinition).
	static const float ARC_FINE_DEG = 3.0;
	static const float ARC_WIDE_DEG = 15.0;

	static const int DBG_OFF = 0;
	static const int DBG_DEPTH = 1;
	static const int DBG_BANDS = 2;
	static const int DBG_AMOUNT = 3;
	static const int DBG_COLOUR = 4;
	static const int DBG_MASK = 5;
	static const int DBG_RAYS = 6;
	static const int DBG_SUN = 7;

	// ---------------------------------------------------------------------------------------------------
	// Textures and samplers
	// ---------------------------------------------------------------------------------------------------

	texture2D ColorTex : COLOR;
	texture2D DepthTex : DEPTH;

	sampler2D ColorPoint { Texture = ColorTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };
	sampler2D ColorLinear { Texture = ColorTex; };
	// Point sampling, so depths are never blended across silhouettes.
	sampler2D DepthPoint { Texture = DepthTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	// Fog state, persistent between frames (ping-pong: Cur is written from Prev, then copied to Prev).
	// Texel 0: estimated engine fog colour, seeded flag. Texel 1: depth state (see DepthDecide).
	// Texel 2: the key, the colour of the land around the player, and its confidence (see FogHazeColour).
	// Texel 3: how open the view is, the horizon confidence eased like the colour (see FogAmount).
	// Texel 4: the sun for the in-scatter. Texel 5: the weather (see WEATHER_SKY_TAPS). Texel 6: the ground plane
	// for the low mist (see GroundPlane). Texel 7: the indoor share, the game's bit eased over INSIDE_IN and
	// INSIDE_OUT seconds, so walking out of a tavern fades the effects in instead of snapping them.
	// Texel 8: the facing, eased (1.7.1). The strip carries it in 64 steps updated a few times a second, and the
	// mist's drift pattern is anchored to it: raw, every step moved the mist in visible chunks on a camera turn.
	texture2D FogCurTex { Width = 9; Height = 1; Format = RGBA32F; };
	texture2D FogPrevTex { Width = 9; Height = 1; Format = RGBA32F; };
	sampler2D FogCur { Texture = FogCurTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };
	sampler2D FogPrev { Texture = FogPrevTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	// Rays: the downsampled scene (rgb = colour, the UI not masked, a = how much of it is sky).
	texture2D RaysSceneTex { Width = LEGIONGU_SCENE_W; Height = LEGIONGU_SCENE_H; Format = RGBA8; };
	sampler2D RaysScenePoint { Texture = RaysSceneTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	// Rays: per cell of the frame, R = brightest pixel, G = share of bright sky, B = share of sky.
	texture2D RaysStatsTex { Width = STATS_W; Height = STATS_H; Format = RGBA16F; };
	sampler2D RaysStats { Texture = RaysStatsTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	// Rays: air along the line of sight per scene texel (0..1), for the composite.

	// Rays state, persistent between frames. Texel 0: sun point xy the rays use, found share, seeded flag.
	// Texel 1: smoothed peak brightness. Texel 2: depth state (see DepthDecide).
	// Texel 3: followed sun xy, blend from the pinned point (0) to it (1), follow flag.
	// Texel 4: jump candidate xy, seconds it has held, seconds the sun has been lost.
	// Texel 5: the followed sun eased over SUN_SMOOTH_TIME. Texel 6: seconds since the depth last differed, and
	// the frame it was written in (FrameCount modulo STAMP_MOD), so the fog knows the sun is current.
	// Texel 7: the canopy estimate, eased over RaysAdaptTime, and this frame's value.
	texture2D RaysCurTex { Width = 8; Height = 1; Format = RGBA32F; };
	texture2D RaysPrevTex { Width = 8; Height = 1; Format = RGBA32F; };
	sampler2D RaysCur { Texture = RaysCurTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };
	sampler2D RaysPrev { Texture = RaysPrevTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	// Rays: the light buffer ping-pong (source, softening, radial and arc blur), LEGIONGU_LIGHT_H rows, bilinear
	// like the original's StretchRect and blur taps.
	texture2D RaysPingTex { Width = LEGIONGU_LIGHT_W; Height = LEGIONGU_LIGHT_H; Format = RGBA16F; };
	texture2D RaysPongTex { Width = LEGIONGU_LIGHT_W; Height = LEGIONGU_LIGHT_H; Format = RGBA16F; };
	sampler2D RaysPing { Texture = RaysPingTex; };
	sampler2D RaysPong { Texture = RaysPongTex; };

#if LEGIONGU_UI_MASK && __RENDERER__ >= 0xa000
	// A quarter of the screen size per axis, read bilinear: a mask edge is soft anyway, and a full-size mask read
	// by two full-screen passes cost 0.08 ms at 3440 x 1440.
	texture2D UIMaskTex < source = "LegionGUMask.png"; > { Width = BUFFER_WIDTH / 4; Height = BUFFER_HEIGHT / 4; Format = R8; };
	sampler2D UIMaskSampler { Texture = UIMaskTex; };
#endif

	// ---------------------------------------------------------------------------------------------------
	// Helpers
	// ---------------------------------------------------------------------------------------------------

	void FullscreenVS(uint id : SV_VertexID, out float4 pos : SV_Position, out float2 uv : TEXCOORD0)
	{
		uv.x = (id == 2) ? 2.0 : 0.0;
		uv.y = (id == 1) ? 2.0 : 0.0;
		pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
	}

	// Share of the way to a new value this frame for a time constant tau, the same easing as the
	// original's peak adaptation. tau 0 means instant.
	float Rate(float dt, float tau)
	{
		return tau > 0.0 ? 1.0 - exp(-dt / tau) : 1.0;
	}

	// What the grey sky leaves of the rays and the sun's glow (fog state texel 5, y). Under a solid grey overcast
	// the finder follows a bright cloud and its shafts beat through the rain, so a full grey takes four fifths
	// away. A few clouds in a blue sky only take some blue out of the average: until 2.0.3 the cut was linear and
	// that alone took a third of the rays, so they read as gone. It starts at GREY_CUT_FROM now.
	static const float GREY_CUT_FROM = 0.45;
	static const float GREY_CUT_FULL = 0.9;
	float GreySkyKeep()
	{
		return 1.0 - 0.8 * smoothstep(GREY_CUT_FROM, GREY_CUT_FULL, tex2Dfetch(FogCur, int2(5, 0)).y);
	}

	// Last frame's duration in seconds. The original clamps at 0.5, but when the game stutters during a camera
	// turn it draws a few frames a second, each carries a huge dt, and every eased state — the glow in the fog,
	// the haze, the enclosure — leaps a visible step per frame (1.6.9). Clamped at 0.1 a transition through a
	// stutter takes more wall time and stays smooth to the eye.
	float FrameSeconds()
	{
		return clamp(FrameTime * 0.001, 0.0, 0.1);
	}

	// 1 on a protected open window, 0 on the world. The add-on sends menus, maps, bags and dialogs. Permanent
	// gameplay panels are drawn after the effects by REST and stay out of this mask: masking their transparent bounds
	// left conspicuous clear rectangles behind portraits, bars and the cast frame (2.0.1).
	float UIMask(float2 uv)
	{
		return LegionGUUIAt(uv);
	}

	// 1 on a protected interface rectangle and 0 on the world. In a frame REST catches, the mask is empty because
	// the interface has not drawn yet. In a frame REST misses, the whole window is already composited and must stay
	// unchanged; using the world's depth under its dark pixels produced silhouettes and fog inside the window (01.10).
	float UIDrawn(float2 uv, float3 c)
	{
		return UIMask(uv);
	}

	// Raw depth with the same coordinate fixes as ReShade::GetLinearizedDepth, without its linearisation.
	float RawDepth(float2 texcoord)
	{
#if RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN
		texcoord.y = 1.0 - texcoord.y;
#endif
#if RESHADE_DEPTH_INPUT_IS_MIRRORED
		texcoord.x = 1.0 - texcoord.x;
#endif
		texcoord.x /= RESHADE_DEPTH_INPUT_X_SCALE;
		texcoord.y /= RESHADE_DEPTH_INPUT_Y_SCALE;
#if RESHADE_DEPTH_INPUT_X_PIXEL_OFFSET
		texcoord.x -= RESHADE_DEPTH_INPUT_X_PIXEL_OFFSET * BUFFER_RCP_WIDTH;
#else
		texcoord.x -= RESHADE_DEPTH_INPUT_X_OFFSET / 2.000000001;
#endif
#if RESHADE_DEPTH_INPUT_Y_PIXEL_OFFSET
		texcoord.y += RESHADE_DEPTH_INPUT_Y_PIXEL_OFFSET * BUFFER_RCP_HEIGHT;
#else
		texcoord.y += RESHADE_DEPTH_INPUT_Y_OFFSET / 2.000000001;
#endif
		float depth = tex2Dlod(DepthPoint, float4(texcoord, 0.0, 0.0)).x * RESHADE_DEPTH_MULTIPLIER;
#if RESHADE_DEPTH_INPUT_IS_LOGARITHMIC
		const float C = 0.01;
		depth = (exp(depth * log(C + 1.0)) - 1.0) / C;
#endif
		return depth;
	}

	// The depth type in use: 1 = reversed (near 1, far 0), 0 = normal. autoReversed is the detected type.
	float EffectiveReversed(float autoReversed)
	{
		if (DepthType == 1)
			return 0.0;
		if (DepthType == 2)
			return 1.0;
		return autoReversed;
	}

	// u is 1 at the near plane and 0 at the far plane for either depth type.
	float DepthU(float raw, float reversed)
	{
		return reversed > 0.5 ? raw : 1.0 - raw;
	}

	// Planar view distance in yards: z = n f / (n + u (f - n)), or n / u with an infinite far plane.
	float Yards(float u)
	{
		float n = DepthNear;
		float f = DepthFar;
		if (f > n)
			return n * f / (n + u * (f - n));
		return n / max(u, 1e-9);
	}

	bool IsSky(float u)
	{
		return u <= SKY_EPSILON || Yards(u) >= SkyFrom;
	}

	// 1 for sky, 0 for geometry, with the soft ramp before SkyFrom (see SKY_RAMP). Used by the fog only.
	float SkyShare(float u)
	{
		if (u <= SKY_EPSILON)
			return 1.0;
		return saturate((Yards(u) / SkyFrom - (1.0 - SKY_RAMP)) / SKY_RAMP);
	}

	float2 GridUV(int i, int j)
	{
		return float2(0.10 + 0.80 * (i + 0.5) / GRID_X, 0.05 + 0.70 * (j + 0.5) / GRID_Y);
	}

	// Raw depth over the grid, gathered once per state texel.
	struct DepthScan
	{
		float rawMin;
		float rawMax;
		float hiShare;  // share of taps above 0.9: normal depth puts everything past about 10 near planes there
		float loShare;  // share of taps below 0.1: the same for reversed depth
		float ones;     // taps exactly 1, the normal clear value
		float zeros;    // taps exactly 0, the reversed clear value
	};

	DepthScan ScanDepth()
	{
		DepthScan d;
		d.rawMin = 1e30;
		d.rawMax = -1e30;
		float hi = 0.0;
		float lo = 0.0;
		d.ones = 0.0;
		d.zeros = 0.0;
		[loop]
		for (int j = 0; j < GRID_Y; ++j)
		{
			LEGIONGU_UNROLL
			for (int i = 0; i < GRID_X; ++i)
			{
				float raw = RawDepth(GridUV(i, j));
				d.rawMin = min(d.rawMin, raw);
				d.rawMax = max(d.rawMax, raw);
				hi += raw > 0.9 ? 1.0 : 0.0;
				lo += raw < 0.1 ? 1.0 : 0.0;
				d.ones += raw == 1.0 ? 1.0 : 0.0;
				d.zeros += raw == 0.0 ? 1.0 : 0.0;
			}
		}
		d.hiShare = hi / float(GRID_X * GRID_Y);
		d.loShare = lo / float(GRID_X * GRID_Y);
		return d;
	}

	// ReShade bound a real depth buffer (the signed build and MSAA leave a 1x1 empty view) and the grid taps
	// differ this frame.
	bool DepthVaried(DepthScan d)
	{
		int2 size = tex2Dsize(DepthPoint);
		return size.x > 1 && size.y > 1 && d.rawMax > d.rawMin;
	}

	// Depth state, stored in one texel of each technique's state texture:
	//   x = depth present, faded over DEPTH_FADE_TIME (the fog fades in over it)
	//   y = depth present this frame, 0 or 1 (without it there is no fog and, if asked, no rays)
	//   z = 0 until the type is decided, then 1 + the smoothed evidence for normal depth (0..1)
	//   w = detected type, 1 = reversed
	// "Present" means the taps differ (DepthVaried) and, with the type set to Auto, the type is decided. A
	// frame of nothing but far-plane values (looking straight at the sky, or a buffer that is cleared) keeps
	// the last decision, so a look at the sky does not switch the fog off.
	// The type: the far-plane clear value is exactly 1 only in normal depth and exactly 0 only in reversed
	// depth, so frames that show the sky are the evidence. The first decision, when no sky is in view, needs a
	// clear majority: more than 80% of the taps above 0.9 (normal) or below 0.1 (reversed). A camera pressed
	// against a wall gives values in between and waits for a later frame. Frames without sky never change the
	// decision, so a wall right in front of the camera cannot flip it, and the smoothed evidence must cross
	// 0.2 or 0.8 before the type flips, so it never flickers.
	float4 DepthDecide(DepthScan d, float4 prev, bool seeded, float dt)
	{
		// While the fullscreen map is open (state bit 32) the world is not drawn: the state holds as it was, and the
		// effects return with the map closed at full strength.
		if (seeded && LegionGUState(32u))
			return prev;
		int2 size = tex2Dsize(DepthPoint);
		bool sizeOk = size.x > 1 && size.y > 1;
		bool varied = DepthVaried(d);
		bool clearValue = !(d.rawMax > d.rawMin) && (d.rawMin == 0.0 || d.rawMin == 1.0);
		bool wasPresent = seeded && prev.y > 0.5;
		bool present = varied || (sizeOk && wasPresent && clearValue);

		float score = prev.z;
		float reversed = prev.w;
		if (present)
		{
			float evidence = -1.0;
			// A lone exact 1 or 0 can also be geometry clamped at the near plane (a cloak or a staff right at the camera
			// while looking down); it counts only when the bulk of the taps agrees with that type.
			if (d.ones > 0.0 && d.zeros == 0.0 && d.hiShare > 0.5)
				evidence = 1.0;
			else if (d.zeros > 0.0 && d.ones == 0.0 && d.loShare > 0.5)
				evidence = 0.0;

			if (score < 0.5)
			{
				float share = evidence >= 0.0 ? evidence : (d.hiShare > 0.8 ? 1.0 : (d.loShare > 0.8 ? 0.0 : -1.0));
				if (share >= 0.0)
				{
					score = 1.0 + share;
					reversed = share < 0.5 ? 1.0 : 0.0;
				}
			}
			else if (evidence >= 0.0)
			{
				score = lerp(score, 1.0 + evidence, Rate(dt, DEPTH_TYPE_TIME));
				if (score < 1.2)
					reversed = 1.0;
				else if (score > 1.8)
					reversed = 0.0;
			}
		}

		// Until the automatic type is decided, depth is not used at all: a wrong guess would fog the frame
		// as if everything were at the near plane.
		bool typeKnown = DepthType != 0 || score >= 0.5;
		float presentNow = (present && typeKnown) ? 1.0 : 0.0;
		float fade = seeded ? lerp(prev.x, presentNow, Rate(dt, presentNow > prev.x ? DEPTH_RISE_TIME : DEPTH_FADE_TIME)) : presentNow;
		fade = fade > 0.999 ? 1.0 : (fade < 0.001 ? 0.0 : fade);
		return float4(fade, presentNow, score, reversed);
	}

	// The dial t from «Густота тумана» s. The climb grows with sqrt(t), so on a linear slider the first tenth
	// changed the picture 5 to 10 times as much as a later tenth (bench, canopy and field). The slider is
	// therefore squared: t = s^2 / 6000, 0.6 at the shipped 60 and 1.67 at 100. It is written as s / 100 plus
	// a term that is exactly 0 at 60, so the shipped default keeps the exact value of the linear dial.
	float FogDial()
	{
		float th = LegionGUValue(LEGIONGU_CTL_FOG, FogThickness);
		float t = th * 0.01;
		return t + t * (th - 60.0) * (1.0 / 60.0);
	}

	// «Дальность тумана» scales 1 / FogReach: the climb is distance / reach, so even steps of 1 / reach change
	// the fog on every object by the same amount (bench: even steps under the canopy, where a log scale of the
	// reach made the near end 9 times as sensitive as the far end). 50 keeps FogReach, 0 brings the wall
	// 1.8 times nearer. A multiplier, so at 50 the value stays exact. Above 50 the linear scale stopped at 5 times
	// farther at 100, and at 100 the fog still felt close, with no range left at the far end (owner, 05.12.2026). So
	// above 50 the wall moves as 2^(c x + d x^2): the same slope at 50, so the dial has no kink, and REACH_FAR
	// doublings at 100. With the shipped 160 yards and density 60 the wall stands at 115 yards at 0, 206 at 50,
	// 600 at 75, 2150 at 90 and 6600 at 100.
	static const float REACH_STEP = 0.016;
	static const float REACH_FAR = 5.0;
	float FogNearness()
	{
		float x = LegionGUValue(LEGIONGU_CTL_REACH, FogDistance) - 50.0;
		if (x <= 0.0)
			return 1.0 - REACH_STEP * x;
		float c = REACH_STEP / 0.6931472;
		return exp2(-(c * x + (REACH_FAR - c * 50.0) * (1.0 / 2500.0) * x * x));
	}

	// «Утренний туман» (05.12.2026): the fog and the ground mist thicken at dawn, clear by mid-morning and come back,
	// weaker, at dusk. The share 0..1 of the extra fog by the game's clock, 0 without the clock.
	float FogMorning()
	{
		if (!LegionGUState(1u))
			return 0.0;
		float h = LegionGUHour();
		float dawn = saturate(1.0 - abs(h - 6.5) / 3.0);
		float dusk = 0.5 * saturate(1.0 - abs(h - 20.0) / 2.0);
		float s = max(dawn, dusk);
		return LegionGUValue(LEGIONGU_CTL_FOG_MORNING, 0.0) * 0.01 * s * s * (3.0 - 2.0 * s);
	}

	// «Клочья тумана» and «Ветер» (05.12.2026): a slow pattern on the fog, anchored to the world by the azimuth A in
	// radians and the log distance ly, so the camera moves through it. The azimuth comes only in whole multiples, so
	// the pattern has no seam when the facing wraps at south; the distance waves are a few per doubling, broad
	// enough not to roll over the ground like the old «Движение тумана» did above 40. About -1..1.
	// The horizontal field of view in radians, 60 degrees vertical assumed. A function: ReShade takes no call in a constant.
	float FovH() { return 2.0 * atan(0.57735 * ASPECT); }
	static const float PATCH_AMP = 0.6;   // «Клочья» 100: the fog swings between 0.4 and 1.6 of itself
	static const float WIND_AMP = 0.15;   // «Ветер» 100 adds this much pattern, so the wind is seen without patches
	static const float WIND_SPEED = 0.15; // radians of azimuth per second at «Ветер» 100: a screen in about 10 seconds
	float FogPattern(float A, float ly)
	{
		return 0.6 * sin(6.0 * A + 2.1 * ly + 1.4 * sin(3.0 * A - 1.3 * ly)) + 0.4 * sin(11.0 * A - 3.7 * ly);
	}

	// x = the pattern's strength, y = its phase: the eased facing (texel 8) minus the wind's drift (texel 8 z).
	float2 FogPat()
	{
		float4 f8 = tex2Dfetch(FogCur, int2(8, 0));
		float k = PATCH_AMP * LegionGUValue(LEGIONGU_CTL_FOG_PATCHES, 0.0) * 0.01 + WIND_AMP * LegionGUValue(LEGIONGU_CTL_MIST_FLOW, 0.0) * 0.01;
		return float2(k, atan2(f8.y, f8.x) - f8.z);
	}

	// «Туман в долинах» (05.12.2026): the distance fog grows toward the ground plane (texel 6) and thins above it, so
	// a valley fills and the peaks stand out over it. h is the height over the plane in plane units (see MistAt),
	// with the whole distance: the hills that matter are far. vg = (horizon, camera height, strength times the
	// plane's confidence).
	static const float VALLEY_H = 80.0;   // plane units, about 45 yards: the height where the extra fog halves
	static const float VALLEY_LOW = 2.0;  // the fog at the plane at 100, times the plain fog
	static const float VALLEY_TOP = 0.35; // and high over it
	float FogShape(float2 uv, float z, float2 pat, float3 vg)
	{
		float k = 1.0 + pat.x * FogPattern(pat.y - uv.x * FovH(), log2(max(z, 1.0)));
		float h = max(z * ((1.0 - 2.0 * uv.y) - vg.x) + vg.y, 0.0);
		return k * lerp(1.0, VALLEY_TOP + (VALLEY_LOW - VALLEY_TOP) * exp2(-h / VALLEY_H), vg.z);
	}

	// The original's OutColor: desaturate, tint and darken the fog colour, each scaled by the dial. The dial
	// goes up to 1.67, so each share is clamped to 1 for any value in the preset.
	float3 FogColourOut(float3 src, float t)
	{
		float lum = dot(src, LUMA601);
		float3 v = lerp(src, float3(lum, lum, lum), saturate(FogDesaturate * t));
		v = lerp(v, FogTint, saturate(FogTintAmount * t));
		return saturate(v * (1.0 - saturate(FogDarken * t)));
	}

	float3 FogSourceColour(float4 state0)
	{
		return FogColourMode == 1 ? FogColourManual : state0.rgb;
	}

	// The distance fog of a climb s, where s = 1 is the old solid wall: s itself up to the cap, then the cap
	// that rises slowly with the distance, joined by a quadratic smooth minimum over FOG_FAR_KNEE (see
	// FOG_FAR_CAP).
	float FarCap(float s)
	{
		float cap = min(FOG_FAR_CAP + FOG_FAR_RISE * log2(max(s / FOG_FAR_FROM, 1.0)), FOG_FAR_TOP);
		float h = saturate(1.0 - abs(s - cap) / FOG_FAR_KNEE);
		return min(s, cap) - h * h * FOG_FAR_KNEE * 0.25;
	}
	// The fog of one depth tap at dial t: the haze haze0 at the camera (see FogAmount), a linear climb that would
	// reach a solid wall at FogReach / sqrt(t) (scaled by «Дальность тумана») but bends into the far cap before it
	// (see FarCap), and FogSky t on the sky. Like the original's dial, more thickness adds haze and pulls the wall
	// in: at 60 the haze is 0.6 of the setting and the wall stands 1.29 times farther than at 100. With the shipped
	// 0.30 and 160 yards, at 60, under trees: 18% at the camera, 34% at 40 yards, 58% at 100, 89% at 250 and 91% at
	// 1500. In the open the haze is weaker: 7%, 25%, 52%, 88%, 90%. The original at 60 gave 18%, 29% at 42 yards,
	// 46% at 104 and solid from 307; the owner and the judge asked for a denser middle distance, like the reference
	// frames. The opacity comes in two layers that add up to that: x = the distance fog, the climb, in the fog
	// colour, over y = the haze, h (1 - x), in the haze colour (see FogHazeColour). The haze is all
	// of the fog at the camera and fades out of it with distance. Haze and sky shares are clamped to 1.
	float2 FogAt(float2 uv, float reversed, float t, float haze0, float band, float2 pat, float3 vg)
	{
		float u = DepthU(RawDepth(uv), reversed);
		float sky = SkyShare(u);
		float z = Yards(u);
		float dist = FarCap(z * sqrt(t) / FogReach * FogNearness() * FogShape(uv, z, pat, vg));
		float r = saturate(z / HAZE_RAMP);
		float haze = haze0 * (r * r * (3.0 - 2.0 * r)) * (1.0 - dist);
		return float2(lerp(dist, max(saturate(FogSky * t), band), sky), haze * (1.0 - sky));
	}

	// Closeness of a pixel to a point, 1 at the point and 0 from INSCATTER_RADIUS screen heights on, falling
	// with INSCATTER_POWER like the glow of the sky.
	float SunGlow(float2 uv, float2 p)
	{
		float d = length((uv - p) * float2(ASPECT, 1.0));
		float g = saturate(1.0 - d / INSCATTER_RADIUS);
		return pow(g, INSCATTER_POWER);
	}

	// The fog colour lit by the sun: g is the closeness to the sun times its strength, k the strength. The
	// colour rises and warms toward the sun and drops and cools away from it, and stays below the knee. With
	// k = g it only rises and warms.
	float3 FogLitMix(float3 fogColour, float g, float k)
	{
		// The golden hour warms the haze too (1.6.8): near sunrise and sunset the sunlit side of the fog leans
		// to the dawn gold, so the whole air of the scene agrees with the golden rays.
		float hourFog = LegionGUHour();
		float lowFog = LegionGUState(1u) ? max(saturate(1.0 - abs(hourFog - 6.5) * 0.5), saturate(1.0 - abs(hourFog - 19.5) * 0.5)) : 0.0;
		float3 sunCol = lerp(RaysColour, float3(1.0, 0.72, 0.42), lowFog);
		float3 warm = sunCol / max(dot(sunCol, LUMA601), 0.1);
		float3 cool = COOL_TINT / dot(COOL_TINT, LUMA601);
		float3 tint = 1.0 + (warm - 1.0) * (INSCATTER_WARM * g) + (cool - 1.0) * (INSCATTER_COOL * (k - g));
		float3 lit = fogColour * tint * (1.0 + INSCATTER_GAIN * g - INSCATTER_DIM * (k - g));
		float l = dot(lit, LUMA601);
		float knee = max(INSCATTER_KNEE, dot(fogColour, LUMA601));
		return saturate(lit * min(1.0, knee / max(l, 1e-4)));
	}

	// Sunlight in the fog. Haze scatters sunlight mostly forward, so the air is brighter and warmer toward the
	// sun, and that is what makes fog read as lit air and not as a filter. The sun is last frame's from
	// LegionGURays: the followed sun (or the bright gap it hides behind) at full strength, the pinned point at
	// INSCATTER_PINNED, blended the way the rays blend. x = closeness times strength, y = strength; (0, 0),
	// the colour unchanged, when the rays state is not current (LegionGURays off).
	// st is the fog's own copy of the rays' sun (FogStatePS texel 4): x, y = the followed sun, z = its share against
	// the pinned point, eased over SUN_GLIDE_STR so the glow does not jump when the sun hides behind a tree and
	// comes back, w = strength (0 while LegionGURays is off).
	float2 SunInFogAt(float2 uv, float4 st)
	{
		if (st.w < 0.001)
			return float2(0.0, 0.0);
		float gSun = SunGlow(uv, st.xy);
		float gPin = SunGlow(uv, float2(SunX, SunY));
		return st.w * float2(lerp(INSCATTER_PINNED * gPin, gSun, st.z), lerp(INSCATTER_PINNED, 1.0, st.z));
	}

	// The sky at the horizon takes the far fog (2.0): the far land dissolves into the fog colour at FOG_FAR_CAP, and the
	// sky right above it kept its own colour, so a line ran along the horizon wherever the two differed. The band
	// starts at the far land's fog on the horizon of the ground plane (texel 6) and thins out to nothing SKY_BAND
	// above it, about 15 degrees of the view. The fog-to-sky gradient is modern-wow-renderer's idea; here the band
	// stands on the measured horizon and meets the land's own fog, so the seam closes at any fog setting. It thins
	// out right at the sun, so a sunset keeps its disc, and it is off at night: the night sky keeps its moon and stars.
	static const float SKY_BAND = 0.5;   // in y = 1 - 2 uv.y units, about 15 degrees of the view at the assumed field of view
	float SkyBand(float2 uv, float4 view)
	{
		float4 ground = tex2Dfetch(FogCur, int2(6, 0));
		float s = saturate(((1.0 - 2.0 * uv.y) - ground.x) / SKY_BAND);
		float sun = saturate(SunInFogAt(uv, tex2Dfetch(FogCur, int2(4, 0))).x);
		return FOG_FAR_CAP * (1.0 - s * s * (3.0 - 2.0 * s)) * saturate(2.0 * ground.z) * view.x * (1.0 - smoothstep(0.35, 1.0, sun)) * (1.0 - LegionGUNight());
	}

	// The fog opacity at a pixel for dial t, split as in FogAt. Four depth taps near the pixel corners are
	// averaged, so the fog edge on a silhouette against the sky is as soft as the colour edge (render scale and
	// CMAA blend it) and does not crawl. The taps sit 0.45 pixel from the centre, not 0.5: at render scale 1 a corner lies exactly
	// on a depth texel boundary, and point sampling would then pick either neighbour by float rounding, pixel by
	// pixel. Without depth this frame there is no fog at all: the empty view reads as the near plane and would
	// haze the whole frame, loading screens included. depthState.x fades the fog in when depth appears.
	// view is fog state texel 3: x = the eased horizon confidence, with the horizon in view the haze is
	// FOG_HAZE_OPEN of FogHaze t; y = the enclosure, which takes the haze away and leaves ENCL_FOG of the distance fog.
	float2 FogAmountAll(float2 uv, float t, float4 depthState, float4 view)
	{
		if (depthState.y < 0.5 || depthState.x <= 0.0)
			return float2(0.0, 0.0);
		float reversed = EffectiveReversed(depthState.w);
		float haze0 = saturate(FogHaze * t) * lerp(1.0, FOG_HAZE_OPEN, view.x) * (1.0 - view.y);
		float band = SkyBand(uv, view) * saturate(2.0 * t);
		float2 pat = FogPat();
		float4 ground = tex2Dfetch(FogCur, int2(6, 0));
		float3 vg = float3(ground.x, 1.0 / max(ground.y, 1e-4), LegionGUValue(LEGIONGU_CTL_FOG_VALLEY, 0.0) * 0.01 * saturate(2.0 * ground.z));
		float2 o = 0.45 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
#if LEGIONGU_LITE
		// Lite: two opposite corners instead of four, the edge on the sky stays soft at half the depth reads.
		float2 a = 0.5 * (FogAt(uv - o, reversed, t, haze0, band, pat, vg) + FogAt(uv + o, reversed, t, haze0, band, pat, vg));
#else
		float2 a = 0.25 * (FogAt(uv + float2(-o.x, -o.y), reversed, t, haze0, band, pat, vg) + FogAt(uv + float2(o.x, -o.y), reversed, t, haze0, band, pat, vg)
		                 + FogAt(uv + float2(-o.x, o.y), reversed, t, haze0, band, pat, vg) + FogAt(uv + float2(o.x, o.y), reversed, t, haze0, band, pat, vg));
#endif
		a.x *= lerp(1.0, ENCL_FOG, view.y);
		return a * depthState.x;
	}

	// The same with no fog on the interface.
	float2 FogAmount(float2 uv, float t, float4 depthState, float4 view)
	{
		return FogAmountAll(uv, t, depthState, view) * (1.0 - UIMask(uv));
	}

	float2 SunInFog(float2 uv)
	{
		// The grey sky takes the glow away like it takes the rays (see RaysCompositePS): in the rain the finder
		// follows a bright cloud, and its glow flooded half the frame with yellow through the downpour.
		float grey = GreySkyKeep();
		// The player's dial (1.7.1): 50 the built-in look, 0 no glow at all, 100 twice the glow.
		float dial = LegionGUValue(LEGIONGU_CTL_SUN_GLOW, 50.0) * 0.02;
		return (SunInFogAt(uv, tex2Dfetch(FogCur, int2(4, 0)))) * grey * dial * (1.0 - LegionGUNight());
	}

	// The colour of the haze layer. The distance fog keeps the fog colour, so the distance dissolves into it.
	// The haze at the camera is light scattered on the last few yards, and it takes HAZE_SHADE of the way from
	// the fog colour to the colour of the land around the player (key, see FogStatePS): at dusk or under dense
	// trees a haze as bright as the horizon would flood the dark ground, and in the open a haze of the sky's
	// blue would wash the colour out of the grass at the player's feet.
	float3 FogHazeColour(float3 fogColour, float4 key)
	{
		return lerp(fogColour, key.rgb, HAZE_SHADE * key.a);
	}

	// The fogged pixel: the frame under the two layers of FogAmount, each lit by the sun (see SunInFog). Both
	// layers are brighter and warmer toward the sun. Only the haze turns dimmer and cooler away from it: the
	// distance fog is what far land dissolves into, and a dimmed one left the far hills darker than the sky
	// right above them, like cardboard (judge, round 2: 37 to 49 levels on field and snow).
	// The layer takes colour, not light (2.0, after benilla-everwood): a fog darker than the lit land under it
	// greyed the land into a murky veil, so the blend gets back FOG_KEEP of the brightness it took, filled from
	// the headroom of the fogged colour so the hue stays the fog's. Only as much as the distance fog leaves:
	// what the far land fully dissolves into stays the fog colour itself, and the horizon still meets the sky.
	float3 FogBlend(float3 c, float2 a, float3 fogColour, float4 key, float2 sun)
	{
		float3 lit = FogLitMix(fogColour, sun.x, sun.x);
		float3 haze = FogLitMix(FogHazeColour(fogColour, key), sun.x, sun.y);
		float3 o = c * (1.0 - a.x - a.y) + lit * a.x + haze * a.y;
		float missing = max(0.0, dot(c - o, LUMA601)) * FOG_KEEP * (1.0 - a.x);
		float3 room = max(1.0 - o, 0.0);
		return o + room * saturate(missing / max(dot(room, LUMA601), 1e-4));
	}

	bool OnBorder(float2 uv)
	{
		float2 h = float2(uv.x * ASPECT, uv.y);
		float2 hFar = float2((1.0 - uv.x) * ASPECT, 1.0 - uv.y);
		return min(min(h.x, h.y), min(hFar.x, hFar.y)) < 0.015;
	}

	// ---------------------------------------------------------------------------------------------------
	// LegionGUFog
	// ---------------------------------------------------------------------------------------------------

	// The horizon tap of grid column i: the sky tap right above the column's topmost geometry, when that
	// geometry is far. Far land sits low in the view, so the sky above it is the band at the horizon, which
	// WoW paints in its fog colour. A near tree or roof gives nothing: the sky above it is high sky.
	// weight is 0 for a column without such a tap (geometry at the top of the grid, or only sky). Next to the
	// sun the horizon glows in its light, and SunInFog adds that glow back to the fog, so a tap counts less
	// the closer it is to the sun.
	void HorizonTap(int i, float reversed, out float3 colour, out float weight)
	{
		colour = float3(0.0, 0.0, 0.0);
		weight = 0.0;
		float seen = 0.0;
		float2 above = float2(0.0, 0.0);
		[loop]
		for (int j = 0; j < GRID_Y; ++j)
		{
			float2 g = GridUV(i, j);
			float u = DepthU(RawDepth(g), reversed);
			if (!IsSky(u))
			{
				weight = saturate(Yards(u) / FogSampleFrom - 1.0) * seen * (1.0 - SunInFogAt(above, tex2Dfetch(FogPrev, int2(4, 0))).x);
				break;
			}
			colour = tex2Dlod(ColorPoint, float4(g, 0.0, 0.0)).rgb;
			seen = 1.0;
			above = g;
		}
	}

	// Texel 0 keeps the colour, texel 1 the depth state, texel 2 the key: the mean colour of the land nearer
	// than NEAR_LAND and 1 in alpha, alpha 0 without such land. Texel 3 keeps how open the view is: the horizon
	// confidence. Colour, key and openness are eased over FogColourAdapt.
	// The ground plane for the low mist (texel 6). On flat ground the inverse distance falls linearly with the
	// screen height y = 1 - 2 uv.y and reaches 0 at the horizon: 1 / z = K (hy - y), and 1 / K is the camera's
	// height over the ground in the same units. The line is fitted through the rows of the lower part of the frame (see
	// GroundRowW).
	static const int GROUND_ROWS = 8;
	static const int GROUND_TAPS = 16;          // taps across each row, the middle fifth left out for the character
	static const float GROUND_TOP = 0.5;        // uv.y of the highest row, rows every GROUND_STEP below
	static const float GROUND_STEP = 0.065;
	static const float GROUND_FIT = 0.25;       // largest rms misfit of the rows, as a share of their mean 1 / z
	static const float GROUND_HY_MAX = 6.0;     // a flatter fit is a wall seen straight on, not ground
	static const float GROUND_SLOW = 1.5;       // seconds for the horizon to settle after a small wobble (grass, a gust)
	static const float GROUND_FAST = 0.8;       // and after a large jump: the tilt itself comes in by the frame motion, so
	                                            // what is left is a new surface (a hilltop slope, then the valley), and at
	                                            // 0.1 s the valley mist blinked with every tilt on a hill (1.6.9)
	static const float GROUND_BIG = 0.45;       // a move of the horizon this large gets GROUND_FAST
	static const float GROUND_K_TIME = 0.5;     // seconds to follow the camera as it rises over the ground
	static const float GROUND_K_DOWN = 3.0;     // and as it sinks: on a tower top the fit flips between the roof and
	                                            // the valley, and a roof fit put the whole valley under the densest mist
	static const float GROUND_LOSE_TIME = 6.0;  // seconds to forget the plane when the ground is not seen
	// The indoor share: at a door the game's bit flips in one frame, and every effect that read it snapped with
	// it. Walking in settles in INSIDE_IN seconds, walking out brings the sky, the mist and the night back over
	// INSIDE_OUT, like eyes at a doorway.
	static const float INSIDE_IN = 0.6;
	static const float INSIDE_OUT = 2.2;
	static const float FLIGHT_EASE = 1.5;       // seconds for the mist to follow a take-off or a landing

	// Texel 6: x = hy, y = K, z = confidence, w = the speed of hy (see the spring below). Grass, bushes, a pet or a
	// trunk always stand in front of the ground, never behind it, so the farthest tap of a row is the ground
	// (or a hollow in it) as soon as the ground shows anywhere in the row. The line is fitted through those rows
	// (see GroundPlane). A new plane far from the held one must
	// last a moment before it is taken, and both values are eased, so the mist does not blink.
	float GroundRowW(int j, float reversed, out float y)
	{
		float v = GROUND_TOP + GROUND_STEP * j;
		y = 1.0 - 2.0 * v;
		float zmax = 0.0;
		LEGIONGU_UNROLL
		for (int i = 0; i < GROUND_TAPS; ++i)
		{
			float x = i < GROUND_TAPS / 2 ? 0.03 + 0.047 * i : 0.6 + 0.047 * (i - GROUND_TAPS / 2);
			float u = DepthU(RawDepth(float2(x, v)), reversed);
			if (!IsSky(u))
				zmax = max(zmax, Yards(u));
		}
		return zmax > 1.0 ? 1.0 / zmax : 0.0;
	}

	float4 GroundPlane(float reversed, float4 depthState, float4 prev, bool seeded, float dt)
	{
		bool known = seeded && prev.z > 0.0;
		// A camera tilt moves the horizon on screen by exactly the frame motion (hy is in y = 1 - 2 uv.y units, so
		// minus twice the uv shift). Feeding that in first means the spring only smooths the estimation noise, not
		// the tilt itself: the mist stops lagging and jumping on turns (1.6.8).
		prev.x -= 2.0 * LegionGUMotionUV().y;
		float4 hold = float4(prev.xy, known ? lerp(prev.z, 0.0, Rate(dt, GROUND_LOSE_TIME)) : 0.0, 0.0);
		if (depthState.y < 0.5)
			return hold;

		// From the bottom row up, while each row's ground lies farther than the row below: near the horizon of a
		// dense wood every tap of a row hits a trunk, the ground stops showing there and the rows above are left out.
		float n = 0.0;
		float sy = 0.0;
		float sw = 0.0;
		float syy = 0.0;
		float syw = 0.0;
		float sww = 0.0;
		float below = 1e9;
		bool open = true;
		LEGIONGU_UNROLL
		for (int j = GROUND_ROWS - 1; j >= 0; --j)
		{
			float y;
			float w = GroundRowW(j, reversed, y);
			open = open && w > 0.0 && w < below;
			float k = open ? 1.0 : 0.0;
			below = open ? w : below;
			n += k;
			sy += y * k;
			sw += w * k;
			syy += y * y * k;
			syw += y * w * k;
			sww += w * w * k;
		}
		if (n < 4.0)
			return hold;
		float c1 = (syw - sy * sw / n) / max(syy - sy * sy / n, 1e-6);
		float c0 = (sw - c1 * sy) / n;
		float misfit = sqrt(max(sww - c0 * sw - c1 * syw, 0.0) / n);
		float hy = c1 < 0.0 ? -c0 / c1 : 1e9;
		// Uneven ground fits worse without being wrong: the confidence follows the quality of the fit smoothly
		// and eases, so on hills the mist thins a little instead of blinking in and out with every stride.
		float q = 1.0 - smoothstep(0.6, 1.6, misfit / max(GROUND_FIT * sw / n, 1e-6));
		if (hy >= GROUND_HY_MAX || q <= 0.0)
			return hold;

		float2 plane = float2(hy, clamp(-c1, 1.0 / 60.0, 1.0));
		if (!known)
			return float4(plane, 0.5 * q, 0.0);
		// The horizon rides a critically damped spring (the usual smooth damp), w is its speed: it starts softly,
		// catches up fast and stops without overshoot, so the mist glides with the camera instead of jumping. Its
		// time follows the size of the change: a small wobble from grass settles slowly, a large jump sooner. A single
		// odd frame barely moves a spring, which is why no hold is needed any more.
		float smoothTime = lerp(GROUND_SLOW, GROUND_FAST, saturate(abs(plane.x - prev.x) / GROUND_BIG));
		float omega = 2.0 / smoothTime;
		float xk = omega * dt;
		float decay = 1.0 / (1.0 + xk + 0.48 * xk * xk + 0.235 * xk * xk * xk);
		float change = prev.x - plane.x;
		float pull = (prev.w + omega * change) * dt;
		float speed = (prev.w - omega * pull) * decay;
		float glide = plane.x + (change + pull) * decay;
		// K is one over the camera height: a larger K is a lower camera, and it is taken slowly (1.6.9).
		float rk = Rate(dt, plane.y > prev.y ? GROUND_K_DOWN : GROUND_K_TIME);
		// The confidence rises fast and falls slowly: a camera turn spoils one measurement for a moment, and a
		// symmetric fade made the mist vanish on every turn. A poor fit must hold for seconds to thin the mist.
		float zq = q > prev.z ? lerp(prev.z, q, Rate(dt, 0.4)) : lerp(prev.z, q, Rate(dt, 4.0));
		return float4(glide, lerp(prev.y, plane.y, rk), zq, speed);
	}

	// The weather (texel 5): an overcast or rainy sky is grey, not blue or gold, bright enough to be day, and
	// shows no sun. x = how overcast, eased over WEATHER_TIME. Without enough sky in view it holds.
	static const float WEATHER_SKY_TAPS = 6.0;
	static const float WEATHER_SAT_GREY = 0.10;   // sky saturation (max - min) / max: grey up to here
	static const float WEATHER_SAT_CLEAR = 0.24;  // and clear from here
	static const float WEATHER_LUM_LO = 0.08;     // darker skies are the night, not the weather
	static const float WEATHER_LUM_HI = 0.20;
	static const float WEATHER_TIME = 4.0;
	// The ground mist in the rain (2.0.3): at a full overcast it stands RAIN_MIST_HEIGHT higher, RAIN_MIST_DENSE
	// thicker, and may grow RAIN_MIST_MAX times as opaque.
	static const float RAIN_MIST_HEIGHT = 0.6;
	static const float RAIN_MIST_DENSE = 1.2;
	static const float RAIN_MIST_MAX = 1.4;

	// ---------------------------------------------------------------------------------------------------
	// The camera's motion: one shift per frame, found by matching the downsampled luminance of the frame
	// against the last one, coarse then fine. A camera turn moves the whole far picture by nearly one shift;
	// knowing it, the sun tracker and the fog colour stop treating every turn as a new scene, and the night's
	// lights ride with the picture (LegionGUMotionTex is shared with the other effect file). The confidence
	// compares the best match with staying put: a teleport or a loading screen matches nowhere, the confidence
	// falls to 0 and every reader behaves as it did before 1.6.0.
	// ---------------------------------------------------------------------------------------------------

	static const float MO_CONF_GAIN = 1.5;
	static const int MO_TAPS_X = 12;
	static const int MO_TAPS_Y = 7;
	static const int MO_TAPS = 84;

	texture2D MoSceneTex { Width = 192; Height = 108; Format = R16F; };
	texture2D MoPrevTex { Width = 192; Height = 108; Format = R16F; };
	sampler2D MoScene { Texture = MoSceneTex; };
	sampler2D MoScenePoint { Texture = MoSceneTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };
	sampler2D MoPrev { Texture = MoPrevTex; };

	float4 MotionDownPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float2 o = float2(0.25 / 192.0, 0.25 / 108.0);
		float l = dot(tex2Dlod(ColorLinear, float4(uv - o, 0.0, 0.0)).rgb
		            + tex2Dlod(ColorLinear, float4(uv + float2(o.x, -o.y), 0.0, 0.0)).rgb
		            + tex2Dlod(ColorLinear, float4(uv + float2(-o.x, o.y), 0.0, 0.0)).rgb
		            + tex2Dlod(ColorLinear, float4(uv + o, 0.0, 0.0)).rgb, LUMA601) * 0.25;
		return float4(l, 0.0, 0.0, 1.0);
	}

	float MotionSAD(float sc[MO_TAPS], float2 gs[MO_TAPS], float2 off)
	{
		float sum = 0.0;
		float n = 1e-4;
		[loop]
		for (int t = 0; t < MO_TAPS; ++t)
		{
			float2 q = gs[t] + off;
			float inside = (q.x > 0.02 && q.x < 0.98 && q.y > 0.02 && q.y < 0.98) ? 1.0 : 0.0;
			sum += abs(sc[t] - tex2Dlod(MoPrev, float4(q, 0.0, 0.0)).x) * inside;
			n += inside;
		}
		return sum / n;
	}

#if __RENDERER__ < 0xa000
	// Direct3D 9 cannot index an array inside a loop: every offset reads its taps again, on a 6 x 4 grid that keeps
	// the pass within the shader model 3 instruction budget.
	static const int MO9_TAPS_X = 6;
	static const int MO9_TAPS_Y = 4;

	float MotionSAD9(float2 off)
	{
		float sum = 0.0;
		float n = 1e-4;
		[loop]
		for (int j0 = 0; j0 < MO9_TAPS_Y; ++j0)
		{
			[loop]
			for (int i0 = 0; i0 < MO9_TAPS_X; ++i0)
			{
				float2 g = float2(0.1 + 0.8 * (i0 + 0.5) / MO9_TAPS_X, 0.1 + 0.8 * (j0 + 0.5) / MO9_TAPS_Y);
				float2 q = g + off;
				float inside = (q.x > 0.02 && q.x < 0.98 && q.y > 0.02 && q.y < 0.98) ? 1.0 : 0.0;
				sum += abs(tex2Dlod(MoScene, float4(g, 0.0, 0.0)).x - tex2Dlod(MoPrev, float4(q, 0.0, 0.0)).x) * inside;
				n += inside;
			}
		}
		return sum / n;
	}
	#define MO_SAD(off) MotionSAD9(off)
#else
	#define MO_SAD(off) MotionSAD(sc, gs, off)
#endif

	float4 MotionEstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
#if __RENDERER__ >= 0xa000
		float sc[MO_TAPS];
		float2 gs[MO_TAPS];
		[loop]
		for (int j0 = 0; j0 < MO_TAPS_Y; ++j0)
		{
			[loop]
			for (int i0 = 0; i0 < MO_TAPS_X; ++i0)
			{
				int t = j0 * MO_TAPS_X + i0;
				gs[t] = float2(0.1 + 0.8 * (i0 + 0.5) / MO_TAPS_X, 0.1 + 0.8 * (j0 + 0.5) / MO_TAPS_Y);
				sc[t] = tex2Dlod(MoScene, float4(gs[t], 0.0, 0.0)).x;
			}
		}
#endif
		float2 texel = float2(1.0 / 192.0, 1.0 / 108.0);
		float sadZero = MO_SAD(float2(0.0, 0.0));
		float2 best = float2(0.0, 0.0);
		float sadBest = sadZero;
		[loop]
		for (int j = -4; j <= 4; ++j)
		{
			[loop]
			for (int i = -4; i <= 4; ++i)
			{
				float2 off = float2(i, j) * (4.0 * texel);
				float s = MO_SAD(off);
				if (s < sadBest)
				{
					sadBest = s;
					best = off;
				}
			}
		}
		float2 coarse = best;
		[loop]
		for (int j2 = -2; j2 <= 2; ++j2)
		{
			[loop]
			for (int i2 = -2; i2 <= 2; ++i2)
			{
				float2 off = coarse + float2(i2, j2) * texel;
				float s = MO_SAD(off);
				if (s < sadBest)
				{
					sadBest = s;
					best = off;
				}
			}
		}
		// The picture moved by -best: this frame at g matches the last one at g + best.
		float conf = saturate(MO_CONF_GAIN * (sadZero - sadBest) / max(sadZero, 1e-4));
		return float4(-best, conf, float(FrameCount % 8388608u));
	}

	// The shift for the motion blur. The estimate is right to a texel or two but its confidence swings 0.2..0.6
	// from frame to frame, and the blur scaled by it pumped its smear length on a steady turn (29.09). Here a
	// trusted shift (MO_TRUST) is taken whole and eased in over MO_SMOOTH_TIME; an untrusted one or a one-texel
	// jitter of a still camera eases toward zero. On a replay of a recorded turn the smear follows the true
	// shift within 1.3 texels of 192, against 5.8 before.
	static const float MO_TRUST = 0.12;
	static const float MO_SMOOTH_TIME = 0.048;   // seconds: half the way per frame at 30 frames a second

	texture2D MoSmoothPrevTex { Width = 1; Height = 1; Format = RGBA32F; };
	sampler2D MoSmoothPrev { Texture = MoSmoothPrevTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	float4 MotionSmoothPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 m = tex2Dfetch(LegionGUMotionS, int2(0, 0));
		float4 s = tex2Dfetch(MoSmoothPrev, int2(0, 0));
		float age = float((FrameCount % 8388608u + 8388608u - uint(s.w + 0.5) % 8388608u) % 8388608u);
		float2 prev = age <= 2.0 ? s.xy : float2(0.0, 0.0);
		bool trusted = m.z >= MO_TRUST && length(m.xy * float2(192.0, 108.0)) > 1.01;
		float2 target = trusted ? m.xy : float2(0.0, 0.0);
		return float4(lerp(prev, target, Rate(FrameSeconds(), MO_SMOOTH_TIME)), 0.0, float(FrameCount % 8388608u));
	}

	float4 MotionSmoothSavePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return tex2Dfetch(LegionGUMoSmoothS, int2(0, 0));
	}

	float4 MotionSavePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return tex2Dfetch(MoScenePoint, int2(pos.xy));
	}

	float4 FogStatePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		int texel = int(pos.x);
		float4 prev0 = tex2Dfetch(FogPrev, int2(0, 0));
		float4 prev1 = tex2Dfetch(FogPrev, int2(1, 0));
		bool seeded = prev0.w > 0.5;
		float dt = FrameSeconds();

		if (texel == 4)
		{
			float4 prev4 = tex2Dfetch(FogPrev, int2(4, 0));
			float4 r0 = tex2Dfetch(RaysPrev, int2(0, 0));
			uint stamp = uint(tex2Dfetch(RaysPrev, int2(6, 0)).y + 0.5);
			float age = float((FrameCount + STAMP_MOD - stamp % STAMP_MOD) % STAMP_MOD);
			bool live = r0.w > 0.5 && age <= STAMP_LAG;
			float share = SunMode == 0 ? saturate(tex2Dfetch(RaysPrev, int2(3, 0)).z) : 0.0;
			// The glow in the fog rides with the camera (mv4), so a turn never leaves it behind; the eased part
			// (SUN_GLIDE_POS, SUN_GLIDE_STR) is only the genuine jumps — the sun found, lost or re-found — and
			// those must come in like light through clouds, not in one frame.
			float2 mv4 = LegionGUMotionUV();
			float2 sun = live ? tex2Dfetch(RaysPrev, int2(5, 0)).xy : prev4.xy + mv4;
			float4 target = float4(sun, live ? share : prev4.z, live ? 1.0 : 0.0);
			if (!seeded)
				return target;
			// The strength rises at SUN_GLIDE_STR and falls at SUN_GLIDE_OUT: finding the sun lights the glow in
			// well under a second, losing it lets the frame-wide light die out slowly.
			float tauStr = max(target.z, target.w) > max(prev4.z, prev4.w) ? SUN_GLIDE_STR : SUN_GLIDE_OUT;
			return float4(lerp(prev4.xy + mv4, target.xy, Rate(dt, SUN_GLIDE_POS)), lerp(prev4.zw, target.zw, Rate(dt, tauStr)));
		}

		float4 depthState = DepthDecide(ScanDepth(), prev1, seeded, dt);
		if (texel == 1)
			return depthState;

		float reversed = EffectiveReversed(depthState.w);
		float farFrom = FogSampleFrom * FAR_LAND_SHARE;
		// While the camera turns fast the frame is new every moment; the fog colour and the openness hold and
		// settle after the turn, instead of pumping through every colour they pass on the way.
		float adaptSlow = 1.0 + 3.0 * saturate(length(LegionGUMotionUV()) * 30.0);

		if (texel == 6)
			return GroundPlane(reversed, depthState, tex2Dfetch(FogPrev, int2(6, 0)), seeded, dt);

		if (texel == 7)
		{
			float now = LegionGUState(2u) ? 1.0 : 0.0;
			float4 p7 = seeded ? tex2Dfetch(FogPrev, int2(7, 0)) : float4(now, LegionGUState(4u) ? 1.0 : 0.0, 0.0, 1.0);
			float e = lerp(p7.x, now, Rate(dt, now > p7.x ? INSIDE_IN : INSIDE_OUT));
			e = e > 0.999 ? 1.0 : (e < 0.001 ? 0.0 : e);
			// y: the flight share, eased the same way (1.6.9). Taking off or landing on a tower top flipped the
			// game's bit and the mist snapped between full and «Туман с высоты» in one frame.
			float fly = LegionGUState(4u) ? 1.0 : 0.0;
			float f = lerp(p7.y, fly, Rate(dt, FLIGHT_EASE));
			f = f > 0.999 ? 1.0 : (f < 0.001 ? 0.0 : f);
			return float4(e, f, 0.0, 1.0);
		}

		if (texel == 8)
		{
			// The facing, eased as a unit vector so the wrap at north is no jump (1.7.1). The strip's 64 steps
			// land a few times a second; raw, each step shifted the mist drift sideways in a visible chunk.
			float raw = LegionGUFacingRad();
			float2 now8 = float2(cos(raw), sin(raw));
			float4 p8 = tex2Dfetch(FogPrev, int2(8, 0));
			float2 v8 = seeded ? lerp(p8.xy, now8, Rate(dt, 0.4)) : now8;
			float l8 = length(v8);
			// z: how far «Ветер» has carried the fog pattern, radians of azimuth, summed here so a slider change
			// alters the speed and never makes the pattern jump (05.12.2026).
			float w8 = seeded ? p8.z + WIND_SPEED * LegionGUValue(LEGIONGU_CTL_MIST_FLOW, 0.0) * 0.01 * dt : 0.0;
			w8 -= 6.2831853 * floor(w8 / 6.2831853);
			return float4(l8 > 1e-4 ? v8 / l8 : now8, w8, 1.0);
		}

		// The frame's average; the far land weighted by distance and by the square of its brightness, so the
		// farthest and brightest land wins (farN counts it without the weights, for the confidence); the mean
		// brightness of the sky without the sun.
		float3 sumC = float3(0.0, 0.0, 0.0);
		float3 farWC = float3(0.0, 0.0, 0.0);
		float farW = 0.0;
		float farN = 0.0;
		float3 skyC = float3(0.0, 0.0, 0.0);
		float skyN = 0.0;
		float3 nearC = float3(0.0, 0.0, 0.0);
		float nearN = 0.0;
		float farRowMax = 0.0;
		float skyAll = 0.0;
		[loop]
		for (int j = 0; j < GRID_Y; ++j)
		{
			float rowFar = 0.0;
			LEGIONGU_UNROLL
			for (int i = 0; i < GRID_X; ++i)
			{
				float2 g = GridUV(i, j);
				float3 c = tex2Dlod(ColorPoint, float4(g, 0.0, 0.0)).rgb;
				float l = dot(c, LUMA601);
				sumC += c;

				float u = DepthU(RawDepth(g), reversed);
				float z = Yards(u);
				bool sky = IsSky(u);
				float n = sky ? 0.0 : saturate(z / farFrom - 1.0);
				float w = n * min(z / farFrom, FAR_WEIGHT_CAP) * (l * l + 1e-4);
				farN += n;
				farW += w;
				farWC += c * w;
				float s = (sky && l < SKY_WHITE) ? 1.0 : 0.0;
				skyC += c * s;
				skyN += s;
				float near = (!sky && z < NEAR_LAND) ? 1.0 : 0.0;
				nearC += c * near;
				nearN += near;
				rowFar += sky ? 1.0 : saturate((z - ENCL_NEAR) / (ENCL_FAR - ENCL_NEAR));
				skyAll += sky ? 1.0 : 0.0;
			}
			farRowMax = max(farRowMax, rowFar / float(GRID_X));
		}
		float3 average = sumC / float(GRID_X * GRID_Y);
		if (texel == 2)
		{
			bool known = nearN > FOG_KEY_TAPS && depthState.y > 0.5;
			float4 key = known ? float4(nearC / nearN, 1.0) : float4(tex2Dfetch(FogPrev, int2(2, 0)).rgb, 0.0);
			return seeded ? lerp(tex2Dfetch(FogPrev, int2(2, 0)), key, Rate(dt, FogColourAdapt * adaptSlow)) : key;
		}
		if (texel == 5)
		{
			float4 prev5 = tex2Dfetch(FogPrev, int2(5, 0));
			float overcast = seeded ? prev5.x : 0.0;
			float grey = seeded ? prev5.y : 0.0;
			if (skyN >= WEATHER_SKY_TAPS && depthState.y > 0.5)
			{
				float3 s = skyC / skyN;
				float mx = max(s.r, max(s.g, s.b));
				float sat = (mx - min(s.r, min(s.g, s.b))) / max(mx, 1e-3);
				float sunSeen = SunMode == 0 ? saturate(tex2Dfetch(RaysPrev, int2(3, 0)).z) : 0.0;
				// The grey sky itself, and the weather mood's copy discounted by a seen sun. The rays read the first:
				// in the rain the finder follows a bright cloud and calls it a sun, and that very mistake zeroed the
				// discounted copy, so the shafts kept beating through the rain.
				float base = (1.0 - smoothstep(WEATHER_SAT_GREY, WEATHER_SAT_CLEAR, sat))
							 * smoothstep(WEATHER_LUM_LO, WEATHER_LUM_HI, dot(s, LUMA601));
				float target = base * (1.0 - sunSeen);
				overcast = seeded ? lerp(prev5.x, target, Rate(dt, WEATHER_TIME)) : target;
				grey = seeded ? lerp(prev5.y, base, Rate(dt, WEATHER_TIME)) : base;
			}
			return float4(overcast, grey, 0.0, 1.0);
		}

		// The horizon colour, from the sky right above far land in each grid column.
		float3 horWC = float3(0.0, 0.0, 0.0);
		float horW = 0.0;
		[loop]
		for (int i1 = 0; i1 < GRID_X; ++i1)
		{
			float3 hc;
			float hw;
			HorizonTap(i1, reversed, hc, hw);
			horWC += hc * hw;
			horW += hw;
		}
		float3 horizon = horWC / max(horW, 1e-6);
		float horConf = saturate(horW / HORIZON_FULL) * depthState.y;
		if (texel == 3)
		{
			float4 prev3 = tex2Dfetch(FogPrev, int2(3, 0));
			float open = seeded ? lerp(prev3.x, horConf, Rate(dt, FogColourAdapt * adaptSlow)) : horConf;
			float openNow = max(saturate((farRowMax - ENCL_ROW_LO) / (ENCL_ROW_HI - ENCL_ROW_LO)), saturate(skyAll / (ENCL_SKY * GRID_X * GRID_Y)));
			float enclosedNow = 1.0 - openNow;
			float held = seeded ? prev3.y : 0.0;
			float tau = enclosedNow > held ? ENCL_TIME : ENCL_OPEN_TIME;
			float enclosed = depthState.y > 0.5 ? (seeded ? lerp(held, enclosedNow, Rate(dt, tau)) : enclosedNow) : held;
			return float4(open, enclosed, farRowMax, 1.0);
		}

		// Second pass over the horizon taps: taps more than FOG_OUTLIER from the first average are left out,
		// so the glow of a low sun or a window over the sky does not pull the colour. If less than half the
		// weight is kept, the first average stays.
		if (horW > 1e-6)
		{
			float3 keptWC = float3(0.0, 0.0, 0.0);
			float keptW = 0.0;
			[loop]
			for (int i2 = 0; i2 < GRID_X; ++i2)
			{
				float3 hc;
				float hw;
				HorizonTap(i2, reversed, hc, hw);
				hw *= (length(hc - horizon) <= FOG_OUTLIER && dot(hc - horizon, LUMA601) <= FOG_GLOW_KEEP) ? 1.0 : 0.0;
				keptW += hw;
				keptWC += hc * hw;
			}
			if (keptW >= FOG_KEPT_MIN * horW)
				horizon = keptWC / keptW;
		}

		// Without a horizon: the far land (3% of the taps is full confidence), else the frame's own average
		// (indoors, or no depth). Its colour is the engine fog's hue, but trees seen through the fog are darker
		// than the fog itself, so it is lifted to FOG_SKY_FLOOR of the sky's brightness: daylight in the air.
		// Where no sky is seen (indoors, a closed canopy) the land keeps its own tone.
		float farConf = saturate(farN / (0.03 * GRID_X * GRID_Y)) * depthState.y;
		float skyConf = saturate(skyN / SKY_TAPS_FULL) * depthState.y;
		float3 skyMean = skyC / max(skyN, 1.0);
		float skyLum = dot(skyMean, LUMA601);
		float3 skyPale = lerp(skyMean, float3(skyLum, skyLum, skyLum), FOG_SKY_PALE);
		float3 land = lerp(lerp(average, skyPale, skyConf), farWC / max(farW, 1e-8), farConf);
		float floorL = FOG_SKY_FLOOR * skyLum * skyConf;
		land *= clamp(floorL / max(dot(land, LUMA601), 1e-4), 1.0, FOG_LIFT_MAX);

		// The horizon wins when it is in view (HORIZON_FULL columns are full confidence).
		// At night the fog takes the colour of the land, not of the glow at the horizon: whenever the horizon came into
		// view the fog over all the land turned light and the frame went milky.
		float3 target = saturate(lerp(land, horizon, horConf * (1.0 - LegionGUNight())));

		float3 colour = seeded ? lerp(prev0.rgb, target, Rate(dt, FogColourAdapt * adaptSlow)) : target;
		return float4(colour, 1.0);
	}

	float4 FogSavePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return tex2Dfetch(FogCur, int2(pos.xy));
	}

	float4 FogDebug(float4 c, float2 uv, float4 state0, float4 depthState)
	{
		float3 o = c.rgb;
		float reversed = EffectiveReversed(depthState.w);

		if (DebugView == DBG_DEPTH)
		{
			// Log scale, so near and far both show without knowing the planes: near white, sky black.
			float u = DepthU(RawDepth(uv), reversed);
			float g = IsSky(u) ? 0.0 : saturate(1.0 + log2(max(u, 1e-12)) / 20.0);
			o = float3(g, g, g);
		}
		else if (DebugView == DBG_BANDS)
		{
			float u = DepthU(RawDepth(uv), reversed);
			if (IsSky(u))
			{
				o = float3(0.25, 0.45, 0.90);
			}
			else
			{
				float z = Yards(u);
				float g = 0.12;
				if (z < DebugRange)
				{
					g = frac(floor(z / 25.0) * 0.5) < 0.25 ? 0.90 : 0.50;
					g *= 1.0 - 0.5 * z / DebugRange;
				}
				o = float3(g, g, g) * (0.6 + 0.4 * dot(c.rgb, LUMA601));
			}
		}
		else if (DebugView == DBG_AMOUNT)
		{
			float t = FogDial();
			float2 a = t > 0.0 ? FogAmount(uv, t, depthState, tex2Dfetch(FogCur, int2(3, 0))) : float2(0.0, 0.0);
			o = float3(a.x + a.y, a.x + a.y, a.x + a.y);
		}
		else
		{
			// The normal fogged image, with four swatches: the source colour, the fog after desaturate and
			// darken, the haze at the camera, and the fog right at the sun.
			float t = FogDial();
			float3 srcColour = FogSourceColour(state0);
			float3 fogColour = FogColourOut(srcColour, t);
			float4 key = tex2Dfetch(FogCur, int2(2, 0));
			if (t > 0.0)
				o = FogBlend(c.rgb, FogAmount(uv, t, depthState, tex2Dfetch(FogCur, int2(3, 0))), fogColour, key, SunInFog(uv));
			float2 h = float2(uv.x * ASPECT, uv.y);
			if (h.y > 0.03 && h.y < 0.13)
			{
				if (h.x > 0.03 && h.x < 0.13)
					o = srcColour;
				else if (h.x > 0.14 && h.x < 0.24)
					o = fogColour;
				else if (h.x > 0.25 && h.x < 0.35)
					o = FogHazeColour(fogColour, key);
				else if (h.x > 0.36 && h.x < 0.46)
					o = FogLitMix(fogColour, 1.0, 1.0);
			}
		}

		if (DebugView != DBG_COLOUR && depthState.y < 0.5 && OnBorder(uv))
			o = float3(1.0, 0.1, 0.1);
		return float4(o, c.a);
	}

	// The low mist: height fog in a layer over the ground plane of texel 6 (see GroundPlane). The height of a
	// point over the plane, in plane units: q = z (y - hy) + 1 / K, where 1 / K is the camera's own height. Along
	// the line of sight q runs linearly from the camera's to the pixel's; the density exp(-q / MIST_HEIGHT)
	// averaged over it, times the distance past MIST_START, is the optical depth. Land below the plane (a valley,
	// water under a cliff) gets the densest mist, hills and walls above it little. The height uses the distance
	// only up to MIST_FAR: farther, a small error of the horizon would move the mist by a lot. m = (layer thickness,
	// start in yards, density per yard, largest opacity) from «Низовой туман» (how much) and «Плотность» (how thick).
	static const float MIST_HEIGHT = 6.0;     // thickness of the layer in plane units at «Низовой туман» 50, about 4 yards
	static const float MIST_FAR = 40.0;       // yards: heights of points farther than this are scaled down (the plane is sure only near)
	static const float NIGHT_HAZE_CUT = 0.6;  // share of the near haze taken away at night by the game's clock
	static const float MIST_EYE = 4.0;        // plane units: the fixed height the line of sight starts from, about eye level
	static const float MIST_CLUTTER = 3.0;    // plane units, about 2 yards: grass and mobs this high take the ground's mist
	static const float2 MIST_HIGH = float2(30.0, 70.0); // camera height (plane units) where the mist fades out: from the air the land stays clear
	static const float MIST_DEEP = 1.0;       // below the plane the density grows to e^MIST_DEEP and stops
	static const float MIST_DENSITY = 0.015;  // per yard on the ground at 50 and 50: about 45% at 100 yards on flat land
	static const float MIST_DENSITY_SPAN = 6.0; // «Плотность» 0..100 scales it by 2^-3 .. 2^3
	static const float MIST_START = 15.0;     // yards clear around the player at «Низовой туман» 50: 25 at 0, 6 at 100
	static const float2 MIST_MAX = float2(0.55, 0.97);  // largest opacity at «Плотность» 0 and 100: at 100 cotton wool
	static const float2 MIST_PALE = float2(0.3, 0.75);  // share of white in the mist colour, the same ends
	static const float2 MIST_LIFT = float2(1.05, 1.3);  // how much brighter than the fog the white is

	// The weather mood under a full overcast (see texel 5).
	static const float WEATHER_FOG = 0.25;    // the fog dial grows by this share
	static const float3 WEATHER_COOL = float3(0.95, 1.0, 1.07);
	static const float WEATHER_TINT = 0.6;    // share of the cool grey in the fog colour
	static const float WEATHER_IMAGE_TINT = 0.5;
	static const float WEATHER_SOFT = 0.1;    // contrast taken away around WEATHER_PIVOT
	static const float WEATHER_PIVOT = 0.4;
	// «Утренний туман» 100 at the peak of the dawn (see FogMorning).
	static const float MORNING_FOG = 1.0;     // the fog dial doubles
	static const float MORNING_MIST = 2.0;    // the ground mist lies three times as dense

	float MistAt(float2 uv, float reversed, float4 ground, float4 m, float2 pat)
	{
		float u = DepthU(RawDepth(uv), reversed);
		float sky = SkyShare(u);
		if (sky >= 1.0)
			return 0.0;
		float z = Yards(u);
		float qc = 1.0 / max(ground.y, 1e-4);
		// The height of the point, exact for the ground at any distance (0), and scaled by min(z, MIST_FAR) / z above it,
		// so an error of the horizon moves far points by at most MIST_FAR times it. The line of sight starts at a fixed
		// eye height MIST_EYE, not at the camera: the camera orbits the character and rises as it tilts down, and the mist
		// must not thicken and thin with every tilt.
		float qp = min(z, MIST_FAR) * ((1.0 - 2.0 * uv.y) - ground.x + qc / max(z, 1e-3));
		// Grass, a bush or a mob stands a yard or two over the ground and took less mist than the ground right behind
		// it, so the meadow poked out of the mist like cut-outs (owner, 05.12.2026). Up to MIST_CLUTTER over the plane
		// counts as the ground; higher land still thins the mist.
		qp = qp > 0.0 ? max(qp - MIST_CLUTTER, 0.0) : qp;
		float a = MIST_EYE / m.x;
		float b = max(qp / m.x, -MIST_DEEP);
		float density = abs(b - a) > 1e-3 ? (exp(-a) - exp(-b)) / (b - a) : exp(-a);
		// The patches and the wind, the same as the distance fog's (see FogPattern), so both layers drift together.
		float tau = m.z * max(z - m.y, 0.0) * density * (1.0 + pat.x * FogPattern(pat.y - uv.x * FovH(), log2(max(z, 1.0))));
		return m.w * (1.0 - exp(-tau)) * (1.0 - sky) * ground.z;
	}

	float4 FogApplyPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 c = tex2Dfetch(ColorPoint, int2(pos.xy));
		float4 state0 = tex2Dfetch(FogCur, int2(0, 0));
		float4 depthState = tex2Dfetch(FogCur, int2(1, 0));

		if (DebugView >= DBG_DEPTH && DebugView <= DBG_COLOUR)
			return FogDebug(c, uv, state0, depthState);
		// /gu check from the game chat: the depth view without opening the ReShade window.
		if (LegionGUCheckView() && !LegionGUInStrip(pos.xy))
		{
			float cu = DepthU(RawDepth(uv), EffectiveReversed(depthState.w));
			float3 cd = IsSky(cu) ? float3(0.0, 0.0, 0.0) : float3(1.0, 1.0, 1.0) * saturate(1.0 - Yards(cu) / 300.0);
			if (depthState.y < 0.5 && OnBorder(uv))
				cd = float3(1.0, 0.1, 0.1);
			return float4(cd, c.a);
		}

		if (!LegionGUOn(2u) || LegionGUInStrip(pos.xy))
			return c;

		float4 view = tex2Dfetch(FogCur, int2(3, 0));
		float weather = LegionGUFlag(16u, WeatherMood) ? tex2Dfetch(FogCur, int2(5, 0)).x * (1.0 - 0.5 * view.y) : 0.0;
		float morning = FogMorning();
		float t = FogDial() * (1.0 + WEATHER_FOG * weather) * (1.0 + MORNING_FOG * morning);
		float2 a = t > 0.0 ? FogAmount(uv, t, depthState, view) : float2(0.0, 0.0);
		// A protected interface rectangle keeps the game-composited colour. The world's depth under it cannot put fog,
		// low mist or weather over a window (01.10).
		float keepUI = 1.0 - UIDrawn(uv, c.rgb);
		// Night air is clear: the haze at the camera (a.y) took the contrast out of every lit street and square and made
		// them look soapy. The distance fog stays.
		a.y *= 1.0 - NIGHT_HAZE_CUT * LegionGUNight();

		// The low mist, two depth taps like the fog's four, so its edge on a silhouette is soft too.
		float mist = 0.0;
		float4 ground = tex2Dfetch(FogCur, int2(6, 0));
		float amount = LegionGUValue(LEGIONGU_CTL_MIST, MistAmount) * 0.01;
		float thick = LegionGUValue(LEGIONGU_CTL_MIST_DENSITY, MistDensity) * 0.01;
		float4 m = float4(MIST_HEIGHT * lerp(0.5, 1.4, amount), amount < 0.5 ? lerp(25.0, MIST_START, amount * 2.0) : lerp(MIST_START, 6.0, amount * 2.0 - 1.0),
		                  MIST_DENSITY * 2.0 * amount * exp2(MIST_DENSITY_SPAN * (thick - 0.5)), lerp(MIST_MAX.x, MIST_MAX.y, thick));
		// In the rain (2.0.3) the ground mist rises higher and lies thicker, as wet air does.
		float rainMist = LegionGUStyleBit(32, true) ? saturate(tex2Dfetch(FogCur, int2(5, 0)).x) : 0.0;
		m.x *= 1.0 + RAIN_MIST_HEIGHT * rainMist;
		m.z *= 1.0 + RAIN_MIST_DENSE * rainMist;
		m.w = lerp(m.w, min(1.0, m.w * RAIN_MIST_MAX), rainMist);
		m.z *= 1.0 + MORNING_MIST * morning;
		// «Туман с высоты»: how much of the mist stays when the eye is high over the ground plane, on a cliff
		// or in the air. At 0 the land below is clear (the old look), at 100 the valley keeps its blanket
		// however high the camera stands. In flight the game's word scales it the same way.
		float high = LegionGUValue(LEGIONGU_CTL_MIST_HIGH, MistHighAmount) * 0.01;
		m.w *= lerp(1.0 - smoothstep(MIST_HIGH.x, MIST_HIGH.y, 1.0 / max(ground.y, 1e-4)), 1.0, high);
		// The game knows better: no low mist indoors (eased at the door, texel 7), and in flight only as much as
		// «Туман с высоты» keeps.
		float4 inside = tex2Dfetch(FogCur, int2(7, 0));
		m.w *= 1.0 - inside.x;
		m.w *= lerp(1.0, high, inside.y);
		if (amount > 0.0 && m.w > 0.0 && ground.z > 0.0 && depthState.y > 0.5 && depthState.x > 0.0)
		{
			float reversed = EffectiveReversed(depthState.w);
			float2 o = 0.45 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
			float2 pat = FogPat();
#if LEGIONGU_LITE
			mist = MistAt(uv, reversed, ground, m, pat);
#else
			mist = 0.5 * (MistAt(uv - o, reversed, ground, m, pat) + MistAt(uv + o, reversed, ground, m, pat));
#endif
			mist *= depthState.x * (1.0 - smoothstep(0.6, 0.95, view.y)) * keepUI;
		}
		if (a.x + a.y <= 0.0 && mist <= 0.0 && weather <= 0.0)
			return c;

		float3 fogColour = FogColourOut(FogSourceColour(state0), t);
		fogColour = lerp(fogColour, dot(fogColour, LUMA601) * WEATHER_COOL, WEATHER_TINT * weather);
		float4 key = tex2Dfetch(FogCur, int2(2, 0));
		float2 sun = SunInFog(uv);
		float3 o3 = a.x + a.y > 0.0 ? FogBlend(c.rgb, a, fogColour, key, sun) : c.rgb;
		if (mist > 0.0)
		{
			float3 mc = FogLitMix(fogColour, sun.x, sun.x);
			// At night the mist stays the dark colour of the night air: lifted to white it turned the frame milky.
			float day = 1.0 - LegionGUNight();
			mc = saturate(lerp(mc, dot(mc, LUMA601) * lerp(1.0, lerp(MIST_LIFT.x, MIST_LIFT.y, thick), day), lerp(MIST_PALE.x, MIST_PALE.y, thick) * day));
			o3 = lerp(o3, mc, mist);
		}
		if (weather > 0.0)
		{
			o3 = lerp(o3, (o3 - WEATHER_PIVOT) * (1.0 - WEATHER_SOFT) + WEATHER_PIVOT, weather);
			o3 *= lerp(float3(1.0, 1.0, 1.0), WEATHER_COOL, WEATHER_IMAGE_TINT * weather);
			// The distant lightning of 1.6.8 is gone (05.12.2026): the sky colour cannot tell a storm from a grey
			// day, so the far land and the sky blinked every 7 to 22 seconds under any overcast (owner).
			// Weather also leaves a protected interface rectangle exactly as the game drew it.
			o3 = lerp(c.rgb, o3, keepUI);
		}
		return float4(o3, c.a);
	}

	// ---------------------------------------------------------------------------------------------------
	// LegionGURays
	// ---------------------------------------------------------------------------------------------------

	struct SunInfo
	{
		float2 p;          // where the blur converges, texture space, clamped to 3 units from the centre
		float2 e;          // where "near the sun" is measured from: the sun on screen, else the edge crossing
		float2 away;       // unit direction away from the sun, in screen heights mapped back to texture space
		float par;         // share of the blur that runs parallel along 'away'
		float lengthFrac;  // blur length as a share of each pixel's way to p
	};

	// The original's Finish() for a sun at texture-space point p in front of the camera (gather +1).
	SunInfo Finish(float2 sun)
	{
		SunInfo s;
		float2 p = sun;
		float2 t = sun - 0.5;
		float2 d = t;
		float dl = length(d);
		if (dl > 3.0)
		{
			p = 0.5 + d * (3.0 / dl);
			d = p - 0.5;
		}

		bool onScreen = p.x >= 0.0 && p.x <= 1.0 && p.y >= 0.0 && p.y <= 1.0;
		float ax = abs(t.x) > 1e-6 ? 0.5 / abs(t.x) : 1e9;
		float ay = abs(t.y) > 1e-6 ? 0.5 / abs(t.y) : 1e9;
		s.p = p;
		s.e = onScreen ? p : 0.5 + t * min(ax, ay);

		float2 h = float2(t.x * ASPECT, t.y);
		float hl = length(h);
		s.away = hl > 1e-5 ? float2(-(h.x / hl) / ASPECT, -(h.y / hl)) : float2(0.0, 1.0);
		s.par = RaysParallel * saturate(hl / 0.05);

		float dh = length(float2(d.x * ASPECT, d.y));
		s.lengthFrac = RaysLength;
		if (dh > 1e-4 && RaysMaxLength / dh < s.lengthFrac)
			s.lengthFrac = RaysMaxLength / dh;
		// The player's length dial (1.7.1): 50 the built-in look, 0 half, 100 half again as long. The blur
		// clamps its own share at 0.98, so a long dial cannot smear past the sun.
		s.lengthFrac *= lerp(0.5, 1.5, LegionGUValue(LEGIONGU_CTL_RAYS_REACH, 50.0) * 0.01);
		return s;
	}

	// This frame's sun. While Auto follows a bright hole in geometry the rays converge the eased lift above it
	// (see SunStep), and "near the sun" is still measured from the hole.
	SunInfo CurrentSun()
	{
		float2 sun = float2(SunX, SunY);
		float lift = 0.0;
		if (SunMode == 0)
		{
			sun = tex2Dfetch(RaysCur, int2(0, 0)).xy;
			lift = tex2Dfetch(RaysCur, int2(3, 0)).z >= 0.5 ? tex2Dfetch(RaysCur, int2(5, 0)).z : 0.0;
		}
		SunInfo s = Finish(sun - float2(0.0, lift));
		s.e = Finish(sun).e;
		return s;
	}

	// Air along the line of sight of one depth tap (see AIR_NEAR): land from 0 at AIR_NEAR to AIR_LAND at
	// AIR_FULL yards, and 1 for the sky, an endless line of air. In-scattered light grows with the air in front
	// of the pixel, so near trunks stay dark in front of the lit haze.
	float AirAt(float u)
	{
		float land = AIR_LAND * smoothstep(AIR_NEAR, AIR_FULL, Yards(u));
		return lerp(land, 1.0, SkyShare(u));
	}

	// The air in front of the pixel at full resolution (2.0): four depth taps at the pixel corners, like the fog
	// (see FogAmount). Read from the downsampled scene, the air of the sky reached a pixel or two over the edge of
	// every trunk and roof, and the shafts drew a lit fringe along the silhouette.
	float AirHere(float2 uv, float reversed)
	{
		float2 o = 0.45 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		return 0.25 * (AirAt(DepthU(RawDepth(uv + float2(-o.x, -o.y)), reversed)) + AirAt(DepthU(RawDepth(uv + float2(o.x, -o.y)), reversed))
		              + AirAt(DepthU(RawDepth(uv + float2(-o.x, o.y)), reversed)) + AirAt(DepthU(RawDepth(uv + float2(o.x, o.y)), reversed)));
	}

	// Pass 1: the downsampled scene, without the UI mask: the sun finder, the peak and the sky ring see the sky
	// as it is, so a sun under a masked corner is still found. Only the ray source (pass 4) applies the mask.
	// The colour is the average of the pixel block (LEGIONGU_COLOUR_TAPS bilinear taps per axis), so thin sky
	// gaps in foliage count on every frame at any even downscale. Alpha is the sky share from depth. Without
	// depth it is 0: nothing is known to be sky, so Auto finds no sun (a torch or a spell in the upper half of
	// a dark dungeon would pass for one) and the sky gate stays off.
	float4 RaysDownPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float2 px = float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float3 c = float3(0.0, 0.0, 0.0);
		LEGIONGU_UNROLL
		for (int j = 0; j < LEGIONGU_COLOUR_TAPS; ++j)
		{
			LEGIONGU_UNROLL
			for (int i = 0; i < LEGIONGU_COLOUR_TAPS; ++i)
			{
				float2 o = ((float2(i, j) + 0.5) / float(LEGIONGU_COLOUR_TAPS) - 0.5) * float(LEGIONGU_RAYS_DOWNSCALE);
				c += tex2Dlod(ColorLinear, float4(uv + o * px, 0.0, 0.0)).rgb;
			}
		}
		c /= float(LEGIONGU_COLOUR_TAPS * LEGIONGU_COLOUR_TAPS);

		float4 depthState = tex2Dfetch(RaysPrev, int2(2, 0));
		float sky = 0.0;
		if (depthState.y > 0.5)
		{
			float reversed = EffectiveReversed(depthState.w);
			LEGIONGU_UNROLL
			for (int j2 = 0; j2 < LEGIONGU_SKY_TAPS; ++j2)
			{
				LEGIONGU_UNROLL
				for (int i2 = 0; i2 < LEGIONGU_SKY_TAPS; ++i2)
				{
					float2 o = ((float2(i2, j2) + 0.5) / float(LEGIONGU_SKY_TAPS) - 0.5) * float(LEGIONGU_RAYS_DOWNSCALE);
					float u = DepthU(RawDepth(uv + o * px), reversed);
					sky += IsSky(u) ? 1.0 : 0.0;
				}
			}
			sky /= float(LEGIONGU_SKY_TAPS * LEGIONGU_SKY_TAPS);
		}
		return float4(c, sky);
	}

	// Brightness of a scene texel for the peak: luminance, times the sky share when the sky gate is on.
	float PeakLuma(int2 xy, bool skyGate)
	{
		float4 s = tex2Dfetch(RaysScenePoint, xy);
		float l = dot(s.rgb, LUMA601);
		return skyGate ? l * s.a : l;
	}

	// Pass 2: statistics per cell, 16 x 16 point taps over the cell's share of the scene.
	// R is the brightest tap after a 2 x 2 erosion (the darkest of the tap and its right, lower and diagonal
	// neighbours). Names, damage numbers and other text over the sky are strokes one or two pixels wide, so
	// they cannot set the peak and switch off the real sky; sky gaps and the sun are wider and still can.
	// G is the share of bright sky, counted after the same erosion: a block of quest text over the sky filled
	// cells as densely as the sun and vetoed it as a second patch (bench ui scene at 3440 x 1440, with the mask
	// on or off). B is the share of sky, A the sky edges between each tap and the next tap to
	// the right and down, per tap pair. The neighbour is a fixed share of the screen away, so A does not depend
	// on the resolution.
	// The sun is the brightest compact patch of sky relative to the rest of the sky, whatever its colour: a red
	// evening sun low in a red sky is well above that sky although far from white. SunThreshold follows last
	// frame's brightest sky (rays state texel 7 z) and never goes above SunMinLuma, so a white noon sun behaves as before.
	float SunPeakPrev()
	{
		return tex2Dfetch(RaysPrev, int2(7, 0)).z;
	}

	float SunThreshold()
	{
		float peak = SunPeakPrev();
		return peak > 0.05 ? min(SunMinLuma, SUN_REL * peak) : SunMinLuma;
	}

	float4 RaysStatsPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float thr = SunThreshold();
		float4 depthState = tex2Dfetch(RaysPrev, int2(2, 0));
		bool skyGate = RaysSkyOnly && depthState.y > 0.5;
		float2 cellSize = float2(LEGIONGU_SCENE_W / float(STATS_W), LEGIONGU_SCENE_H / float(STATS_H));
		float2 base = floor(pos.xy) * cellSize;
		float2 stride = cellSize / float(STATS_TAPS);
		int2 last = int2(LEGIONGU_SCENE_W - 1, LEGIONGU_SCENE_H - 1);

		float brightest = 0.0;
		float hot = 0.0;
		float brightSky = 0.0;
		float skyAll = 0.0;
		float edges = 0.0;
		[loop]
		for (int j = 0; j < STATS_TAPS; ++j)
		{
			LEGIONGU_UNROLL
			for (int i = 0; i < STATS_TAPS; ++i)
			{
				int2 xy = int2(base + (float2(i, j) + 0.5) * stride);
				int2 xy1 = min(xy + 1, last);
				float4 s = tex2Dfetch(RaysScenePoint, xy);
				float l = dot(s.rgb, LUMA601);
				float eroded = min(min(skyGate ? l * s.a : l, PeakLuma(int2(xy1.x, xy.y), skyGate)),
				                   min(PeakLuma(int2(xy.x, xy1.y), skyGate), PeakLuma(xy1, skyGate)));
				brightest = max(brightest, eroded);
				brightSky += eroded >= thr ? s.a : 0.0;
				// The sun disc clips in at least one channel (white at noon, red at dusk); a lighter patch in grey rain
				// clouds does not, so it can be the brightest sky and still is not the sun.
				hot = max(hot, (eroded >= thr && max(s.r, max(s.g, s.b)) >= SUN_HOT) ? (skyGate ? s.a : 1.0) : 0.0);
				skyAll += s.a;
				int2 xr = min(int2(base + (float2(i + 1, j) + 0.5) * stride), last);
				int2 xd = min(int2(base + (float2(i, j + 1) + 0.5) * stride), last);
				edges += abs(s.a - tex2Dfetch(RaysScenePoint, xr).a) + abs(s.a - tex2Dfetch(RaysScenePoint, xd).a);
			}
		}
		// w: sky edges for the canopy estimate, stored negative when the cell holds a clipped (hot) sky tap.
		float edgeShare = edges / float(2 * STATS_TAPS * STATS_TAPS);
		return float4(brightest, brightSky / float(STATS_TAPS * STATS_TAPS), skyAll / float(STATS_TAPS * STATS_TAPS), hot > 0.5 ? -(edgeShare + 1e-4) : edgeShare);
	}

	// The sun this frame: xy = the weighted centre of the cells densest in bright sky (texture space),
	// z = 1 when that patch can be the sun: dense, compact, the only dense patch, and almost white at its
	// brightest cell (see SUN_MAX_SPREAD). Otherwise xy is the pinned point.
	// w = 1 when the found patch is a bright hole in geometry and not the sun in open sky: the ring around it
	// (SUN_RING_IN to SUN_RING_OUT) is less than SUN_RING_SKY sky. Behind leaves a near-white hole is the glow
	// right next to the hidden sun, and the rays then converge GAP_LIFT above it (see SunStep).
	float4 FindSun()
	{
		float gmax = 0.0;
		[loop]
		for (int y1 = 0; y1 < STATS_H; ++y1)
		{
			LEGIONGU_UNROLL
			for (int x1 = 0; x1 < STATS_W; ++x1)
				gmax = max(gmax, tex2Dfetch(RaysStats, int2(x1, y1)).y);
		}

		float cut = 0.5 * gmax;
		float sw = 0.0;
		float2 sp = float2(0.0, 0.0);
		float spp = 0.0;
		float cells = 0.0;
		float core = 0.0;
		float patchHot = 0.0;
		[loop]
		for (int y2 = 0; y2 < STATS_H; ++y2)
		{
			LEGIONGU_UNROLL
			for (int x2 = 0; x2 < STATS_W; ++x2)
			{
				float4 st = tex2Dfetch(RaysStats, int2(x2, y2));
				float g = st.y;
				float w = (g > 0.0 && g >= cut) ? g * g : 0.0;
				float2 ph = float2((x2 + 0.5) / STATS_W * ASPECT, (y2 + 0.5) / STATS_H);
				sw += w;
				sp += ph * w;
				spp += dot(ph, ph) * w;
				cells += w > 0.0 ? 1.0 : 0.0;
				core = max(core, w > 0.0 ? st.x : 0.0);
				patchHot = max(patchHot, (w > 0.0 && st.w < 0.0) ? 1.0 : 0.0);
			}
		}

		float4 result = float4(SunX, SunY, 0.0, 0.0);
		if (sw > 1e-6 && gmax >= SunMinFill)
		{
			float2 centre = sp / sw;
			float spread = sqrt(max(spp / sw - dot(centre, centre), 0.0));
			float solidity = cells * STATS_CELL_AREA / max(6.2831853 * spread * spread, STATS_CELL_AREA);
			float maxSpread = solidity >= SUN_SOLID ? SUN_MAX_SPREAD_SOLID : SUN_MAX_SPREAD;
			float thr = SunThreshold();
			bool white = core >= lerp(thr, max(SunPeakPrev(), thr), SUN_CORE) && patchHot > 0.5;
			if (spread <= maxSpread && white)
			{
				// A second dense patch away from this one (a bright cloud, a white window over the sky)
				// makes the frame ambiguous, and the rays keep the pinned point.
				float reach = max(SUN_STRAY * spread, SUN_STRAY_MIN);
				float ringIn = max(SUN_RING_IN * spread, SUN_RING_IN_MIN);
				float ringOut = max(SUN_RING_OUT * spread, SUN_RING_OUT_MIN);
				float stray = 0.0;
				float ringSky = 0.0;
				float ringN = 0.0;
				[loop]
				for (int y3 = 0; y3 < STATS_H; ++y3)
				{
					LEGIONGU_UNROLL
					for (int x3 = 0; x3 < STATS_W; ++x3)
					{
						float4 st3 = tex2Dfetch(RaysStats, int2(x3, y3));
						float2 ph = float2((x3 + 0.5) / STATS_W * ASPECT, (y3 + 0.5) / STATS_H);
						float dc = length(ph - centre);
						stray += (st3.y >= SunMinFill && dc > reach) ? 1.0 : 0.0;
						float inRing = (dc >= ringIn && dc <= ringOut) ? 1.0 : 0.0;
						ringSky += st3.z * inRing;
						ringN += inRing;
					}
				}
				bool hole = ringN > 0.5 && ringSky < SUN_RING_SKY * ringN;
				if (stray < 0.5)
					result = float4(centre.x / ASPECT, centre.y, 1.0, hole ? 1.0 : 0.0);
			}
		}
		return result;
	}

	// Distance of a texture-space point to the nearest screen edge in screen heights, negative outside.
	float EdgeDistance(float2 p)
	{
		return min(min(p.x, 1.0 - p.x) * ASPECT, min(p.y, 1.0 - p.y));
	}

	// A point moved out along its direction from the screen centre to SUN_EXIT times its edge crossing.
	// A point already that far out stays.
	float2 BeyondEdge(float2 p)
	{
		float2 d = p - 0.5;
		float ax = abs(d.x) > 1e-6 ? 0.5 / abs(d.x) : 1e9;
		float ay = abs(d.y) > 1e-6 ? 0.5 / abs(d.y) : 1e9;
		return 0.5 + d * max(min(ax, ay) * SUN_EXIT, 1.0);
	}

	// One step of the auto sun, shared by state texels 0, 3, 4 and 5:
	//   share    the smoothed share of frames with a found sun
	//   follow   whether the rays follow the sun, switched with hysteresis on share
	//   tracked  the followed sun: a found sun near it is taken at once, a far one only after SUN_JUMP_TIME.
	//            A sun lost near the edge has left the screen, and tracked moves out beyond that edge.
	//   shown    tracked eased over SUN_SMOOTH_TIME; a jump or a fresh start is taken at once
	//   blend    eases from the pinned point (0) to the followed sun (1) over SunAdapt seconds. The rays use
	//            the pinned point below 0.5 and the sun from 0.5 on, and the composite dims them to 0 at 0.5,
	//            so they fade out at one point and in at the other instead of sliding over empty sky.
	//   lift     how far above the followed patch the rays converge: GAP_LIFT for a bright hole in geometry,
	//            0 for the sun in open sky, eased over GAP_LIFT_TIME so a patch that changes its kind does
	//            not swing the beams. Light then falls down through the hole toward the ground, as it does
	//            through a gap in a canopy, instead of bursting out of the hole in every direction. The patch
	//            itself stays the point "near the sun" is measured from.
	// Without depth no sun is ever found (the sky share is 0), so Auto stays on the pinned point.
	void SunStep(float4 prev0, bool seeded, float dt, out float4 t0, out float4 t3, out float4 t4, out float4 t5)
	{
		float4 prev3 = tex2Dfetch(RaysPrev, int2(3, 0));
		float4 prev4 = tex2Dfetch(RaysPrev, int2(4, 0));
		float4 prev5 = tex2Dfetch(RaysPrev, int2(5, 0));
		float2 pinned = float2(SunX, SunY);
		float4 sun = FindSun();
		// Only the sun disc itself counts. A bright gap in trees taken for a hidden sun (sun.w) put a second centre of
		// light next to Legion's own shafts, which already come from the real sun; SUN_ALLOW_GAPS brings it back.
		bool found = sun.z > 0.5 && (SUN_ALLOW_GAPS || sun.w < 0.5);

		float share = seeded ? lerp(prev0.z, sun.z, Rate(dt, SUN_FOUND_TIME)) : sun.z;
		bool follow = seeded ? prev3.w > 0.5 : found;
		float blendPrev = seeded ? prev3.z : 0.0;
		// Last frame's points ride with the camera: a found sun stays close by through a turn, and the rays
		// follow it at once instead of falling back to the pinned point.
		float2 mv = LegionGUMotionUV();
		float2 tracked = seeded ? prev3.xy + mv : sun.xy;
		float2 cand = seeded ? prev4.xy + mv : sun.xy;
		float held = seeded ? prev4.z : 0.0;
		float lost = (seeded && !found) ? min(prev4.w + dt, 10.0) : 0.0;
		bool snap = !seeded;

		float2 toHeights = float2(ASPECT, 1.0);
		float trackStep = max(SUN_TRACK_STEP, SUN_TRACK_SPEED * dt);
		if (found)
		{
			bool closeBy = length((sun.xy - tracked) * toHeights) <= trackStep;
			// Idle: the rays aim at the pinned point and the old followed sun no longer shows.
			bool idle = !follow && blendPrev < 0.05;
			if (idle || closeBy)
			{
				tracked = sun.xy;
				held = 0.0;
				snap = snap || idle;
			}
			else
			{
				// A far patch must stay in one place for SUN_JUMP_TIME seconds of found frames.
				bool same = held > 0.0 && length((sun.xy - cand) * toHeights) <= trackStep;
				held = same ? held + dt : dt;
				cand = sun.xy;
				if (held >= SUN_JUMP_TIME)
				{
					tracked = cand;
					held = 0.0;
					snap = true;
				}
			}
		}
		else if (lost >= SUN_LOST_TIME && EdgeDistance(tracked) < SUN_EDGE)
		{
			tracked = BeyondEdge(tracked);
		}

		float2 shown = snap ? tracked : lerp(prev5.xy + mv, tracked, Rate(dt, SUN_SMOOTH_TIME));
		// A lost patch keeps its kind, so the point does not drop into the hole while the sun hides.
		float liftTarget = found ? sun.w * GAP_LIFT : (seeded ? prev5.w : 0.0);
		float lift = snap ? liftTarget : lerp(prev5.z, liftTarget, Rate(dt, GAP_LIFT_TIME));

		follow = follow ? share >= SUN_FOLLOW_OFF : share > SUN_FOLLOW_ON;
		float target = follow ? 1.0 : 0.0;
		float blend = seeded ? lerp(blendPrev, target, Rate(dt, target > blendPrev ? SunAdapt : SUN_FADE_OUT)) : target;
		blend = blend > 0.999 ? 1.0 : (blend < 0.001 ? 0.0 : blend);

		t0 = float4(blend >= 0.5 ? shown : pinned, share, 1.0);
		t3 = float4(tracked, blend, target);
		t4 = float4(cand, held, lost);
		t5 = float4(shown, lift, liftTarget);
	}

	// Pass 3: the state. Texels 0, 3, 4 and 5 hold the auto sun, texel 1 smooths the peak, texel 2 holds the
	// depth state, texel 6 the seconds since the depth last differed across the grid and texel 7 the canopy
	// estimate.
	float4 RaysStatePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		int texel = int(pos.x);
		float4 prev0 = tex2Dfetch(RaysPrev, int2(0, 0));
		bool seeded = prev0.w > 0.5;
		float dt = FrameSeconds();

		if (texel == 2)
			return DepthDecide(ScanDepth(), tex2Dfetch(RaysPrev, int2(2, 0)), seeded, dt);

		if (texel == 6)
		{
			float since = seeded ? tex2Dfetch(RaysPrev, int2(6, 0)).x : DEPTH_HOLD_TIME + DEPTH_FADE_TIME;
			if (!(seeded && LegionGUState(32u)))
				since = DepthVaried(ScanDepth()) ? 0.0 : min(since + dt, 10.0);
			return float4(since, float(FrameCount % STAMP_MOD), 0.0, 1.0);
		}

		if (texel == 7)
		{
			// The canopy estimate: the sky edges of the stats cells (A), weighted by the same proximity to where
			// the sun enters (last frame's sun) as the mask. In the open there is nothing to cut the light into
			// shafts, under leaves the sky breaks into many small gaps, and their edges are what this counts.
			// The original faded its world shafts out in the open by a canopy estimate as well.
			float2 sunPrev = (SunMode == 0 && seeded) ? prev0.xy : float2(SunX, SunY);
			SunInfo s = Finish(sunPrev);
			float num = 0.0;
			float den = 0.0;
			float peakSky = 0.0;
			[loop]
			for (int y = 0; y < STATS_H; ++y)
			{
				LEGIONGU_UNROLL
				for (int x = 0; x < STATS_W; ++x)
				{
					float2 cell = float2((x + 0.5) / STATS_W, (y + 0.5) / STATS_H);
					float2 d = (cell - s.e) * float2(ASPECT, 1.0);
					float w = pow(saturate(1.0 - length(d) / max(RaysRadius, 0.05)), RaysFalloff);
					float4 stc = tex2Dfetch(RaysStats, int2(x, y));
					num += w * abs(stc.w);
					peakSky = max(peakSky, stc.x);
					den += w;
				}
			}
			float canopyNow = num / max(den, 1e-6);
			float4 prev7 = tex2Dfetch(RaysPrev, int2(7, 0));
			float eased = seeded ? lerp(prev7.x, canopyNow, Rate(dt, RaysAdaptTime)) : canopyNow;
			return float4(eased, canopyNow, peakSky, 1.0);
		}

		if (texel == 1)
		{
			// The peak for the relative threshold: the brightest cell within Radius of where the sun enters
			// (last frame's sun), plus half a cell diagonal. White UI elsewhere cannot set it this way.
			float2 sunPrev = (SunMode == 0 && seeded) ? prev0.xy : float2(SunX, SunY);
			SunInfo s = Finish(sunPrev);
			float reach = max(RaysRadius, 0.05) + 0.5 * length(float2(ASPECT / STATS_W, 1.0 / STATS_H));
			float peak = 0.0;
			[loop]
			for (int y = 0; y < STATS_H; ++y)
			{
				LEGIONGU_UNROLL
				for (int x = 0; x < STATS_W; ++x)
				{
					float2 cell = float2((x + 0.5) / STATS_W, (y + 0.5) / STATS_H);
					float2 d = (cell - s.e) * float2(ASPECT, 1.0);
					float r = tex2Dfetch(RaysStats, int2(x, y)).x;
					peak = max(peak, dot(d, d) <= reach * reach ? r : 0.0);
				}
			}
			float4 prev1 = tex2Dfetch(RaysPrev, int2(1, 0));
			float eased = seeded ? lerp(prev1.x, peak, Rate(dt, RaysAdaptTime)) : peak;
			return float4(eased, 0.0, 0.0, 1.0);
		}

		// Texels 0, 3, 4 and 5 run the same auto sun step and each keeps its part.
		float4 t0, t3, t4, t5;
		SunStep(prev0, seeded, dt, t0, t3, t4, t5);
		if (texel == 0)
			return t0;
		if (texel == 3)
			return t3;
		return texel == 4 ? t4 : t5;
	}

	float4 RaysSavePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return tex2Dfetch(RaysCur, int2(pos.xy));
	}

	// Pass 4: the light source in the light buffer. The original mask (kMaskHlsl) of every scene texel, gated to
	// the sky when depth allows, averaged over the light texel's block. A sky gap then counts by its area and
	// not by where it falls on the grid, so a gap that slides by a pixel does not switch a spoke on or off. The
	// colour stays, so dusk shafts keep the orange of the sky.
	// The sky gate opens fully once a quarter of a scene texel is sky. Its colour is already the average of its
	// pixels, so a texel half sky, half leaves is already darker, as in the original. Snow and water with no
	// sky stay shut. The UI mask applies here, once per light texel: masked pixels cast no rays.
	float4 RaysSourcePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float peak = tex2Dfetch(RaysCur, int2(1, 0)).x;
		float thr = max(RaysThreshold, peak * RaysRelThreshold);
		float span = max(peak - thr, 0.02);
		SunInfo sun = CurrentSun();
		float4 depthState = tex2Dfetch(RaysCur, int2(2, 0));
		bool skyGate = RaysSkyOnly && depthState.y > 0.5;
		float2 block = float2(1.0 / LEGIONGU_LIGHT_W, 1.0 / LEGIONGU_LIGHT_H);

		float3 acc = float3(0.0, 0.0, 0.0);
		LEGIONGU_UNROLL
		for (int j = 0; j < LEGIONGU_SRC_TAPS; ++j)
		{
			LEGIONGU_UNROLL
			for (int i = 0; i < LEGIONGU_SRC_TAPS; ++i)
			{
				float2 t = uv + ((float2(i, j) + 0.5) / float(LEGIONGU_SRC_TAPS) - 0.5) * block;
				float4 s = tex2Dlod(RaysScenePoint, float4(t, 0.0, 0.0));
				float3 lit = s.rgb * SourceKnee((dot(s.rgb, LUMA601) - thr) / span);
				float2 d = (t - sun.e) * float2(ASPECT, 1.0);
				float f = pow(saturate(1.0 - length(d) / max(RaysRadius, 0.05)), RaysFalloff);
				float gate = skyGate ? saturate(4.0 * s.a) : 1.0;
				acc += lit * (f * gate);
			}
		}
		return float4(acc * ((1.0 - UIMask(uv)) / float(LEGIONGU_SRC_TAPS * LEGIONGU_SRC_TAPS)), 1.0);
	}

	// Passes 5 and 6: penumbra. A 9-tap binomial blur (sigma 1.4 light texels, 0.8% of the screen height) as
	// 5 bilinear taps, across then down. The sun is a disc of about half a degree, so real shaft edges are
	// soft; this also takes out the grid-level detail the arc blur alone would leave.
	float4 Soft(sampler2D src, float2 uv, float2 dir)
	{
		float2 o1 = dir * 1.3846153846;
		float2 o2 = dir * 3.2307692308;
		float3 c = tex2Dlod(src, float4(uv, 0.0, 0.0)).rgb * 0.2270270270;
		c += (tex2Dlod(src, float4(uv + o1, 0.0, 0.0)).rgb + tex2Dlod(src, float4(uv - o1, 0.0, 0.0)).rgb) * 0.3162162162;
		c += (tex2Dlod(src, float4(uv + o2, 0.0, 0.0)).rgb + tex2Dlod(src, float4(uv - o2, 0.0, 0.0)).rgb) * 0.0702702703;
		return float4(c, 1.0);
	}

	float4 RaysSoftHPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return Soft(RaysPing, uv, float2(1.0 / LEGIONGU_LIGHT_W, 0.0));
	}

	float4 RaysSoftVPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return Soft(RaysPong, uv, float2(0.0, 1.0 / LEGIONGU_LIGHT_H));
	}

	// Passes 7 to 9: radial blur (the original kBlurHlsl) on the light buffer. Pass q has 16 taps and its reach
	// is 1 / 16^(2 - q) of the ray, so the three passes span L/256, L/16 and L. The taps are spaced
	// geometrically: tap i sits at ratio^i of the pixel's way to p and weighs ratio^i, the share of the ray it
	// stands for, with ratio^(16^(3 - q)) = 1 - L. Each tap of a pass then covers exactly the stretch the pass
	// before averaged, so the three passes are one even average over the whole ray and leave no gaps that
	// would repeat bright blobs along it. With Parallel 1 the ratio is 1 and the taps step along 'away'. Only
	// the last pass decays, and the weights are normalised, so the composite alone sets the brightness.
	// At this size all three passes cost almost nothing, and fewer passes only bring back banding.
	float4 Blur(sampler2D src, float2 uv, int q)
	{
		float4 c0 = tex2Dlod(src, float4(uv, 0.0, 0.0));
		if (DebugView == DBG_MASK)
			return c0;

		float k = q == 0 ? 4096.0 : (q == 1 ? 256.0 : 16.0);
		SunInfo s = CurrentSun();
		float lr = min(s.lengthFrac * (1.0 - s.par), 0.98);
		float ratio = exp2(log2(1.0 - lr) / k);
		float2 stepP = s.away * (s.par * RaysMaxLength / k);
		float decay = q == 2 ? RaysDecay : 1.0;

		float2 v = uv - s.p;
		float3 sum = float3(0.0, 0.0, 0.0);
		float wsum = 0.0;
		float w = 1.0;
		float scale = 1.0;
		LEGIONGU_UNROLL
		for (int i = 0; i < 16; ++i)
		{
			sum += tex2Dlod(src, float4(s.p + v * scale - stepP * i, 0.0, 0.0)).rgb * w;
			wsum += w;
			w *= ratio * decay;
			scale *= ratio;
		}
		return float4(sum / wsum, 1.0);
	}

	float4 RaysBlur0PS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return Blur(RaysPing, uv, 0);
	}

	float4 RaysBlur1PS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return Blur(RaysPong, uv, 1);
	}

	float4 RaysBlur2PS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return Blur(RaysPing, uv, 2);
	}

	// One arc blur around the point the rays converge on, in screen heights: 13 taps on the circle through the
	// pixel, Gaussian in angle, half width halfDeg = 2 sigma, the rotation stepped by one sine and cosine pair.
	float3 Arc(float2 uv, float2 p, float halfDeg)
	{
		float2 toH = float2(ASPECT, 1.0);
		float2 v = (uv - p) * toH;
		const int K = 6;
		float step = radians(halfDeg) / K;
		float cs = cos(step);
		float sn = sin(step);
		float3 sum = tex2Dlod(RaysPong, float4(uv, 0.0, 0.0)).rgb;
		float wsum = 1.0;
		float2 a = v;
		float2 b = v;
		LEGIONGU_UNROLL
		for (int k = 1; k <= K; ++k)
		{
			a = float2(a.x * cs - a.y * sn, a.x * sn + a.y * cs);
			b = float2(b.x * cs + b.y * sn, -b.x * sn + b.y * cs);
			float x = float(k) / float(K) * 2.0;
			float w = exp(-0.5 * x * x);
			sum += (tex2Dlod(RaysPong, float4(p + a / toH, 0.0, 0.0)).rgb + tex2Dlod(RaysPong, float4(p + b / toH, 0.0, 0.0)).rgb) * w;
			wsum += 2.0 * w;
		}
		return sum / wsum;
	}

	// Pass 10: no spokes, broad beams. The ripple is angular detail, so the cure is a blur in angle: a spoke
	// narrower than ARC_FINE_DEG spreads out and fades, a beam wider than that survives. An angle is the same
	// near the sun and far from it and does not depend on the resolution. The wide arc is the glow; the
	// difference between the fine and the wide arc, amplified by 1 + 4 RaysDefinition, makes separate beams
	// stand out of it.
	float4 RaysArcPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		if (DebugView == DBG_MASK)
			return tex2Dlod(RaysPong, float4(uv, 0.0, 0.0));
		SunInfo s = CurrentSun();
		float3 fine = Arc(uv, s.p, ARC_FINE_DEG);
		float3 wide = Arc(uv, s.p, ARC_WIDE_DEG);
		float k = 1.0 + 4.0 * (LegionGUValue(LEGIONGU_CTL_RAY_DEF, RaysDefinition * 100.0) * 0.01);
		return float4(max(wide + (fine - wide) * k, 0.0), 1.0);
	}

	float3 SunMarker(float3 o, float2 uv)
	{
		float4 follow = tex2Dfetch(RaysCur, int2(3, 0));
		SunInfo s = CurrentSun();
		float2 toHeights = float2(ASPECT, 1.0);
		float dp = length((uv - s.p) * toHeights);
		float de = length((uv - s.e) * toHeights);
		float3 dotColour = (SunMode == 0 && follow.z >= 0.5) ? float3(0.2, 1.0, 0.3) : float3(1.0, 0.6, 0.1);
		if (abs(de - max(RaysRadius, 0.05)) < 0.003)
			o = lerp(o, float3(1.0, 0.9, 0.2), 0.7);
		if (abs(de - 0.03) < 0.004)
			o = float3(1.0, 1.0, 1.0);
		if (dp < 0.012)
			o = dotColour;
		// The canopy estimate as a bar along the top edge (full width = 1 / BAR_SCALE), red ticks at CANOPY_LO
		// and CANOPY_HI. It is the only way to calibrate the two limits in the game.
		float canopy = tex2Dfetch(RaysCur, int2(7, 0)).x;
		if (uv.y < 0.015)
			o = uv.x < canopy * BAR_SCALE ? float3(1.0, 1.0, 1.0) : float3(0.0, 0.0, 0.0);
		if (uv.y < 0.03 && (abs(uv.x - CANOPY_LO * BAR_SCALE) < 0.002 || abs(uv.x - CANOPY_HI * BAR_SCALE) < 0.002))
			o = float3(1.0, 0.0, 0.0);
		return o;
	}

	// Pass 11: the composite, over the whole frame (see LEGIONGU_UI_MASK). The original added the rays (kCompHlsl with ONE, ONE blending);
	// here the light is scaled by the air in front of the pixel and added as a screen blend, c + add (1 - c):
	// light cannot make a pixel brighter than white, so the sky near the sun keeps its own size.
	// Auto with depth: full strength at the sun, RaysNoSunGain at the pinned point and a dip to 0 while the
	// point changes (see SunStep). Without depth Auto is the pinned mode, like the original's sunMode 0, and
	// the canopy estimate is 0, so only the open strength is left. With "rays only with depth" the rays go out a second after the depth stopped differing (a
	// cleared buffer on a loading screen, no depth in a cinematic, like the original's placement 0), and they
	// fade back in with depth. The canopy estimate leaves RAYS_OPEN_GAIN of the strength in the open.
	static const float MOON_RAYS = 0.3;                        // moonbeams at this share of «Сила лучей»
	static const float3 MOON_COLOUR = float3(0.75, 0.85, 1.0);  // and this cold colour
	// The colour of the light by the game clock (1.6.8): deep gold at sunrise and sunset, the plain warm white
	// of RaysColour at noon. The blend runs over about two hours on each side of 6:30 and 19:30.
	static const float3 DAWN_COLOUR = float3(1.0, 0.72, 0.42);

	float4 RaysCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 c = tex2Dfetch(ColorPoint, int2(pos.xy));
		if (DebugView >= DBG_DEPTH && DebugView <= DBG_COLOUR)
			return c;

		float3 rays = tex2Dlod(RaysPing, float4(uv, 0.0, 0.0)).rgb;
		if (DebugView == DBG_MASK || DebugView == DBG_RAYS)
			return float4(rays, 1.0);

		if (!LegionGUOn(4u) || LegionGUInStrip(pos.xy))
			return c;
		// No rays at night by the game's clock: the finder takes the moon or the glow at the horizon for the sun, and the
		// frame dazzled whenever the camera turned to the horizon.
		// At night the moon (a clipped white disk, like the sun to the finder) gives soft cold rays at MOON_RAYS of the
		// strength; the glow at the horizon has no clipped channel and gives none. Stronger moonbeams with their own
		// dial were tried on 28.11.2026 and rejected by the owner.
		float nightNow = LegionGUNight();
		float gain = LegionGUValue(LEGIONGU_CTL_RAYS, RaysStrength) * 0.01 * RaysMaxExposure * lerp(1.0, MOON_RAYS, nightNow);
		float4 depthState = tex2Dfetch(RaysCur, int2(2, 0));
		float depthLive = depthState.x * depthState.y;
		if (SunMode == 0)
		{
			float blend = tex2Dfetch(RaysCur, int2(3, 0)).z;
			float autoGain = blend >= 0.5 ? 2.0 * blend - 1.0 : (1.0 - 2.0 * blend) * RaysNoSunGain;
			gain *= lerp(1.0, autoGain, depthLive);
		}
		if (RaysNeedDepth)
		{
			float since = tex2Dfetch(RaysCur, int2(6, 0)).x;
			gain *= depthLive * saturate((DEPTH_HOLD_TIME + DEPTH_FADE_TIME - since) / DEPTH_FADE_TIME);
		}
		// Open view: a mild glow only. Under leaves: the full shafts. The open strength is the player's dial
		// (1.7.1): the fixed RAYS_OPEN_GAIN cut the rays to a fifth over every field and snowfield, and that
		// read as "the rays are gone"; the dial's percent is the strength in the open, 22 the old look.
		float canopy = saturate((tex2Dfetch(RaysCur, int2(7, 0)).x - CANOPY_LO) / (CANOPY_HI - CANOPY_LO));
		gain *= lerp(LegionGUValue(LEGIONGU_CTL_RAYS_OPEN, 100.0 * RAYS_OPEN_GAIN) * 0.01, 1.0, canopy);
		// Under a grey overcast the sun stands behind the clouds: what the finder follows there is a bright
		// cloud, and its shafts beat through the rain. The grey sky takes up to four fifths of the rays away.
		gain *= GreySkyKeep();
		// The light is in the air: as much as there is air in front of the pixel.
		float air = depthLive > 0.0 ? lerp(AIR_NO_DEPTH, AirHere(uv, EffectiveReversed(depthState.w)), depthLive) : AIR_NO_DEPTH;
		gain *= air * AIR_GAIN;
		// The low sun is golden: around sunrise and sunset the rays and their glow take the dawn colour. The gold
		// is matched to the day colour's luminance (1.7.0): the plain hue swap made the rays a sixth dimmer for
		// the two golden hours, and the loss read as "the rays got weaker".
		float hourNow = LegionGUHour();
		float lowSun = LegionGUState(1u) ? max(saturate(1.0 - abs(hourNow - 6.5) * 0.5), saturate(1.0 - abs(hourNow - 19.5) * 0.5)) : 0.0;
		float3 dawnEq = DAWN_COLOUR * (dot(RaysColour, LUMA601) / dot(DAWN_COLOUR, LUMA601));
		float3 dayColour = lerp(RaysColour, dawnEq, lowSun);
		float3 add = rays * lerp(dayColour, MOON_COLOUR, nightNow) * gain;
		// A protected interface rectangle gets no rays (see LegionGUInStrip).
		add *= 1.0 - UIDrawn(uv, c.rgb);
		float3 o = c.rgb + SoftAdd(add) * (1.0 - saturate(c.rgb));
		if (DebugView == DBG_SUN)
			o = SunMarker(o, uv);
		return float4(o, c.a);
	}

	// ---------------------------------------------------------------------------------------------------
	// Techniques. Fog first, rays on the fogged image, the original's order.
	// ---------------------------------------------------------------------------------------------------

	// ---------------------------------------------------------------------------------------------------
	// LegionGUBridge: reads the strip of the in-game panel (see LegionGUCtlTex). It has to see the interface, so
	// it runs at present: REST's group renders every technique but this one (ReshadeEffectShaderToggler.ini:
	// Techniques=LegionGUBridge [LegionGUbylevan.fx], TechniqueExceptions=True; REST keys techniques by name and file) and REST renders what is left at the end of the frame.
	// Without REST it stands first in the list, before the fog touches the corner.
	// The strip is LEGIONGU_CTL_CELLS cells of LEGIONGU_CTL_CELL pixels square from the top left corner. Each
	// channel is black or white, one bit, so a cell carries 3 bits, red the high one. Cell 0 is black and cell 1
	// white: each channel's threshold lies halfway between them, so no brightening or tint in the game can flip a
	// bit (the first build used four levels, and the game lifted 1/3 to 0.6..0.75). Cell 2 is the signature,
	// magenta. Each setting 0..63 takes two cells, high bits first, cells 3 to 62; the last two cells are the sum of
	// the settings modulo 64. Once read, the strip is covered with the row below it.
	// ---------------------------------------------------------------------------------------------------

	static const float BRIDGE_GAP = 0.3;    // smallest step between black and white in each channel
	static const float BRIDGE_HOLD = 2.0;   // seconds the last values stay after the strip is gone

	texture2D BridgePrevTex { Width = 52; Height = 1; Format = RGBA32F; };
	sampler2D BridgePrev { Texture = BridgePrevTex; MinFilter = POINT; MagFilter = POINT; MipFilter = POINT; };

	float3 BridgeCell(int i)
	{
#if __RENDERER__ < 0xa000
		return tex2Dfetch(ColorPoint, int2((float(i) + 0.5) * LEGIONGU_CTL_PITCH, 0.5 * LEGIONGU_CTL_PITCH)).rgb;
#else
		return tex2Dfetch(ColorPoint, int2(i * LEGIONGU_CTL_CELL + LEGIONGU_CTL_CELL / 2, LEGIONGU_CTL_CELL / 2)).rgb;
#endif
	}

	// The 3 bits of cell i against the per-channel thresholds th.
	float BridgeBits(int i, float3 th)
	{
		float3 b = step(th, BridgeCell(i));
		return b.r * 4.0 + b.g * 2.0 + b.b;
	}

	// A value 0..63 from two cells, the high bits in the first.
	float BridgeValue(int i, float3 th)
	{
		return BridgeBits(i, th) * 8.0 + BridgeBits(i + 1, th);
	}

	// Whether the strip is on screen this frame; th are the thresholds between the four levels.
	bool BridgeSeen(out float3 th)
	{
		float3 black = BridgeCell(0);
		float3 white = BridgeCell(1);
		th = 0.5 * (black + white);
		float3 gap = white - black;
		if (min(gap.r, min(gap.g, gap.b)) < BRIDGE_GAP || BridgeBits(2, th) != 5.0)
			return false;
		float sum = 0.0;
		LEGIONGU_UNROLL
		for (int i = 3; i < LEGIONGU_CTL_CELLS - 2; i += 2)
			sum += BridgeValue(i, th);
		return abs(sum % 64.0 - BridgeValue(LEGIONGU_CTL_CELLS - 2, th)) < 0.5;
	}

	float4 BridgeReadPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		int texel = int(pos.x);
		float3 th;
		bool seen = BridgeSeen(th);
		if (texel == 0)
		{
			float4 prev0 = tex2Dfetch(BridgePrev, int2(0, 0));
			float since = seen ? 0.0 : min(prev0.y + FrameSeconds(), 1e4);
			bool live = seen || (prev0.x > 0.5 && since <= BRIDGE_HOLD);
			return float4(live ? 1.0 : 0.0, since, seen ? 1.0 : 0.0, 1.0);
		}
		if (seen && texel <= 51)
			return float4(BridgeValue(1 + 2 * texel, th) / 63.0, 0.0, 0.0, 1.0);
		return tex2Dfetch(BridgePrev, int2(texel, 0));
	}

	float4 BridgeSavePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		return tex2Dfetch(LegionGUCtl, int2(pos.xy));
	}

	// A triangle over the strip only, so the pass touches a few hundred pixels.
	void BridgeHideVS(uint id : SV_VertexID, out float4 pos : SV_Position, out float2 uv : TEXCOORD0)
	{
#if __RENDERER__ < 0xa000
		float2 size = ceil(float2(LEGIONGU_UI_CELLS, 2.0) * LEGIONGU_CTL_PITCH) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
#else
		float2 size = float2(LEGIONGU_UI_CELLS * LEGIONGU_CTL_CELL, 2 * LEGIONGU_CTL_CELL) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
#endif
		uv = float2(id == 2 ? 2.0 : 0.0, id == 1 ? 2.0 : 0.0) * size;
		pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
	}

	float4 BridgeHidePS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
#if __RENDERER__ < 0xa000
		// Direct3D 9: row 0 as below, row 1 once it was read, each with the pixel row under the strip. The edges go up
		// to whole pixels: the game fills a pixel a cell only touches, and at 1440 the last pixel row of the strip,
		// 11 of 11.25, stayed a line of colours (29.09).
		bool row0 = pos.y < ceil(LEGIONGU_CTL_PITCH) && pos.x < ceil(float(LEGIONGU_CTL_CELLS) * LEGIONGU_CTL_PITCH);
		bool row1 = pos.y >= ceil(LEGIONGU_CTL_PITCH) && pos.y < ceil(2.0 * LEGIONGU_CTL_PITCH)
			&& pos.x < ceil(float(LEGIONGU_UI_CELLS) * LEGIONGU_CTL_PITCH) && tex2Dfetch(LegionGUUIRect, int2(LEGIONGU_UI_RECTS, 0)).x > 0.5;
		if (tex2Dfetch(LegionGUCtl, int2(0, 0)).z < 0.5 || !(row0 || row1))
			discard;
		return tex2Dfetch(ColorPoint, int2(int(pos.x), int(ceil(2.0 * LEGIONGU_CTL_PITCH)) + 1));
#else
		// Direct3D 11: the cells are whole pixels, row 1 once it was read.
		bool row0 = pos.y < float(LEGIONGU_CTL_CELL) && pos.x < float(LEGIONGU_CTL_CELLS * LEGIONGU_CTL_CELL);
		bool row1 = pos.y >= float(LEGIONGU_CTL_CELL) && pos.y < float(2 * LEGIONGU_CTL_CELL)
			&& pos.x < float(LEGIONGU_UI_CELLS * LEGIONGU_CTL_CELL) && tex2Dfetch(LegionGUUIRect, int2(LEGIONGU_UI_RECTS, 0)).x > 0.5;
		if (tex2Dfetch(LegionGUCtl, int2(0, 0)).z < 0.5 || !(row0 || row1))
			discard;
		return tex2Dfetch(ColorPoint, int2(int(pos.x), 2 * LEGIONGU_CTL_CELL + 1));
#endif
	}

	// The second row: cell 0 the signature 5, then per rectangle left, top, right and bottom, 0..511 of the screen
	// each in three cells, the high bits first, the last two cells the sum of the coordinates modulo 64. The
	// thresholds are row 0's.
	float BridgeUIBits(int i, float3 th)
	{
#if __RENDERER__ < 0xa000
		float3 b = step(th, tex2Dfetch(ColorPoint, int2((float(i) + 0.5) * LEGIONGU_CTL_PITCH, 1.5 * LEGIONGU_CTL_PITCH)).rgb);
#else
		float3 b = step(th, tex2Dfetch(ColorPoint, int2(i * LEGIONGU_CTL_CELL + LEGIONGU_CTL_CELL / 2, LEGIONGU_CTL_CELL + LEGIONGU_CTL_CELL / 2)).rgb);
#endif
		return b.r * 4.0 + b.g * 2.0 + b.b;
	}

	float BridgeUICoord(int i, float3 th)
	{
		return BridgeUIBits(i, th) * 64.0 + BridgeUIBits(i + 1, th) * 8.0 + BridgeUIBits(i + 2, th);
	}

	// Texel i < LEGIONGU_UI_RECTS the rectangle in uv, texel LEGIONGU_UI_RECTS whether the row was read. A row not
	// read (no addon, a clean screenshot) leaves no interface: the effects cover the whole picture.
	float4 BridgeUIReadPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		int texel = int(pos.x);
		// The frame is stamped read or not: it tells the effects the bridge has covered the strip (LegionGUInStrip).
		float4 none = texel >= LEGIONGU_UI_RECTS ? float4(0.0, float(FrameCount % 8388608u), 0.0, 0.0) : 0.0;
		float3 th;
		if (!BridgeSeen(th) || BridgeUIBits(0, th) != 5.0)
			return none;
		float sum = 0.0;
		LEGIONGU_UNROLL
		for (int i = 0; i < LEGIONGU_UI_RECTS * 4; i++)
			sum += BridgeUICoord(1 + 3 * i, th);
		if (abs(sum % 64.0 - (BridgeUIBits(LEGIONGU_UI_CELLS - 2, th) * 8.0 + BridgeUIBits(LEGIONGU_UI_CELLS - 1, th))) > 0.5)
			return none;
		if (texel >= LEGIONGU_UI_RECTS)
			return float4(1.0, float(FrameCount % 8388608u), 0.0, 0.0);
		int c = 1 + 12 * texel;
		return float4(BridgeUICoord(c, th), BridgeUICoord(c + 3, th), BridgeUICoord(c + 6, th), BridgeUICoord(c + 9, th)) / 511.0;
	}

	// The interface at a quarter of the screen. The addon rounds each border outwards before transmission, so adding
	// another margin here would leave a visible band of unprocessed world around the window (01.10).
	float4 BridgeUIDrawPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float2 grow = 0.0;
		float ui = 0.0;
		LEGIONGU_UNROLL
		for (int i = 0; i < LEGIONGU_UI_RECTS; i++)
		{
			float4 r = tex2Dfetch(LegionGUUIRect, int2(i, 0));
			if (r.z > r.x && all(uv >= r.xy - grow) && all(uv <= r.zw + grow))
				ui = 1.0;
		}
		return ui;
	}

	technique LegionGUBridge <
		ui_label = "GU-WOW: меню в игре";
		ui_tooltip = "Передаёт настройки из меню игры (Интерфейс > Модификации > GU-WOW или /gu) туману, лучам, ночи и картинке.\n"
					 "Без аддона GU-WOW ничего не делает, тогда действуют ползунки здесь.";
	>
	{
		pass BridgeRead { VertexShader = FullscreenVS; PixelShader = BridgeReadPS; RenderTarget = LegionGUCtlTex; }
		pass BridgeSave { VertexShader = FullscreenVS; PixelShader = BridgeSavePS; RenderTarget = BridgePrevTex; }
		pass BridgeUIRead { VertexShader = FullscreenVS; PixelShader = BridgeUIReadPS; RenderTarget = LegionGUUIRectTex; }
		pass BridgeUIDraw { VertexShader = FullscreenVS; PixelShader = BridgeUIDrawPS; RenderTarget = LegionGUUITex; }
		pass BridgeHide { VertexShader = BridgeHideVS; PixelShader = BridgeHidePS; }
	}

	// ---------------------------------------------------------------------------------------------------
	// LegionGUSurface: shadows in the gaps (ambient occlusion) and wet ground in the rain, on the lit scene before
	// the fog, so the fog covers both in the distance like everything else.
	// ---------------------------------------------------------------------------------------------------

	static const float AO_TAN_HALF_FOV = 0.6;  // assumed tan of half the vertical field of view; only scales the radius
	static const float AO_RADIUS = 1.0;        // yards around a point that can shade it
	static const float AO_MAX_PX = 56.0;       // largest radius in half-resolution pixels (40 until 1.6.5)
	static const float AO_BIAS = 0.15;         // cosine below which a sample does not shade: flat ground stays clean
	static const float AO_GAIN = 3.5;          // a corner shades about a third of the disk; this brings it to full
	static const int AO_RINGS = 2 - LEGIONGU_LITE; // samples per direction: 1 in Lite
	static const float AO_DARK = 0.6;          // darkening of a full corner at «Тени в щелях» 100
	static const float AO_FAR = 120.0;         // yards: farther, the shadows fade out
	static const float AO_LEAF_CUT = 0.6;      // share of the shadow taken off where the depth is leafy spikes
	static const float AO_LIT_LO = 0.7;        // brightest channel where a pixel starts to shed the shadow
	static const float AO_LIT_HI = 0.95;       // and where it takes none
	static const float WET_DARK = 0.2;         // wet ground is this much darker
	static const float WET_SHEEN = 0.35;       // and mirrors this much of the sky colour at grazing angles
	static const float WET_SAT = 1.25;         // and its colour is this much richer
	static const float WET_FAR = 150.0;        // yards: farther, the fog hides it anyway

	texture2D SurfTex { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RG8; };
	texture2D SurfBlurTex { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RG8; };
	sampler2D Surf { Texture = SurfTex; };
	sampler2D SurfBlur { Texture = SurfBlurTex; };

	// The bounced light (15.11.2026, after WoW Forever's indirect lighting): the nearby surfaces a point faces
	// lend it their colour, gathered at quarter resolution over a disk like the AO's, only wider.
	static const float GI_RADIUS = 3.0;        // yards around a point whose surfaces light it
	static const float GI_MAX_PX = 40.0;       // largest radius in quarter-resolution pixels
	static const float GI_GAIN = 2.0;          // the bounce at «Отражённый свет» 100
	static const float GI_FAR = 150.0;         // yards: farther, the bounce fades out

	texture2D GiTex { Width = BUFFER_WIDTH / 4; Height = BUFFER_HEIGHT / 4; Format = RGBA16F; };
	texture2D GiBlurTex { Width = BUFFER_WIDTH / 4; Height = BUFFER_HEIGHT / 4; Format = RGBA16F; };
	sampler2D Gi { Texture = GiTex; };
	sampler2D GiBlur { Texture = GiBlurTex; };

	float SurfAO()
	{
		return LegionGUValue(LEGIONGU_CTL_AO, AOStrength) * 0.01;
	}

	// Wet ground: switched on, overcast (fog state texel 5) and not indoors, by the eased indoor share (texel 7): by the
	// game's bit it switched in one frame, and the whole ground jumped (04.12).
	float SurfWet()
	{
		bool on = LegionGUPanel() ? LegionGUState(16u) : WetGround;
		return on ? smoothstep(0.1, 0.5, tex2Dfetch(FogCur, int2(5, 0)).x) * (1.0 - tex2Dfetch(FogCur, int2(7, 0)).x) : 0.0;
	}

	float SurfGI()
	{
		return LegionGUOn(1u) && !LegionGUCheckView() ? LegionGUValue(LEGIONGU_CTL_GI, GIStrength) * 0.01 : 0.0;
	}

	// The bounce passes cost nothing at 0: the triangle collapses before any pixel runs.
	void GiVS(uint id : SV_VertexID, out float4 pos : SV_Position, out float2 uv : TEXCOORD0)
	{
		FullscreenVS(id, pos, uv);
#if __RENDERER__ >= 0xa000
		if (SurfGI() <= 0.0)
			pos = float4(0.0, 0.0, 0.0, 1.0);
#endif
	}

	// View-space position of a depth tap in yards: x right, y up, z forward.
	float3 ViewPos(float2 uv, float reversed)
	{
		float z = Yards(DepthU(RawDepth(uv), reversed));
		return float3((uv.x * 2.0 - 1.0) * AO_TAN_HALF_FOV * ASPECT * z, (1.0 - 2.0 * uv.y) * AO_TAN_HALF_FOV * z, z);
	}

	// World up in view space from the ground plane (texel 6): the horizon at hy means a pitch with tan = hy tan(fov/2).
	float3 SurfUp()
	{
		float4 ground = tex2Dfetch(FogCur, int2(6, 0));
		return normalize(float3(0.0, 1.0, -(ground.z > 0.1 ? ground.x : 0.0) * AO_TAN_HALF_FOV));
	}

	// Half resolution: x = occlusion 0..1, y = how much the surface faces up.
	float2 SurfPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 depthState = tex2Dfetch(FogCur, int2(1, 0));
		if (depthState.y < 0.5 || depthState.x <= 0.0 || !LegionGUOn(1u) || (SurfAO() <= 0.0 && SurfWet() <= 0.0))
			return float2(0.0, 0.0);
		// The centre of one full-resolution depth texel. A half-resolution pixel centre falls on the corner of four
		// texels, and the point sampler picks one of them by rounding: every 90th row or so it picked the other
		// row, the normal tilted and the ground got a dark line across the whole screen (2.0.3).
		uv = (floor(pos.xy) * 2.0 + 0.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float reversed = EffectiveReversed(depthState.w);
		if (IsSky(DepthU(RawDepth(uv), reversed)))
			return float2(0.0, 0.0);
		float3 p = ViewPos(uv, reversed);
		// The normal from the nearer neighbour on each axis, so a silhouette does not bend it.
		float2 px = 2.0 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float3 r = ViewPos(uv + float2(px.x, 0.0), reversed) - p;
		float3 l = p - ViewPos(uv - float2(px.x, 0.0), reversed);
		float3 d = ViewPos(uv + float2(0.0, px.y), reversed) - p;
		float3 t = p - ViewPos(uv - float2(0.0, px.y), reversed);
		float3 n = normalize(cross(abs(r.z) < abs(l.z) ? r : l, abs(d.z) < abs(t.z) ? d : t));
		float up = saturate(dot(n, SurfUp()));

		// Twenty-four samples on a disk AO_RADIUS yards across at this depth, turned per pixel (sixteen until 1.6.5).
		// Lite takes one sample per direction, near and far in turn, so the disk is still covered in all twelve.
		float rpx = min(AO_RADIUS / (p.z * AO_TAN_HALF_FOV) * 0.5 * (BUFFER_HEIGHT / 2), AO_MAX_PX);
		if (rpx < 1.0)
			return float2(0.0, up);
		float turn = 6.2831853 * frac(52.9829189 * frac(dot(pos.xy, float2(0.06711056, 0.00583715))));
		float occ = 0.0;
		LEGIONGU_UNROLL
		for (int k = 0; k < 12; ++k)
		{
			float a = turn + k * 0.5235988;
			float2 dir = float2(cos(a), sin(a)) * rpx * px;
			LEGIONGU_UNROLL
			for (int s = 0; s < AO_RINGS; ++s)
			{
				float ring = AO_RINGS == 1 ? (frac(k * 0.5) < 0.25 ? 0.45 : 1.0) : (s == 0 ? 0.45 : 1.0);
				float3 v = ViewPos(uv + dir * ring, reversed) - p;
				float dist = length(v);
				float fall = saturate(1.0 - dist * dist / (AO_RADIUS * AO_RADIUS));
				occ += saturate(dot(n, v) / max(dist, 1e-4) - AO_BIAS) * fall;
			}
		}
		occ = saturate(occ / (12.0 * AO_RINGS) * AO_GAIN) * (1.0 - smoothstep(AO_FAR * 0.6, AO_FAR, p.z));
		// Two guards (2.0, after benilla-everwood). Leaves cut out of a crown scatter the depth into spikes, and
		// the samples there are noise: the crown came out dirty and crawled with the wind. A spike is the smaller
		// of the two one-sided depth steps, capped by their difference, which is near 0 on any plane and on a
		// silhouette, so a real crease keeps its shadow. And light does not sit in a crevice: a lit window, a
		// flame or sunlit sand under the brightest of the four full-resolution pixels takes no shadow.
		float spike = max(min(min(abs(r.z), abs(l.z)), abs(r.z - l.z)), min(min(abs(d.z), abs(t.z)), abs(d.z - t.z)));
		occ *= 1.0 - AO_LEAF_CUT * smoothstep(0.01, 0.04, spike / p.z);
		int2 q = int2(pos.xy) * 2;
		float3 b = max(max(tex2Dfetch(ColorPoint, q).rgb, tex2Dfetch(ColorPoint, q + int2(1, 0)).rgb),
			max(tex2Dfetch(ColorPoint, q + int2(0, 1)).rgb, tex2Dfetch(ColorPoint, q + int2(1, 1)).rgb));
		occ *= 1.0 - smoothstep(AO_LIT_LO, AO_LIT_HI, max(b.r, max(b.g, b.b)));
		return float2(occ, up);
	}

	// A 3 by 3 blur that keeps to one depth, so the shadow of a trunk does not spill onto the sky behind it.
	float2 SurfBlurPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 depthState = tex2Dfetch(FogCur, int2(1, 0));
		if (depthState.y < 0.5 || !LegionGUOn(1u) || (SurfAO() <= 0.0 && SurfWet() <= 0.0))
			return float2(0.0, 0.0);
		float reversed = EffectiveReversed(depthState.w);
		float z0 = Yards(DepthU(RawDepth(uv), reversed));
		float2 px = 3.0 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float2 sum = float2(0.0, 0.0);
		float wsum = 0.0;
		LEGIONGU_UNROLL
		for (int y = -1; y <= 1; ++y)
		{
			LEGIONGU_UNROLL
			for (int x = -1; x <= 1; ++x)
			{
				float2 t = uv + float2(x, y) * px;
				float w = exp(-abs(Yards(DepthU(RawDepth(t), reversed)) - z0) / (0.05 * z0 + 0.1));
				sum += tex2Dlod(Surf, float4(t, 0.0, 0.0)).xy * w;
				wsum += w;
			}
		}
		return sum / max(wsum, 1e-4);
	}

	// Quarter resolution: the light the surfaces around a point send it. Each of sixteen taps on a disk GI_RADIUS
	// yards across counts by how squarely the point faces it, so a wall lends its colour to the grass at its foot.
	float4 GiPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 depthState = tex2Dfetch(FogCur, int2(1, 0));
		if (depthState.y < 0.5 || depthState.x <= 0.0)
			return float4(0.0, 0.0, 0.0, 0.0);
		// The centre of one full-resolution depth texel, as in SurfPS.
		uv = (floor(pos.xy) * 4.0 + 1.5) * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float reversed = EffectiveReversed(depthState.w);
		if (IsSky(DepthU(RawDepth(uv), reversed)))
			return float4(0.0, 0.0, 0.0, 0.0);
		float3 p = ViewPos(uv, reversed);
		if (p.z >= GI_FAR)
			return float4(0.0, 0.0, 0.0, 0.0);
		float2 px = 4.0 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float3 r = ViewPos(uv + float2(px.x, 0.0), reversed) - p;
		float3 l = p - ViewPos(uv - float2(px.x, 0.0), reversed);
		float3 d = ViewPos(uv + float2(0.0, px.y), reversed) - p;
		float3 t = p - ViewPos(uv - float2(0.0, px.y), reversed);
		float3 n = normalize(cross(abs(r.z) < abs(l.z) ? r : l, abs(d.z) < abs(t.z) ? d : t));

		float rpx = min(GI_RADIUS / (p.z * AO_TAN_HALF_FOV) * 0.5 * (BUFFER_HEIGHT / 4), GI_MAX_PX);
		if (rpx < 1.0)
			return float4(0.0, 0.0, 0.0, 0.0);
		float turn = 6.2831853 * frac(52.9829189 * frac(dot(pos.xy, float2(0.06711056, 0.00583715))));
		float3 sum = float3(0.0, 0.0, 0.0);
		LEGIONGU_UNROLL
		for (int k = 0; k < 8; ++k)
		{
			float a = turn + k * 0.7853982;
			float2 dir = float2(cos(a), sin(a)) * rpx * px;
			LEGIONGU_UNROLL
			for (int s = 0; s < 2; ++s)
			{
				float2 tap = uv + dir * (s == 0 ? 0.4 : 1.0);
				float3 v = ViewPos(tap, reversed) - p;
				float dist = length(v);
				float fall = saturate(1.0 - dist * dist / (GI_RADIUS * GI_RADIUS));
				float w = saturate(dot(n, v) / max(dist, 1e-4)) * fall;
				sum += tex2Dlod(ColorLinear, float4(tap, 0.0, 0.0)).rgb * w;
			}
		}
		return float4(sum / 16.0 * (1.0 - smoothstep(GI_FAR * 0.6, GI_FAR, p.z)), 1.0);
	}

	// A 3 by 3 blur that keeps to one depth, as SurfBlurPS: the bounce of a wall does not spill onto the sky.
	float4 GiBlurPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 depthState = tex2Dfetch(FogCur, int2(1, 0));
		if (depthState.y < 0.5)
			return float4(0.0, 0.0, 0.0, 0.0);
		float reversed = EffectiveReversed(depthState.w);
		float z0 = Yards(DepthU(RawDepth(uv), reversed));
		float2 px = 6.0 * float2(BUFFER_RCP_WIDTH, BUFFER_RCP_HEIGHT);
		float3 sum = float3(0.0, 0.0, 0.0);
		float wsum = 0.0;
		LEGIONGU_UNROLL
		for (int y = -1; y <= 1; ++y)
		{
			LEGIONGU_UNROLL
			for (int x = -1; x <= 1; ++x)
			{
				float2 t = uv + float2(x, y) * px;
				float w = exp(-abs(Yards(DepthU(RawDepth(t), reversed)) - z0) / (0.05 * z0 + 0.1));
				sum += tex2Dlod(Gi, float4(t, 0.0, 0.0)).rgb * w;
				wsum += w;
			}
		}
		return float4(sum / max(wsum, 1e-4), 1.0);
	}

	float4 SurfApplyPS(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target
	{
		float4 c = tex2Dfetch(ColorPoint, int2(pos.xy));
		if (LegionGUInStrip(pos.xy) || !LegionGUOn(1u))
			return c;
		float ao = SurfAO();
		float wetness = SurfWet();
		float gi = SurfGI();
		if (ao <= 0.0 && wetness <= 0.0 && gi <= 0.0)
			return c;
		float2 s = tex2Dlod(SurfBlur, float4(uv, 0.0, 0.0)).xy;
		float3 o = c.rgb;
		// The bounce lands on the surface's own colour, and a little on dark ones too, so a shaded side of a model
		// takes the green of the grass under it.
		if (gi > 0.0)
			o += tex2Dlod(GiBlur, float4(uv, 0.0, 0.0)).rgb * (0.25 + o) * gi * GI_GAIN * (1.0 - saturate(o));
		o *= 1.0 - ao * AO_DARK * s.x;
		if (wetness > 0.0)
		{
			float4 depthState = tex2Dfetch(FogCur, int2(1, 0));
			float z = Yards(DepthU(RawDepth(uv), EffectiveReversed(depthState.w)));
			float wet = wetness * smoothstep(0.6, 0.9, s.y) * (1.0 - smoothstep(WET_FAR * 0.6, WET_FAR, z)) * depthState.x;
			// Water on the ground mirrors the sky, more so the flatter it is seen (Schlick's Fresnel).
			float3 ray = normalize(float3((uv.x * 2.0 - 1.0) * AO_TAN_HALF_FOV * ASPECT, (1.0 - 2.0 * uv.y) * AO_TAN_HALF_FOV, 1.0));
			float fresnel = 0.04 + 0.96 * pow(1.0 - saturate(-dot(ray, SurfUp())), 5.0);
			float3 sky = tex2Dfetch(FogCur, int2(0, 0)).rgb;
			// No rain glints: a per-pixel hash (1.6.8) has no world position to hold on to, so it came out as
			// sand crawling over the whole ground with every step of the camera.
			// And it is richer in colour (2.0, after benilla-everwood): water fills the pores, and a wet road only
			// darker than a dry one looked like it lay in shade.
			float3 soaked = lerp(dot(o, LUMA601).xxx, o, WET_SAT) * (1.0 - WET_DARK);
			o = lerp(o, max(soaked, 0.0) + sky * WET_SHEEN * fresnel, wet);
		}
		// A protected interface rectangle keeps the game's colour: the world's depth under it casts no shade (see LegionGUInStrip).
		o = lerp(o, c.rgb, UIDrawn(uv, c.rgb));
		return float4(o, c.a);
	}

	technique LegionGUSurface <
		ui_label = "GU-WOW: тени и мокрая земля";
		ui_tooltip = "Мягкие тени в щелях и под предметами, мокрая блестящая земля в дождь.\n"
					 "Стоит перед туманом.";
	>
	{
		pass SurfPass { VertexShader = FullscreenVS; PixelShader = SurfPS; RenderTarget = SurfTex; }
		pass SurfBlurPass { VertexShader = FullscreenVS; PixelShader = SurfBlurPS; RenderTarget = SurfBlurTex; }
		pass GiPass { VertexShader = GiVS; PixelShader = GiPS; RenderTarget = GiTex; }
		pass GiBlurPass { VertexShader = GiVS; PixelShader = GiBlurPS; RenderTarget = GiBlurTex; }
		pass SurfApply { VertexShader = FullscreenVS; PixelShader = SurfApplyPS; }
	}

	technique LegionGUFog <
		ui_label = "GU-WOW: туман";
		ui_tooltip = "Густой туман с дымкой у камеры, по мотивам comfyatmosphere.\n"
		             "Shift+F11 включает и выключает только туман.\n"
		             "F11 включает и выключает весь мод, если F11 стоит в поле «Клавиша активации эффекта» на вкладке «Настройки».";
	>
	{
		pass MotionDown { VertexShader = FullscreenVS; PixelShader = MotionDownPS; RenderTarget = MoSceneTex; }
		pass MotionEstimate { VertexShader = FullscreenVS; PixelShader = MotionEstimatePS; RenderTarget = LegionGUMotionTex; }
		pass MotionSmooth { VertexShader = FullscreenVS; PixelShader = MotionSmoothPS; RenderTarget = LegionGUMoSmoothTex; }
		pass MotionSmoothSave { VertexShader = FullscreenVS; PixelShader = MotionSmoothSavePS; RenderTarget = MoSmoothPrevTex; }
		pass FogState { VertexShader = FullscreenVS; PixelShader = FogStatePS; RenderTarget = FogCurTex; }
		pass MotionSave { VertexShader = FullscreenVS; PixelShader = MotionSavePS; RenderTarget = MoPrevTex; }
		pass FogSave { VertexShader = FullscreenVS; PixelShader = FogSavePS; RenderTarget = FogPrevTex; }
		pass FogApply { VertexShader = FullscreenVS; PixelShader = FogApplyPS; }
	}

	technique LegionGURays <
		ui_label = "GU-WOW: лучи солнца";
		ui_tooltip = "Лучи солнца сквозь кроны и просветы неба, по мотивам comfyatmosphere.\n"
		             "Ctrl+F11 включает и выключает только лучи.\n"
		             "F11 включает и выключает весь мод, если F11 стоит в поле «Клавиша активации эффекта» на вкладке «Настройки».";
	>
	{
		pass RaysDown { VertexShader = FullscreenVS; PixelShader = RaysDownPS; RenderTarget = RaysSceneTex; }
		pass RaysStatsPass { VertexShader = FullscreenVS; PixelShader = RaysStatsPS; RenderTarget = RaysStatsTex; }
		pass RaysState { VertexShader = FullscreenVS; PixelShader = RaysStatePS; RenderTarget = RaysCurTex; }
		pass RaysSave { VertexShader = FullscreenVS; PixelShader = RaysSavePS; RenderTarget = RaysPrevTex; }
		pass RaysSource { VertexShader = FullscreenVS; PixelShader = RaysSourcePS; RenderTarget = RaysPingTex; }
		pass RaysSoftH { VertexShader = FullscreenVS; PixelShader = RaysSoftHPS; RenderTarget = RaysPongTex; }
		pass RaysSoftV { VertexShader = FullscreenVS; PixelShader = RaysSoftVPS; RenderTarget = RaysPingTex; }
		pass RaysBlur0 { VertexShader = FullscreenVS; PixelShader = RaysBlur0PS; RenderTarget = RaysPongTex; }
		pass RaysBlur1 { VertexShader = FullscreenVS; PixelShader = RaysBlur1PS; RenderTarget = RaysPingTex; }
		pass RaysBlur2 { VertexShader = FullscreenVS; PixelShader = RaysBlur2PS; RenderTarget = RaysPongTex; }
		pass RaysArc { VertexShader = FullscreenVS; PixelShader = RaysArcPS; RenderTarget = RaysPingTex; }
		pass RaysComposite { VertexShader = FullscreenVS; PixelShader = RaysCompositePS; }
	}
}
