# Diorama

A new kind of background (`diorama/html/`): the webcam follows your head, and the screen stops being a picture
and becomes a window. Sit in the middle and you look straight in; lean to the right and you see more of
the left wall, as you would through a real opening. What is behind the glass is a "skin". There are four:

- **Paper Theatre** (`js/stage.js`, the default): a mechanical toy theatre at real size, playing "The Voyage of
  the Petrel" in five scenes with painted card on rods and wires. See "The paper theatre".
- **The Office** (`js/noir.js`): a private investigator's office in the rain, as a 1:10
  miniature, in which a four-night mystery is told by what changes on the pinboard and the desk, by the
  shadows that come to the frosted door, and by the light through the blinds. See "The office".
- **Computer** (`js/pc.js`): the inside of a desktop PC, seen through its glass side panel, at
  about real size. The motherboard is on the far wall, and the tower cooler, the memory and the graphics card
  stand out of it toward you, so there is always something to look round.
- **Test Box** (`js/room.js`): the plain ruled box the technique was proved with, kept for checking the
  tracking.

Live: `https://zeblawrence.github.io/interactive-backgrounds/diorama/html/` (or serve the repo root with
`python3 -m http.server 8000` and open `/diorama/html/`). A camera needs https or `localhost`; a page opened
from a `file:` path cannot have one.

## Using it

- The first visit asks whether to use the webcam or the mouse. **The picture is read in the tab only: nothing
  is recorded, stored or sent anywhere.** The choice is remembered.
- **Move your head** and the view follows: left and right, up and down, nearer and further. When your face
  leaves the picture the view drifts back to the middle, and picks you up again when you return.
- **Calibrate once** (`K`): sit straight in front of the middle of the window with your eyes 60 cm from the
  screen (about an arm's length) and press `K`. That measures the camera's field of view and where its lens
  is, which the page otherwise has to guess. Do it again if you move the camera. Set **Display Size** to
  your monitor's diagonal first: it is what makes the box real size.
- **Without a camera** the mouse stands in for your head, and the wheel moves you nearer and further.

## Menu and URL flags

Top-right button (it fades when idle):

| Item | Key | What it does |
|---|---|---|
| Scene | `S` | Paper Theatre, The Office, Computer or Test Box |
| Scene / Chapter / Lighting | `L` | in the theatre, on to the next scene of the play; in the office, on to the next night; in the computer, its mood: Dread (red, a slow heartbeat), Abyss (deep blue), Toxic (green), Spectrum, Work Light (the case's strip turned up, to see how it is made), Off |
| Track My Head (Webcam) | `C` | the webcam on or off; off, the mouse is your head |
| Calibrate | `K` | sit centred, 60 cm back, and press it (above) |
| Clear Calibration | | back to the guesses |
| Display Size | | steps through monitor diagonals, 13 to 43 inches |
| Camera Preview | `P` | the camera's picture, mirrored, with the irises and the eye point marked |
| Readout | `H` | the eye's position in centimetres, the tracker's rate, the glass's size |
| Full Resolution | | never draw fewer pixels than the display has; the frame rate gives instead (see "Frame rate") |
| Low Power (30 fps) | | 30 fps, no ambient occlusion, smaller shadow maps |
| Full Screen | | |

Not in the menu: a click on the scene is a knock on the glass (in the theatre the effects man obliges; in the office it switches the desk lamp and the picture light off and on),
and `E` starts the next of the things that
otherwise happen by themselves (see "What goes on in there").

Flags: `?skin=theatre` / `?skin=office` / `?skin=computer` / `?skin=box`, `?leds=abyss` (a lighting mode by
name, or one of the office's nights: `client`, `trail`, `warning`, `answer`, or one of the theatre's scenes:
`harbour`, `fair`, `storm`, `calm`, `landfall`), `?event=crawl` (start one of
the random events three seconds in: `crawl`, `eyes`, `descend`, `code`, `morse`, `sag`), `?camera` / `?mouse`,
`?preview`, `?hud`, `?fullres`, `?lowpower`, `?diag=27` (display diagonal in inches). The
settings and the calibration are remembered in `localStorage`.

## How it works

Three steps, each in its own module.

**1. Find the eyes (`tracker.js`).** Each camera frame goes to MediaPipe's Face Landmarker, running in the
tab (WebAssembly, on the GPU where there is one), which returns 478 points on the face including the edge of
each iris. It is fetched only when the camera is switched on.

**2. Turn that into a position in metres (`headpose.js`).** One camera cannot see depth, but it can see a
ruler of known length. A human iris is 11.7 mm across in every adult, give or take half a millimetre, but it
is only 20 pixels wide and it disappears in a blink: read off the iris alone, the distance jumped every time
the viewer blinked and the scene lurched. So the ruler is the span between the outer corners of the eyes,
which is 150 pixels wide, rigid and indifferent to blinking, and the irises only calibrate it: while both
eyes are open, this viewer's span is learned as `11.7 mm x the span's angle / the iris's angle` (a second or
so; the Readout shows it). Sizes are compared as angles between rays from the lens, not as pixel lengths,
because a flat picture stretches things toward its edges and a face near the side of the frame otherwise
reads as nearer than it is and its sideways position comes out short. A turned head's foreshortened span
is corrected from the landmarks' own depth. The result is moved from the camera's frame to the window's
(a webcam picture is not a mirror, so left and right swap), using the window's physical size and the lens's
place on top of the display. A One Euro filter steadies it: hard smoothing while the head is still, almost
none while it moves, because shiver and lag are the two ways this effect fails.

**The backup: head and shoulders.** The face tracker needs the face, and lets go of it when the viewer turns
aside or leans toward the edge of the camera's view, which is exactly when they are looking round the side
of the box. So a second model, MediaPipe's Pose Landmarker, stands behind it. It finds the nose, eyes, ears
and shoulders from the outline of the head and upper body, in profile or half out of the frame. While the
face tracker has the viewer it runs on every sixth camera frame and is taught by it: the width of this
viewer's shoulders (its ruler for distance, since shoulders do not turn with the head) and the small
difference between the two models' idea of where the eyes are, so the view does not jump at the handover.
When the face is lost it runs on every frame and takes over; with the shoulders out of the picture too, the
last distance from the screen is held and only the direction is followed. The face tracker takes back over
the moment it has the face again. The Readout says which of the two has you, and the Camera Preview marks
the backup's points in orange.

**3. Draw the view for that eye (`offaxis.js`).** The window is the rectangle of the screen in the plane
z = 0, and the eye is a real point in front of it. The right picture is an off-axis projection: a frustum
that leans so its four side planes pass through the four edges of the window wherever the eye is (Kooima's
generalised perspective projection; the idea behind Johnny Lee's head-tracked Wii demo). The camera never
turns, only its frustum moves. Turning an ordinary camera instead looks plausible and is wrong: the walls
stop meeting the edges of the screen.

A consequence worth knowing: a still screenshot taken with the head off to one side looks stretched. It is
only right from where the head was.

## Skins

A skin is everything behind the glass, and the shell asks only this of it:

```js
new Skin(scene, renderer, { width, height }, { camera, lowPower, mode })  // the window is width x height metres at z = 0; build behind it (-z), in metres
skin.step(dt, time, eye)   // eye: the viewer's eye in the window's frame, metres
skin.update(renderer)   // optional: work to do before each frame is drawn (light probes)
skin.look               // optional: { ao: { radius, intensity }, bloom: { strength, radius, threshold }, exposure, vignette }
skin.cycleMode()        // optional: a mood toggle the menu shows as "Lighting"
skin.knock()            // optional: the scene was clicked
skin.trigger(name)      // optional: start one of its random events
skin.dispose()          // the window was resized
```

The Test Box is sized from the window, so its open face is exactly the screen. What is in it is there to
give the eye depth to measure: a ruled grid on every wall, things hung at six depths, shadows that pin each
to a wall, and one ball on a rod that comes out through the glass.

## The paper theatre

A table-top toy theatre at real size: the screen is its front, about 55 cm wide on a 25-inch display. A
painted proscenium stands a couple of centimetres behind the glass, with a red curtain and a row of
footlights, and behind it a stage 33 cm deep on which everything is a piece of painted card worked from off
stage. It suits the window because a toy theatre is already a stack of flat things at different depths, each
facing the audience: move your head and the rows of the sea shear past one another, and from the side you
can see into the wings. (`js/stage.js` is the theatre and its machinery, `js/stageart.js` cuts and paints the
card, `js/stageplay.js` is the play and has no three.js in it.)

### The play

"The Voyage of the Petrel", five scenes of a little over a minute each. Between scenes the lights go down
and the scenery changes behind them; after the fifth the curtain falls, waits nine seconds, and rises again.
A placard at the foot of the stage names the scene, and a line of caption opens each. `L` goes on to the next.

| Scene | What is on | What happens |
|---|---|---|
| I, **The Harbour** | The town, the quay, the lighthouse; a dawn sky | The sun comes up on its rod, the windows go dark as it gets light, and the Petrel leaves the quay. |
| II, **Fair Wind** | Open sea, fair-weather cloud, the painted panorama of islands | The islands are wound past, the sun crosses, and dolphins leap between the rows of waves. |
| III, **The Storm** | A slate sky, black cloud let down, rain on its threads | The sea heaves to three times its swell, lightning is dropped in, and a serpent rises round the ship: tail, two humps and a head, each on its own rod. |
| IV, **The Calm** | Night: the moon on its rod, twenty-six stars on threads | A whale surfaces beside the ship, blows twice, shows its flukes and sounds. A star falls down a wire. |
| V, **Landfall** | The harbour again, at sunset and then dark | The Petrel comes in to the quay, the town's windows and the quay's lanterns are lit, and there are fireworks. |

Now and then, in any scene but the storm, a fish jumps.

### How it is made

- **Card.** Every piece is drawn once as an outline, in millimetres, and that outline is used twice: extruded
  1.2 mm thick as the piece's geometry, so it has an edge and throws a shadow, and as the clip its paint is
  laid inside. The paint is canvas strokes in the same millimetres (gradients, brush marks, the details),
  finished with paper grain and the dark line a blade leaves along a cut edge. A player of several pieces
  (the ship: spars, two jibs, sails, hull, flags) is a few cards a fraction of a millimetre apart.
- **Machinery.** Things that rise have iron rods down through slots in the stage floor; things that are
  let down hang on threads from battens over the stage. The sea is four rows of waves, paler and smaller
  toward the back, sliding against one another and bobbing at twice that rate. Each player has a place on
  stage and a way off (into a wing, down a slot, up into the flies) and eases between the two.
- **The house.** The proscenium is one painted card with the arch cut out of it: columns, a gilt frame, a red
  frieze with swags and the piece's name in a cartouche. Behind it are two pairs of wings, two borders, and
  the curtain: two halves of red cloth in folds that are drawn to the sides and gathered there.

### How it is lit

As a stage is. Footlights: a spot on a shelf in front of the proscenium, behind a gilt trough with nine
lamps, shining up the scenery so shadows climb it. A light under the arch whose colour and level are the
time of day. A little house light from where the audience sits, on the proscenium's front. All three have
shadow maps, redrawn every frame because nothing here stands still. The sky cloth is lit from behind: a
two-colour gradient laid into its emissive map and changed through each scene. The moon, the stars, the
windows, the lanterns, the lighthouse and the fireworks glow by themselves. Bounce, reflections and contact
shadows are the computer's.

### Limits

- The art is drawn in code, with curves and washes. It is meant to look like a printed toy-theatre sheet,
  and it is simpler than a good one.
- Shadows from the footlights are hard-edged and go straight up, so a roof can throw a black wedge on the sun
  behind it. That is what footlights do, but a real row of lamps would soften it.
- No sound.

## The office

A room box, the kind a miniaturist builds: the screen is its fourth wall, 3 m of ceiling in the height of
the window and 4 m deep, so on a 27-inch display it is a 1:9 model about 45 cm deep. It is a corner office:
the back-left corner is cut off by a wall at 45 degrees with the door in it, so the door's frosted glass
half-faces you. The pinboard and the window are on the back wall, the desk in front of the window, the
filing cabinets on the left, the bookcase and the safe on the right. (`js/noirparts.js` builds it,
`js/noirprint.js` paints everything flat, `js/noirstory.js` is the story and has no three.js in it.)

### The story

Nobody is ever in the room while you watch. A night lasts two and a half minutes; then the day between is
run through in sixteen seconds (the sun's stripes sweep the floor, the clock's hands spin, and the room is
rearranged in the dark before dawn), and the next night begins with one line of caption. `L` goes straight
on to the next night. Four nights, then Monday again:

| Night | What the room shows | What happens |
|---|---|---|
| Monday, **The Client** | An empty board with the city's map on it; no coat on the stand | The telephone rings out. A woman in a wide hat comes to the door, knocks, waits, and pushes an envelope under it. |
| Tuesday, **The Trail** | The front page stood against the typewriter: JEWELLER VANISHES. The board begun: the jeweller, his shop, a pawn ticket, string to the map, WHO GAINS? Quill's coat and hat on the stand, a cigarette still going | Across the street a window lights up with somebody in it, and the binoculars catch the light. A heavy man in a bowler tries the door handle. |
| Wednesday, **The Warning** | Turned over: drawers out, paper across the floor, the visitor's chair on its side, a bullet hole in the door glass, and DROP IT knifed to the front of the desk. The board has grown: the man in the bowler, the hotel, the sapphire, an insurance policy in the wife's name | Lightning. The telephone rings seven times. The man in the bowler stands at the door for a while, then goes. |
| Thursday, **The Answer** | Every string on the board now ends at the client's photograph, ringed in red: "she hired me to look everywhere else". FINCH FOUND ALIVE. A folder stamped CASE CLOSED. The safe stands open with the sapphire in it. The hole in the glass is taped | A patrol car's lights turn in the street. Two officers walk her past the door. The rain stops. |

Things that happen on any night: the hotel sign across the street goes on and off and its E is failing, the
elevated train passes with its windows lit, somebody walks down the corridor, a mouse comes out of the
skirting to the waste bin (move your head fast and it bolts), a moth finds the lamp.

### What is in it

- **The door**: its pane is a painting redone whenever somebody stands behind it: the corridor's light, the
  lettering (painted on the far side, so it reads backwards from in here), and each visitor as a shadow that
  grows sharper and darker as they come up to the glass. The leaf rattles on its hinge when it is knocked.
- **The window**: a sash window in a 25 cm reveal behind a venetian blind of thirty-nine slats on two tapes,
  three of them bent where somebody keeps parting them to look down at the street. Outside: the brick front
  of the hotel 9 m away with its lit rooms and its sign, the train's track between, and rain.
- **The pinboard** is one painting per night, 1.2 pixels to the millimetre of the room: cork, photographs,
  clippings, notes, pins, and string with the shadow it throws.
- **The desk**: a banker's lamp, a typewriter with a sheet in it, a telephone whose handset jumps when it
  rings, a brass nameplate, an ashtray, and what each night leaves on it.
- **The rest**: two filing cabinets with every drawer its own, a bookcase full of books and box
  files, a safe standing cornerwise with a brass dial, a cast-iron radiator, a swivel chair left as it
  stopped turning, a coat stand that has a coat on it when Quill has been in, a ceiling fan, a wall clock
  that keeps the story's time, a calendar that turns a page a night, a framed licence, a rug, a waste bin,
  an umbrella stand, skirting, dado, chair rail and cornice on every wall.

### How it is lit

- **The street** is one spot lamp outside the window with a 2048 shadow map, shining in through the blinds:
  the stripes across the floor are real shadows of the slats. Its colour is whatever is out there at the
  moment: the street lamp's blue-white, the sign's red while it is lit, lightning, a patrol car, the train's
  windows. Between nights the same lamp is the sun and is carried across the sky.
- **The desk lamp** is a warm spot under the green shade, with a shadow map. A click switches it and the picture light over the board off and on.
- **The corridor's light** through the door's pane is a third spot with a shadow map, so the filing cabinets
  and the coat stand shadow the floor behind them. The picture light over the board has none (nothing
  stands between it and the board), and the sapphire's is a cone aimed out through the safe's doorway, so
  it cannot shine through the steel. The lamps' glowing parts are kept out of the reflection cube: a
  reflection from the cube is not shadowed by furniture, and each has a real lamp for its highlight.
  Everything else is the computer's: the probe volume for bounced light, the corrected
  reflection cube, ambient occlusion, bloom.
- **A thing learned.** three.js stops the inverse-square law at 10 cm: it clamps the squared distance at
  0.01. That is right for rooms in metres and wrong for a room 30 cm tall, where every lamp within a metre
  of the miniature lit as if it were a metre away and the desk lamp threw no pool at all. The office's
  materials replace that clamp (3 mm).

### Limits

- Things lying flat on the desk are seen nearly edge-on, because your eye is level with the middle of the
  room. Everything the story needs you to read is on a wall or stood up.
- The people are shadows on a pane. There is nobody to model, and the story is written so that there need
  not be.
- No sound. A telephone that rings silently is a handset that jumps.
- During the sixteen seconds of daylight a hairline of sun still gets in along the top of the right-hand
  wall (the shadow map's bias against a coincident edge).

## The computer

A mid-tower's main chamber seen through its left side panel, so the rear of the case is on the left. It is
built in metres at the real parts' sizes (`js/pcparts.js`) and scaled to fill the window's height: real size
on a display about 31 cm tall, 8% over on a 27-inch one.

- **The motherboard** is full-size ATX. The board itself is painted at load, ten pixels to the millimetre
  (`js/pcboard.js`): matte black solder mask, some 250 routed bundles of traces with mitred 45-degree bends
  (the memory bus with its length-matching serpentines, differential pairs down to the slots, fat power
  traces from the regulators), 1,400 vias, a few hundred painted chip resistors and capacitors and small ICs
  with laser marking, tinned mounting holes and white silkscreen. A normal map made from a height map painted
  alongside lifts each trace its real 35 microns, so a raking light picks them out. Everything taller than
  half a millimetre is geometry: the regulator heatsinks with milled fins, rows of polymer capacitors and
  chokes, four DIMM slots, armoured expansion slots, M.2 and chipset heatsinks, power and SATA connectors,
  pin headers with every pin, the clock battery.
- **The tower cooler** has a nickel cold plate, six heat pipes that run up through sixty aluminium fins and
  end in caps above the top plate, and a 120 mm fan clipped to its side.
- **The memory** is four sticks in aluminium jackets with a light bar along the top of each.
- **The graphics card** is a 2.75-slot, 30 cm card standing out of its slot: a printed backplate, a stack of
  130 fins you look into edge-on, three fans underneath (lean down to see them), a lit name along the
  edge that faces you, and a strip under it that lights the shroud below.
- **Fans**: rear, two front, two top, each a frame with a duct, four struts, a nine-blade swept and twisted
  rotor and a light ring. They turn at about 50 rpm. A real fan turns ten times faster, which at 60 frames
  a second is either a blur or a strobe; slow, you can watch the blades.
- **Cables** are individually sleeved wires: the 24-pin as a 12 x 2 ribbon into a rubber grommet, the 8-pin
  processor lead, and two 8-pin leads from the graphics card down through the shroud.
- The names printed on things are invented.

### The mood

It is dark in there. The case's own strip is a failing tube: it gives a little cold light and stutters now
and then. Most of what you see is lit by the LEDs' colour and its bounce, the room outside the glass is
moonlit, and the corners of the picture fall away. In Dread the LEDs beat, twice to the bar, about forty
times a minute. Work Light turns the strip up so the build can be looked at.

### What goes on in there

Always (`js/pclife.js`): dust drifting on the fans' air from the front intake to the rear, lit by whichever
lamp it is passing; the motherboard's two-digit debug display reading the processor's temperature; the
drive-activity light flickering by the front-panel header.

Now and then, each on its own random timer (the first of each within half a minute to five minutes, then every two to nine):

| Event | What happens |
|---|---|
| `crawl` | A black widow comes out of the lower cable grommet, walks about the tray and over a drive's label, and goes back in. Her feet stay where she plants them until she has walked past them. |
| `descend` | She lets herself down on a thread just behind the glass, in front of the lit memory, hangs there turning (the red hourglass is on her underside, which is the side she shows), and climbs back up. |
| `eyes` | Something in that grommet opens its eyes. They follow your head. |
| `sag` | The power sags: the lights stutter and go out, the fans coast down, and after two seconds of dark it all comes back with the fans racing and the display running through boot codes. Sometimes the eyes are open in the dark. |
| `code` | The debug display stops showing a temperature and says something else, twice. |
| `morse` | The drive light stops flickering and starts spelling. |

The head is the cursor here, so the three verbs are the head's. **Move fast** and the spider freezes (on her
thread she draws her legs in) and the eyes shut. **Lean in** closer than about 40 cm and the eyes will not
open. **Click** (a knock on the glass) and whatever is out bolts for where it came from, and the strip
stutters.

### How it is lit

- **Every glow is a lamp.** The case's white strip (two lamps along it), the memory's light bars and the strip
  under the graphics card are real lights with shadow maps, so they throw shadows and highlights that move as
  your head does. The scene is still (only fan blades turn, and they cast nothing), so each shadow map is
  drawn once.
- **Bounced light** (`js/gi.js`). three.js lights a surface only with light straight from a lamp, which in a
  closed box is most of the way to wrong. So a grid of light probes fills the chamber (about 250 of them, 5 cm
  apart). At each the scene is rendered into a small cube map and reduced to order-1 spherical harmonics, in
  a 3D texture that every surface reads its indirect light from. The probes see surfaces lit by the lamps and
  by the volume as it stood a moment ago, so each pass round the grid adds a bounce and it converges on the
  multi-bounce answer. Two probes are redone every frame, for ever, so when the LEDs change colour the
  bounced light follows within a second or two. The fan rings, the card's name and the board's accent strips
  have no lamp: the probes see them glowing, and that is their light.
- **Reflections** (`js/gi.js`). A cube map of the chamber, one face redrawn each frame, with mip levels standing
  in for roughness. The lookup is corrected for parallax against the chamber's own walls, so a reflection on
  brushed aluminium slides as your head moves, and it is held down where the probes say little light
  arrives, so a bright wall does not shine out of a crevice.
- **The room.** Outside the glass is a room with a window in it, which only the probes and the reflections
  see. Each lighting mode multiplies it by a colour (moonlight, in all but Work Light). It is all that lights
  the chamber when the LEDs are off and is what the polished parts facing you reflect.
- **Contact shadows** (`js/post.js`). Ground-truth ambient occlusion in screen space, at half resolution,
  darkens the creases the lamps and probes are too coarse for. Then bloom on whatever glows, and ACES.

What this is not: it is not path tracing. The bounced light is smooth (a probe every 5 cm cannot shadow a
capacitor), the lamps are points, so their shadows have hard edges where a real strip's would be soft, and
the reflections are of a box, not of the parts in front of one another. The shadow maps are drawn once, so
what moves (the spider, the fan blades) casts no shadow from the lamps; ambient occlusion is what sits the
spider on the tray.

### Materials

Fourteen scanned sets from ambientCG (CC0), fetched by `tools/fetch.mjs` and listed with their sources in
`html/assets/manifest.json`. The computer's are tiled 2 to 30 cm to the repeat, because this is a small world: on a 4K
display 60 cm wide a surface at the glass gets 6,400 pixels a metre, six times Hangar's budget.

| Key | Asset | Used for | Licence | Source |
|---|---|---|---|---|
| `aluminium` | Metal 011 | heatsinks, memory jackets, the backplate, fins | CC0 | https://ambientcg.com/a/Metal011 |
| `paint` | Metal 027 | the case: powder-coated steel | CC0 | https://ambientcg.com/a/Metal027 |
| `plastic` | Plastic 006 | fan frames and blades, shrouds | CC0 | https://ambientcg.com/a/Plastic006 |
| `mesh` | Sheet Metal 001 | perforated panels | CC0 | https://ambientcg.com/a/SheetMetal001 |
| `weave` | Fabric 004 | cable sleeving | CC0 | https://ambientcg.com/a/Fabric004 |
| `rubber` | Rubber 004 | grommets | CC0 | https://ambientcg.com/a/Rubber004 |
| `floor` | Wood Floor 051 | the office floor | CC0 | https://ambientcg.com/a/WoodFloor051 |
| `wood` | Wood 049 | the desk, the door, the chairs, the mouldings | CC0 | https://ambientcg.com/a/Wood049 |
| `woodLight` | Wood 051 | the bookcase, the window frame, panels | CC0 | https://ambientcg.com/a/Wood051 |
| `plaster` | Painted Plaster 017 | the office walls, dado and ceiling | CC0 | https://ambientcg.com/a/PaintedPlaster017 |
| `leather` | Leather 037 | the swivel chair, the blotter | CC0 | https://ambientcg.com/a/Leather037 |
| `cloth` | Fabric 026 | the coat, the hats | CC0 | https://ambientcg.com/a/Fabric026 |
| `carpet` | Carpet 016 | the rug | CC0 | https://ambientcg.com/a/Carpet016 |
| `paper` | Paper 001 | files, loose sheets, money | CC0 | https://ambientcg.com/a/Paper001 |

The office also uses `paint` (the filing cabinets, the safe, the radiator, the blinds).

Author: ambientCG (Lennart Demes); as in Hangar, that credit is an assumption about who makes ambientCG's
assets, not a field from its API. The circuit board, the labels and the room are painted in code.

## Frame rate

Hangar's rule was that the frame rate gives way before the resolution. Here the picture is steered by your
own head, and one that lags or stutters stops reading as a window. So `js/governor.js` does it the other way
round: it holds 60 frames a second by drawing fewer pixels (100, 80, 65, then 50% of native each way; the
canvas still fills the window and keeps 4x MSAA), and only if half is not enough settles for a steady 30. It
only steps down; a resize or a change of scene starts again from the top. **Full Resolution** in the menu
turns that off: the pixels stay and the frame rate gives. The Readout shows what is being drawn.

## macOS app

`swift/` is a native port: a menu-bar app that draws the diorama behind your desktop icons and windows, and
follows your head with the Mac's camera. Requires macOS 14+ and the Xcode command line tools.

```sh
cd swift
./build.sh             # builds build/Diorama.app
open build/Diorama.app
./build.sh --install   # or: copy to /Applications and launch
```

Control it from the cube icon in the menu bar: the scene (Paper Theatre, The Office, Computer, Test Box); the
scene's own Scene / Chapter / Lighting item, as on the web; Head Tracking (Camera); Calibrate and Clear
Calibration; Readout (the web's readout, as lines in the menu); Click Desktop to Knock; Full Resolution; Low
Power (30 fps, no MSAA, no ambient occlusion, and each scene's own savings); Launch at Login; Quit. A click on
empty desktop is the web's click on the scene, a knock on the glass: a `CGWindowList` hit test ignores clicks on
windows, and the pointer is polled each frame, so no Accessibility permission is needed. Chapter captions fade
in low on the screen, where the web shows them. Run only one of the backgrounds at a time: they all draw at the
same desktop level.

**The camera.** The first launch switches head tracking on, which is when macOS asks for the camera; the
question is the system's own, and `NSCameraUsageDescription` in the app's `Info.plist` says what it is for.
The picture is read on this Mac, a frame at a time, to find your eyes; nothing is recorded, stored or sent
anywhere. Say no (or have no camera) and the pointer stands in for your head, as on the web, and a note says
so. Head Tracking in the menu switches it off, and off means released: the capture session is stopped and torn
down, so the camera's light goes out. The same happens when the screens sleep or the session is locked, and it
is taken back when they return. The app is signed ad hoc with neither the sandbox nor the hardened runtime, so
it needs no camera entitlement; the usage description is enough.

Developer flags:

```sh
swift run Diorama --preview                         # a normal window instead of the desktop (mouse, never the camera)
swift run Diorama --render out.png --at 20          # no window, no camera, simulated time: save a frame, exit
swift run Diorama --render out.png --skin office --mode warning   # theatre | office | computer | box; --mode is the web's ?leds=
swift run Diorama --render out.png --head 0.25 0 0.5              # the eye, metres from the screen's centre: right, up, toward you
swift run Diorama --render out.png --cursor 0.8 0.6               # ... or the pointer standing in for the head (fractions, y up)
swift run Diorama --render out.png --skin computer --event crawl --at 9   # start a random event 3 s in (the web's ?event=)
swift run Diorama --render out.png --knock-at 5 --at 6            # a knock on the glass
swift run Diorama --render out.png --crop 0.2 -0.5 4              # magnify the view round (x, y), -1..1, four times
swift run Diorama --render out.png --px 2560 1600 --diag 16       # pixels, and the display's diagonal in inches
swift run Diorama --render out.png --bench 120                    # then time 120 more frames on the GPU
swift run Diorama --render out.png --hide shadows,gi,reflections,ao,bloom   # leave parts of the lighting out
swift run Diorama --render out.png --seed 7 --log --show-nan --low-power
swift run Diorama --selftest                        # the web's node tests of the pure modules, against the Swift ports
swift run Diorama --face-image face.jpg             # run the tracker on a still picture and print the head it finds
swift run Diorama --preview --stats                 # log the GPU time per frame
swift run Diorama --camera --camera-fov 70 --mouse --hud --fullres   # force the settings, as the URL flags do
```

`--render` steps the scene sixty times a simulated second and draws every frame offscreen (small, then the
last one at full size), so the light probes and the reflection cube converge as they do on the web; it works
with the display asleep and never opens the camera. `--snapshot` takes the same options in a real window, in
real time. Run from the package, the app reads the material scans from `../html/assets`; `build.sh` copies them
into the bundle.

Like the other ports it follows the web version file for file (`Diorama.swift` ← `app.js`, `OffAxis.swift`,
`HeadPose.swift`, `Governor.swift`, `GI.swift`, `Room.swift`; `Stage.swift`, `StageArt.swift`, `StagePlay.swift`;
`Noir.swift`, `NoirParts.swift`, `NoirPrint.swift`, `NoirStory.swift`; `PC.swift`, `PCBoard.swift`,
`PCParts.swift`, `PCLife.swift`; `Tracker.swift` ← `tracker.js`) with the numbers unchanged, and renders with
Metal directly. Where the other apps draw each thing with a shader of its own, this one has a small retained
scene graph in the shape of three.js's (`Draw.swift`: objects, standard and basic materials, spot, point and
hemisphere lamps, layers; `RenderView.swift` draws it), because the scenes are built as three.js scenes, part
by part, and port line for line that way. The standard material is three's physical one: the same BRDF, lamp
fall-off and shadow filtering, normal, roughness, metalness and emissive maps, `gi.js`'s irradiance volume and
parallax-corrected reflection cube, then `post.js`'s stack: 4x MSAA, normals from depth, ground-truth ambient
occlusion at half resolution with its denoise, three.js's UnrealBloomPass, the vignette and ACES. The painted
card, the prints and the circuit board are drawn with the canvas 2D calls the web uses, over Core Graphics
(`Canvas2D.swift`), and outlines are cut with a port of earcut (`Shape.swift`), as three.js does it.

What differs from the web, and why:

- **The tracker is Apple's Vision framework, not MediaPipe.** Vision gives the outline of each eye, and
  `headpose.js`'s geometry and filtering run unchanged on its corners (the camera's picture is taken unmirrored,
  and Vision's bottom-left origin is turned over to the picture's top-left). But Vision has no iris, so the
  eye-corner ruler is never taught your own span and stays at the typical 90 mm: before Calibrate, distance can
  be out by the few per cent people differ by. The head's turn comes from Vision's yaw instead of landmark depth.
  The backup is Vision's body pose (nose, eyes, ears, shoulders) in place of the Pose Landmarker. The camera
  runs at 640 x 480 and 30 frames a second on its own queue.
- **The glass is measured, not guessed.** macOS reports the panel's size (`CGDisplayScreenSize`), so there is
  no Display Size item; `--diag` overrides it for a display that does not say.
- **Several screens.** There is one camera and one head. The camera is taken to be on top of the built-in
  display (or the main one, on a Mac without), every other screen is placed beside it as the Displays
  arrangement has it, each at its own scale and all in one plane, and each screen draws its own correct view of
  its own box for where your head is relative to it. Screens at an angle to each other are not allowed for.
- **No wheel.** A wallpaper gets no scroll events, so in mouse mode the head's distance stays at 60 cm.
- **No Camera Preview**, and the Readout is lines in the menu and not an overlay.
- **Shadow maps** are filtered with nine hardware-compared taps a texel apart; three's `PCFSoftShadowMap`
  weights its taps a little differently, so a shadow's edge is softer or harder by a fraction of a texel.
- The denoise's noise texture is white noise where three.js builds its own from simplex noise; the dust, the
  rain and every random timer draw from the system's generator (or `--seed`), so no two runs match the web's
  frame for frame.

On an M3 MacBook Pro at 2560 x 1600 with 4x MSAA, by `--bench 120`, a frame takes 8.8 ms of GPU time in the
theatre (5.7 in Low Power), 10.2 in the office (6.2), 14.2 in the computer (9.4) and 5.9 in the test box, so
each holds 60 frames a second at that size with room to spare, and the scenes' own stepping is under half a
millisecond on the CPU. In the theatre, ambient occlusion is 2.5 ms of that, the three shadow maps redrawn
every frame 1 ms, and the probes and the reflection cube a quarter of a millisecond. Those are offscreen
figures: the governor (`Governor.swift`, as on the web) is there for displays with more pixels. The tracker,
timed on a 512 x 512 photograph, costs 4.2 ms a camera frame for the face and 8.9 ms on the frames where the
body backup runs too (every sixth while the face is in view), which at 30 frames a second is roughly a seventh
of one core; that is an estimate from a still, not a measurement of the live camera.

**Checked** (offscreen, against the web version in a browser at the same size, eye and moment): the test box
from five eye positions; the theatre's five scenes, with the harbour from the right, the left and above; the
office's four nights, with Monday from the same three; the computer in Dread, Abyss, Spectrum and Work Light,
Dread from the same three, and the eyes, the crawl and the descent. Region for region the native picture is
within a few per cent of the web's brightness. Also rendered and looked at, without a web picture beside them:
the theatre's curtain, scene change, closing and cues; the office's telephone, train, client and envelope,
lightning, watcher, patrol car, escort, the day between nights and the lamp's chain; the computer's display
codes, Morse, power sag and knock; Low Power; an eye 25 cm from the glass. `--selftest` runs the web's tests
of `offaxis`, `governor`, `headpose` (face and body), `stageplay` and `noirstory` on the Swift ports.
`--face-image` on a photograph found the face and put the head where the picture implies.

**Not checked: the live camera.** No capture session has been run: not the permission question, not the
frame rate, not how steady or late the tracked view feels, not the camera being released on sleep, not
Calibrate (which needs a live face), not head yaw (Vision reported none on the test photograph, so that path is
unexercised). Nor a second screen, nor the desktop-level window, the menu, the captions or the click monitor
in use. The three scenes have only been drawn offscreen: in a window, in real time, only the test box has
been run (one preview snapshot), so the governor and the frame pacing are untried with them.

## What has and has not been checked

- `node --test 'diorama/tests/*.test.mjs'` (Node 22 or newer; 37 tests): the window's corners land on the screen's
  corners for any eye; a point in the plane of the glass does not move; things behind it follow the head and
  things in front move against it; a head put at a known place is recovered from synthetic landmarks, at
  the centre, 30 degrees off the lens's axis and with the head turned; a blink changes neither the distance
  nor what was learned; the focal length moves the distance but not the sideways position; the picture's
  left is the viewer's right; the window's size in metres; the filter's steadiness and lag.
- In a browser, with a photograph fed to the tracker as a fake camera: the model loads and runs at the
  stream's 30 Hz, a face moved to the picture's left moves the eye right, up moves it up, a face two-thirds
  the size reads half as far again (40 to 60 cm), the eye span is learned from the irises, Calibrate puts
  the eye at (0, 0, 60 cm) and leaves sideways distances as they were, and a lost face lets the view drift
  home. With the face painted out of the photograph the backup took over on the next frame and followed
  the head sideways within 2 cm of where the face tracker had put it (distance within 4 cm). A blink cannot be tested with a photograph: that is covered by the node test, with synthetic lids.
- The computer, in a browser at 1400 x 788 with the eye pinned from the console: the centred view, views from
  the upper right and lower left, close-ups at a 4K display's pixel density, every lighting mode including
  Off, switching scenes, and three rebuilds without a leaked texture or geometry. No shader errors.
- The paper theatre, in a browser at 1400 x 788 and 1600 x 900 with the eye pinned from the console: each of
  the five scenes, the curtain part-way open and a view from up and to one side looked at; two whole
  performances run through at thirty steps a second with every cue, caption and phase counted and every
  position checked for a number that is not finite; the click and the E key; two rebuilds and a round of the
  four scenes without a leaked texture or geometry. No shader errors. `stageplay.js` has six node tests.
  **Not checked:** any of it with a real head in front of a real display, and the frame rate. This scene
  redraws three shadow maps every frame, which the others do not; the geometry in them is light (flat
  cards), but the cost was not measured.
- The office, in a browser at 1400 x 788 and 1600 x 900 with the eye pinned from the console: each of the
  four nights and the day between looked at; the pinboard, the door with a visitor at it and the safe at
  three to four times magnification; the whole cycle of four nights run through at thirty steps a second
  with every beat and caption counted (the envelope arrives, the door rattles); the lamp's chain, the mouse,
  the moth and the train started by hand; two rebuilds and a round of the three scenes without a leaked
  texture or geometry. No shader errors. `noirstory.js` has seven node tests of its own.
  **Not checked:** any of it with a real head in front of a real display; whether two and a half minutes a
  night is the right length to live with; the frame rate, which was not measured for this scene at all (it
  has one 2048 and one 1024 shadow map where the computer has two cube maps, so it should cost less, but
  that is an expectation, not a measurement).
- What goes on in there, the same way: each event started from the console and looked at (the spider on the
  tray and on her thread at nine times magnification, the eyes, the display reading `HE`, the dark of a power
  sag and the recovery from it); a knock sends the spider home and up her thread; the eyes shut when the eye
  is put 30 cm from the glass; twenty minutes of simulated time with every timer running, without an error.
  **Not checked:** how any of it reads in motion at 60 fps on a real display, whether the dark modes are too
  dark or the heartbeat too insistent in a lit room, and the Morse (its timing was not decoded by eye).
- **Not measured reliably: the computer's frame time.** On this M3 at 3840 x 2160 a frame took about 50 ms
  (the main pass 37, ambient occlusion 7, bloom 6), which is 20 frames a second at full resolution, and the
  governor walked it down to 1920 x 1080. But those numbers were taken while another browser on the same
  machine had this page open with the webcam running, so they are pessimistic by an unknown amount. The cost
  is pixels (lamps, MSAA, full-screen passes), not geometry: a depth pre-pass was tried and made it slower.
- **Not checked: a real head turning to profile or leaving the edge of a real camera's view.** A photograph
  cannot turn; the backup's behaviour there rests on the pose model and on the node tests' synthetic
  profiles.
- **Not checked: a real webcam with a real person in front of it.** The automated browser has no camera.
  How steady it feels, how much it lags, and whether the default field of view (62 degrees before
  calibration) is near enough for a first look are for the owner to judge.

## Limits of the proof of concept

- One viewer: the picture can only be right for one pair of eyes, and it is drawn for the point between them
  (no stereo, so the depth comes from motion, not from the two eyes disagreeing).
- The lens is assumed to sit on top of the display the page is on and to look straight out. A laptop lid
  tilted back, or a camera on a different monitor, puts an error on the position that Calibrate removes at
  the calibrated spot and mostly removes elsewhere.
- Tracking runs on the main thread at the camera's frame rate, so the view is a camera frame or two behind
  the head. There is no prediction yet. While the backup has the viewer both models run on every frame, and
  the tracking rate fell from 30 to about 20 a second on an M3.
- The backup is cruder than the face tracker: a few centimetres off, more when the shoulders are out of view.
- The glass's size depends on the Display Size setting; browsers do not report a monitor's real size.

## Credits

Tracking: MediaPipe Face Landmarker and Pose Landmarker (lite) (`@mediapipe/tasks-vision` 0.10.14 from
jsDelivr, models from Google's `mediapipe-models` bucket), Apache 2.0. The method: Robert Kooima, *Generalized Perspective
Projection* (2008); Johnny Chung Lee, *Head Tracking for Desktop VR Displays using the Wii Remote* (2007);
Casiez, Roussel and Vogel, *1 Euro Filter* (CHI 2012).
