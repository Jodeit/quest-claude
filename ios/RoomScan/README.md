# RoomScan (iPhone / iPad Pro)

Scans a room with Apple's RoomPlan (LiDAR) and sends it to a **roomscan** server
([`spatial/`](../../spatial/README.md)), where an LLM turns it into an IFC model.

- **Scan:** Apple's own RoomPlan scanning UI, with its coaching and the processed 3D result. **Scan a
  room** on the home screen goes straight into the camera as *Room 3* (or whatever number is next);
  tap the name on the scan screen to name it, which the saved scan and the server copy both take.
  Below the camera: one guidance card (an icon that says what kind: orange and pulsing for
  something wrong, like moving too fast or a finger on the lens; blue for where to point; green
  when it's good), a timer, chips that count walls, doors, windows and objects as RoomPlan finds
  them (with a tick on the haptics each time one appears), and camera-app controls: cancel, gray on
  or off, a shutter in the middle, **Done**.
- **Keeping it smooth:** RoomPlan needs most of the phone, so the app's own work while scanning is
  kept off the main thread and cheap: the gray overlay projects only the unphotographed cells, with
  one matrix per frame and nothing allocated per cell, drops those off screen, renders its gray copy
  as one 8-bit channel with no colour management, and shows mask and gray from the same frame;
  coverage tests each cell only against frames on that wall's room side and within reach; the
  photo-real pass copies the LiDAR mesh out for its coverage off the main thread and reuses one
  wireframe material; the live JSON is encoded off the main thread.
- **Live:** while you scan, the room as RoomPlan currently understands it goes to the server every
  2 seconds (newest only, never queued up). An LLM watching the server sees walls, doors and
  furniture appear and can tell you what's missing. Turn it off in Settings to send only the end result.
- **Final:** the processed room is saved on the phone (RoomPlan JSON plus a USDZ 3D model, both in
  the Files app under RoomScan) and replaces the live version on the server.
- **Plan:** every saved scan has a report PDF, drawn on the phone with no server, organised the way
  an organizer works, by spot: the floor plan with every spot numbered (walls with lengths, doors,
  windows, furniture, floor area, ceiling height); then a page per spot (each storage unit, and
  anything named, holding products or photographed) with its front and shelves, size and openings as
  estimates beside tape measurements, the products that go there and its photos; then a page per
  wall with its elevation, photos and products; then the product list, every measurement, and all
  the photos. Feet and inches
  when the phone's region is the US. Tap **Plan** to preview it; its share button mails or AirDrops it.
  The plan page links: tap a wall to jump to its elevation page, or a numbered spot to its page,
  which leads with the unit's front elevation (the front photo to scale with its shelves, or, when
  nobody faced it straight on, drawn to scale from the scan's box). Each of those pages has **‹ Plan**
  back, and a wall's elevation links each unit outlined on it to that unit's page.
- **Photos:** the **Photo** button on the scan screen takes a picture from the scanning camera without
  stopping the scan. Each one keeps where the phone stood and which way it faced, so the plan shows it
  as a numbered pin with a wedge in that direction, names what it faced (the nearest object straight
  ahead, else the wall), and adds photo pages. Photos stay on the phone (`photos/` in the scan's
  folder) and in the PDF; they aren't sent to the server. Pause for a moment when you take one: the
  frame is the scanning camera's (about 1920×1440), so movement blurs it.
  **Camera Control** (iPhone 16) and the volume buttons are meant to work as the shutter too; iOS may
  only deliver those presses to apps that run their own camera, and RoomPlan runs it for us, so this
  is unconfirmed on a device.
- **Wall elevations:** while you scan, the app quietly keeps up to 150 frames (960×720), whenever the
  phone is held fairly still and has moved 30 cm or turned 15° since the last one. After the scan it
  projects the best of them onto each wall, giving a straight-on, to-scale photo of every wall seen
  from inside the room. The PDF gets a page per wall with its width and height and the doors, windows
  and objects on or against it outlined, labelled as on the plan. Flat things on the wall are true to
  scale; anything standing out from it (cabinet fronts, furniture) is smeared a little, and parts no
  frame saw are gray. Frames are kept in the scan's `frames/` folder (10–20 MB a scan), so the
  elevations can be redrawn (**More → Rebuild elevations**). Each wall is painted from up to 30
  frames picked for what they really see of it (no other wall in the way), the ones adding the most
  not yet covered first; at each spot the best frame wins by a wide margin (head-on, sharp, close,
  away from its edges) rather than several being averaged, which on a real closet scan had doubled
  shelving and let the scan's blurriest frames paint a whole wall. Parts no frame saw are hatched. A frame only paints a spot if no other
  wall stands in the way (doors, windows and openings excepted), and where storage or an appliance
  stands against the wall, its front face is used instead of the wall behind it. Tuned against a
  real two-space scan with a numpy copy of the method; with closet shelving that removed most of the
  smearing.
- **Whole homes:** after a room is saved, **Scan next room** names the next one and carries on without
  stopping the camera (RoomPlan's multi-room support, iOS 17), so every room of the session comes out
  in one coordinate system. Each is an ordinary scan with its own plan, elevations, photos and
  products; the home list gets a **Home plan**: every room in place on one page, with names and
  floor areas, and **Home 3D**: the dollhouse of every room together. Walk between rooms with the phone up; covering the camera or a long pause can lose
  tracking.
- **Detailed 3D** (the photo-real pass): RoomPlan's boxes and flat walls can't look real: anything with depth smears
  across what's behind it. The app keeps ARKit's LiDAR mesh (the room's real surface shape) when the
  session has one, and after a room is saved, **Detailed 3D** keeps the camera going in ARKit's
  mesh mode, drawing the mesh over the camera as it builds, while frames are kept as before.
  Starting ARKit's mesh mode moves the world origin (3.5 m on the first try), so the phone's pose
  just before and after the switch moves everything back, and the mesh is then fitted onto
  RoomPlan's walls and floor (a few cm). Each triangle is painted from the frame that sees it most
  head-on and close among frames where it's the nearest surface (a quarter-size depth buffer per
  frame: 95% painted on a real scan), wound to face that frame and drawn one-sided, so walls
  between you and the room vanish from outside. The ceiling is hidden in the dollhouse view, and
  scraps beyond the room are trimmed. **Walk** stands you in the room at eye height: one finger
  looks around, two fingers walk and side-step, pinch steps forward. Measuring lands on the real
  surfaces. Each scan's info.json records
  `roomPlanMeshTriangles`: whether RoomPlan's own session builds a mesh at all.
- **Dollhouse:** a scan's **3D** button shows it as a model to turn and zoom: walls wearing their
  elevation photos, the floor, furniture as see-through boxes tagged with their spot names, and photo
  pins. Walls are one-sided, facing the room, so whichever walls stand between you and the room are
  see-through from behind and you look in. Tap a box for its products, a pin for its photo. **Share
  3D** exports it as USDZ, which any iPhone, iPad or Mac opens, in AR too.
- **Coverage while scanning:** a map in the corner, turned so the way the phone points is up, colours
  each wall red to green by how much of it the kept frames have seen (30 cm cells, seen from the
  room side, fairly head-on, within 5 m, with no other wall in the way: what the elevations need; a
  closet's walls seen only through the closet's wall don't count), with an overall percentage and a
  hint like *Point at the red wall to your left (62%)*. **Done** asks first if a wall is under 80%:
  on the first real scan, walls around 70% already had clear gray gaps, and a later window wall at
  75% came out with a hole.
- **Frame checks and the floor:** nearly black frames (a covered lens) are left out, and so is any
  edge band with a fingertip in it (more than 8% skin-coloured), thresholds from the first two real
  scans, where a fingertip crept into the bottom of several frames. The same frames also make a floor image from above (transparent outside the floor,
  neutral under furniture), which the dollhouse lays on its floor.
- **Capture hints:** under the counts, the most urgent of: tracking trouble (too fast, nothing to
  hold on to, finding its place again), a fingertip over the lens (a skin-coloured edge on a small
  copy of the camera image, checked each second), a dark room, moving too fast for sharp photos
  (speed, turn rate, or frames being skipped as blurry), and storage units not yet seen straight on
  from within 1.8 m (where shelf sizes come from), with their direction; then the wall-coverage hint.
  The photo-real pass, which has no RoomPlan coaching, gets them too.
- **Coloring in:** while scanning, the parts of the walls no kept frame has photographed yet show in
  black and white over the live camera, and colour in as frames cover them (about 15 times a second:
  the uncovered 30 cm cells from the coverage, projected onto the screen as a mask over a grayscale
  copy of the camera frame). The floor within 2 m of the phone colours in the same way, once a kept
  photo has seen it from above: the twin's 360 views make up any floor no photo saw by copying
  floor that was seen, which is where they go wrong (a seated scan left most of the floor round the
  chair unseen). Under 60% seen, the hint says to tip the phone down and sweep it. The half-circle
  button on the scan screen turns it off.
- **Stop ring:** in the photo-real pass, standing at a spot shows a ring that turns with the phone,
  its twelve 30-degree sectors going green as you turn, with Floor and Ceiling marks that tick
  once you have tilted down and up. A spot is done at 300 degrees round *and* both tilts; until the
  tilts, the hint asks for whichever is missing.
- **360 preview:** when the photo-real pass finishes, each stop gets a small 360 picture made on the
  phone from the frames kept within 1 m of it (each direction from the frame that sees it most
  centrally, no depth), gray where no frame looked: what the twin's 360 view there will have to make
  up. Under it, the share photographed and what's missing (*Gray: the ceiling, the floor round your
  feet, part of the way round*), and **Fill the gaps** to go back into the pass. A later pass lands
  in the room's coordinates too, and a spot revisited keeps its stop id.
- **Front elevations:** each unit's page leads with its front drawn as an architect would: at the
  largest standard scale that fits (3/4" = 1'-0" and the like, true when the PDF prints at full
  size), outline heavy, side panels and shelf boards light, the clear openings chained up the side
  with the overall height outside, the width below, ticks and feet-inch notation, and a title with
  the scale and depth. Shelves are boards sitting on the line found (the shadow edge under a shelf's
  front), ¾" thick unless a tape says otherwise (**Shelf thickness** under Measurements); openings
  are clear, from one board's top to the next one's underside. The front photo sits beside the
  table. A shelf must be an edge across at least 55% of the unit's width, unbroken but for small
  gaps: on a real closet that dropped two stacked box lids taken for shelves.
- **Shelves:** RoomPlan gives a storage unit as one box. The elevation pass also projects the frames onto
  each storage unit's front face, to scale, where every shelf edge is a horizontal line at its true
  height; rows where brightness jumps across a quarter of the width or more, 8 cm apart, are taken as
  shelf edges. The PDF gets a page per unit: the front with the shelves drawn, width, depth, height and
  each opening's clear height to the nearest half inch, each with a blank to write the tape
  measurement in. They're estimates (about ±1"), and say so. Tapping the unit in the dollhouse shows
  the openings too. Tried on a real closet scan's frames first.
- **Your own measurements:** in the dollhouse, **Measure** then tap two points on a wall, the floor or a
  unit: the distance is drawn and can be saved with a name (walls carry to-scale photos, so this
  works on things in them, like trim or a gap). **Measurements** (in the dollhouse, or **More →
  Measurements…**) lists every estimate (walls, each unit's width, depth and height, every shelf
  opening) and every 3D measurement, each with a field for the tape measurement (15¼, 15 1/4,
  1' 3¼"). Tape measurements replace the estimates in the PDF, marked ✓, and fill the shelf pages'
  Measured column.
- **Team twin:** **More → Share for team twin (.zip)** packages the scan for the shared Claude artifact
  page (`roomscan twin` makes the same format): the LiDAR mesh trimmed to the room, coloured from the
  frames that painted it (each triangle textured from its best frame, chosen with neighbour
  smoothing, the frames written at 960 px with their exposure corrections baked in), wound to face
  them and shrunk by 3 cm vertex clustering, as base64 text;
  twin.json with walls, doorways, spots and their shelves, floor and photos; the images; and what was
  done in the app (spot names, tape measurements, products, 3D measurements). On the page, **Add a
  scan** uploads it for the team and brings those along.
- **Gaussian splat:** **More → Share for splat training (.zip)** packages every kept frame with
  ARKit's pose and lens for it, in nerfstudio's `transforms.json` layout, and `points.ply` to start
  from (the LiDAR mesh's vertices, else points on RoomPlan's walls, floor and boxes, each coloured
  from the nearest frame that sees it). ARKit's poses mean no structure-from-motion step. Train it on
  a free GPU with [`spatial/splat/RoomScan_splat.ipynb`](../../spatial/splat/) (Kaggle or Colab,
  minutes on a T4); other trainers that read `transforms.json` (nerfstudio, Brush) take it too.
- **Feedback sessions:** for improving the app itself. With **Settings → Record feedback sessions**
  on, each scan also records a timeline in `Documents/Feedback/` (Files app): the app's own screen
  about once a second (iOS asks once to allow screen capture; with a no the rest is still recorded),
  every phase, the hint on screen and how long it stayed, coverage as it changes, stops, photos,
  every button tapped, errors, and **notes**: hold the microphone button on the scan screen and say
  what you think; it's transcribed on the phone and pinned to that moment, with the audio kept. The
  home screen lists sessions to **Share** as a .zip; `scripts/feedback_review.py session.zip` turns
  one into a page to read: each moment's events beside the screen then, notes highlighted, and a
  summary (hints by time on screen, taps, coverage at the end). With the server set, a session also
  streams there as it records (timeline lines every 2 s, screens and notes as they're made; a
  green signal by REC while sends get through, orange while they don't, queued meanwhile), so a
  Claude connected to the server can follow it live with `list_feedback_sessions`,
  `feedback_timeline` (pass `since`) and `feedback_screen`.
- **Sending a scan:** **More → Share scan bundle** zips the scan's folder (scan, photos, frames,
  elevations, PDF, products, names) to send on, e.g. into a Claude chat to look at what went wrong.
- **Spot names:** **More → Name spots…** lists every object and wall as labelled on the plan
  (*3 Storage*, *Wall W2*); give the ones that matter a name (*Coffee station*). Names show on the
  plan, elevations, photo captions and products page (*3 Coffee station*), and in the calculator's
  Location column (*Pantry · Coffee station*). Products keep the plan label underneath, so renaming
  a spot later carries through.
- **Products:** each scan's **Products** button lists the organizing products used in the room by
  location, using the plan's own labels (*3 Storage*, *Wall W2*, or the whole room), picked from a
  catalog imported once from a CSV export of the product calculator's product tab (a column headed
  *Product*; *Unit Price* and *Store* are read too). The catalog stays on the phone. **Copy rows for
  the calculator** puts tab-separated rows on the clipboard shaped for the calculator's *Client
  Product List*: Location, Product, an empty Price (the sheet's formula fills it) and Qty in Home, so
  they paste in at the Location column. **Share as CSV** gives the same with unit prices and stores.
  The plan PDF gets a *products by location* page.
- **Products from a store link:** in *Add product*, paste a product link (Safari, or the Target,
  Amazon or Container Store app: Share → Copy). The app opens it in a hidden browser on the phone, so
  the page's own scripts run (Target fills its price in that way) and bot checks see a real phone,
  then reads the name, price, photo and dimensions. Edit the name to the master list's style, and it
  joins the catalog marked new; **Copy new products for the master list** puts them on the clipboard
  as Product, Unit Price, Store, URL rows for the calculator's product tab, so its price lookups work.
  Whether each store lets a hidden browser read its pages is only known on a phone: from a cloud
  server Container Store shows a robot check and Target a "Sorry for the wait" page.
- **Offline:** with no server set, or if sending fails, scans stay on the phone; a row's **Send**
  button retries. **JSON** and **3D** share either file anywhere.

Needs iOS 17 and a LiDAR device: iPhone 12 Pro or newer Pro, or an iPad Pro.

## Setup

1. Start the server where it can stay up (the Quest headset, a Mac, a PC):
   ```bash
   roomscan serve --http 0.0.0.0:8765
   ```
   It prints its address and a bearer token.
2. In RoomScan, tap **Set up the server**, enter `http://<that machine's IP>:8765` and the token,
   and tap **Test connection**. iOS asks once for local network access; allow it.
3. **Scan a room**, walk it slowly with the phone pointed at the walls (tap its name to name it), tap **Done**.

On the server side, the scan shows up in `list_scans` with `stage: "live"` while scanning, then
`"final"`.

## Installing it

There's no App Store build. Three ways on:

**TestFlight, no computer at all** (needs the paid Apple Developer Program, $99 a year). CI signs
the app with your account and uploads every build; the TestFlight app installs it. Builds last 90
days and update by themselves. Everything below works from the iPhone:

1. **Join the Developer Program**: the *Apple Developer* app → Account → Enroll. Approval can
   take a day or two.
2. **Make the app record**: [App Store Connect](https://appstoreconnect.apple.com) → Apps → **+** →
   New App. Platform iOS, name *RoomScan* (any unused name), bundle ID `dev.ai.roomscan`
   (register it at developer.apple.com → Identifiers → **+** → App IDs if it isn't offered),
   SKU anything.
3. **Make an API key**: App Store Connect → Users and Access → Integrations → App Store Connect API
   → Team Keys → **+**, access **Admin** (Xcode's cloud signing needs it to make the certificate).
   Note the **Key ID** and the **Issuer ID** above the list, and download the `.p8` file (one chance;
   it lands in Files). Your **Team ID** is at developer.apple.com → Account → Membership details.
4. **Give them to GitHub**: in Safari (request the desktop site), the repo → Settings → Secrets and
   variables → Actions → New repository secret, four times:
   `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, and `ASC_KEY_P8` (the whole `.p8` file's text,
   including the BEGIN/END lines; open it in Files, select all, copy).
5. **Build**: Actions → *RoomScan iOS* → Run workflow (or push anything under `ios/`). The
   *testflight* job uploads; Apple takes 5–30 minutes to process it.
6. **Install**: App Store Connect → your app → TestFlight → Internal Testing → **+** group, add
   yourself. Install the **TestFlight** app, accept the invite, tap Install.

Internal testers (up to 100 people on your account's team) don't need Apple's beta review. If a
build is held for *Missing Compliance*, it's already answered in the app (standard encryption only);
re-run, or answer "None" in App Store Connect.

**Sideload, with a PC or Mac for the first install.** Every push that touches `ios/` builds an unsigned
`RoomScan-unsigned.ipa` (Actions → *RoomScan iOS* → artifacts). Sideload it with
[Sideloadly](https://sideloadly.io) or AltStore, which re-sign it with your Apple ID. With a free
Apple ID it runs for 7 days, then needs re-signing; a paid developer account gives a year.

**From a Mac with Xcode.**
```bash
brew install xcodegen
cd ios/RoomScan && xcodegen && open RoomScan.xcodeproj
```
Pick your team under Signing & Capabilities (change the bundle id if `dev.ai.roomscan` is
taken), plug in the phone, Run.

## Notes

- The server address can be plain `http://` (a LAN IP, or a Tailscale name or IP): the app allows
  it, since the server is yours and the token guards it.
- The token is kept in the Keychain; the address in the app's settings.
- What's sent is `JSONEncoder` output of RoomPlan's `CapturedRoom`, exactly what the server's
  reader expects. Multi-room scans (`CapturedStructure`) aren't captured by this app yet; the
  server already reads them.
- Cancelling a live scan leaves its last live snapshot on the server (stage `live`).
