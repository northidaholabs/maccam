# MacCam + DepthPad

A small camera app for the Mac that can also use an iPad as its camera.

- **MacCam** (Mac): live preview, photos, video, 1 to 5× zoom. Works with the Mac's camera, an iPhone, or an iPad.
- **DepthPad** (iPad Pro with LiDAR): sends its picture and depth to MacCam.

Needs macOS 14 or later and the Xcode command line tools. There is no Xcode project for the Mac app.

```
./build.sh
open build/MacCam.app
```

Photos and videos go to `Pictures/MacCam`.

The Camera menu lists every camera and has Take Photo.

Keys: Space takes a photo, R records, `=` and `-` zoom in and out, `0` resets zoom.

## iPad picture over Wi-Fi (nothing to install)

1. In MacCam choose File > Connect iPad over Wi-Fi…. A code appears.
2. Point the iPad's Camera app at the code and tap the link.
3. Safari warns about the connection once. Tap Show Details, then visit the website.
4. Allow the camera.

The iPad's picture appears in MacCam, with zoom and photos. No video recording and no depth on this route.
Both devices must be on the same network, and Safari has to stay in front on the iPad.

How it works: MacCam serves a page on port 8443 and Safari sends pictures back. The link carries a random key
that changes each time. The connection is encrypted with a certificate MacCam makes on your Mac, which is why
Safari warns the first time.

Use this on a network you trust. Because you accept the warning by hand, someone interfering on a shared
network (a hotel, a cafe) could put their own page in front of you and you would see the same warning.

## Depth from an iPad Pro (DepthPad)

1. Xcode > Settings > Accounts: sign in with your Apple account.
2. Turn on Settings > Privacy & Security > Developer Mode on the iPad.
3. Open `ios/DepthPad.xcodeproj`. Under Signing & Capabilities, choose your team.
   If the bundle identifier is taken, change it to anything unique.
4. Choose the iPad as the destination and press Run. Free accounts must reinstall every 7 days.
5. On the iPad, allow Camera and Local Network. Hold it in landscape.
6. In MacCam: File > Connect iPad with Depth…, then enter the code shown on the iPad.

Space saves, D switches picture and depth, click to measure a distance.
Each capture is a folder: `photo.jpg`, `depth.png` (16-bit millimeters, 0 = no reading)
and `points.ply` (meters; x right, y up, z toward the camera).

### Walk-around scans

To scan more than one view, tap Start walk-around on the iPad (or press W in MacCam), walk slowly,
and sweep the iPad across the walls and floor. Tap Finish walk-around when done.
MacCam shows the scan from above as it grows. If the iPad loses its place, both screens say so:
hold still, facing something with detail, until the message goes.

The iPad tracks its own position (ARKit) and sends it with each frame; MacCam uses that to put every
depth point in one shared space, keeping one point per centimeter cube. Each scan is a folder,
everything in meters with z up and the origin where the iPad was when DepthPad opened:

- `points.ply`: the merged cloud, with color and the number of the frame each point came from
- `frames/`: the photo and depth map (16-bit PNG, millimeters) of every frame that was used
- `frames.json`: where the camera was and how its lens was set for each of those frames
- `path.csv`: where the iPad went
- `map.png`: the view from above

The frames are there so a scan can be rebuilt later, or handed to photogrammetry as pictures with known positions.
They take about 2.5 MB for each second of walking. Readings beyond 4.5 m are left out, and a scan holds up to
4 million points. Positions drift a little over a long walk, and nothing corrects that afterwards.

Against a Trimble X9 scan of the same office, a 50 second walk agreed within 16 mm at the walls and read the
room 16 to 26 mm narrower over about 3.5 m.

### Filling in a tripod scan

A scanner on a tripod sees a room from one spot, so whatever is behind a desk or round a corner is missing
from its scan. MacCam can show those shadows and have you fill them with the iPad.

1. In MacCam choose **File > Fill In a Tripod Scan…** and pick the scan: a binary PLY in the scanner's own
   frame (meters, z up, the scanner at the origin).
2. Start a walk-around scan and look around the room. After a few seconds MacCam works out where the iPad is
   in the tripod scan.
3. The map in MacCam becomes the tripod scan seen from above, with its shadows in red. On the iPad the same
   shadows are red marks on the camera picture, drawn through whatever is in front of them. Point the iPad at
   them. They turn green on the Mac and vanish on the iPad as they fill, and both screens say what share is done.

Everything you need while walking is on the iPad, so the Mac can sit in another room. Before the walk the iPad
names the tripod scan it will fill in (or says none is loaded). During it, the Mac's map fills the screen with the camera in the top corner:
tap the corner to swap them. Afterwards it says the scan was saved and how much was filled. Once you have connected
an iPad, MacCam goes back to it by itself when it reopens or the link drops, until you pick another camera.

MacCam checks the iPad's position against the tripod scan several times a second and corrects it. Two things
tell it the fit is right: wall readings land on the tripod scan's walls, and nothing solid turns up in space the
scanner saw clear through. When they stop holding it fills nothing and asks you to look around, and it carries
on once they hold again. It needs walls to find the iPad: a floor alone fits anywhere. In a room that looks the
same turned round, it tries each likely turn in three dimensions and waits until only one fits.

Not every shadow is worth a look. MacCam works out where the room's walls run from the tripod scan (flat
upright surfaces that reach the ceiling, with doorways cut out), and a shadow that lies on a wall or just
behind one is set aside as probably wall: dull amber on the map, not marked red on the iPad, and not counted
in the percent. Furniture hides the foot of a wall, but the same wall is usually in plain view above it. In
one office this set aside 939 of 11,212 shadow cubes; of those a second tripod scan could judge, 13 of 405
turned out to be open space. It is a guess from the shape of the room, kept apart from what was measured,
and a scan with no ceiling claims no walls.

Shadows outdoors, seen out to through a window, are set aside too: nobody walking the room can fill them. They
are not drawn or counted. A doorway, a hatch or a counter is told from a window by what lies beyond: a floor
or a ceiling on the far side means another room, and its shadows stay. In the same office this set aside a
further 1,597 cubes, and a walk that read 72% filled reads 87% with them out.

How far to trust it: in one office, a second tripod scan from another spot was used to judge the cubes a walk
had filled. It agreed with 81% of those it could see and disagreed with 4%. Nearly all the disagreements were
cubes the iPad called solid that the scanner saw through, a good share of them the tripod itself, which had
moved. Only 8 of 4,679 were cubes called empty that turned out solid. The other 15% touch a surface, where a
5 cm cube is part solid and part empty.

The saved folder gains `fit.json`: the 4×4 matrix that takes `points.ply` into the tripod scan's frame (a turn
about the vertical and a shift), how many shadow cubes there were and how many were filled. Shadows are counted
in 5 cm cubes, out to 12 m from the scanner.

`./test.sh` runs the checks for all of this against a made-up room.

The link is encrypted with a key made from the pairing code.

## What has been tested

| Part | State |
| --- | --- |
| Mac camera: preview, zoom, photo | Works |
| Mac camera: video with sound | Works |
| iPad over Wi-Fi: picture, zoom, photo | Works on an iPad Pro |
| DepthPad to MacCam | Works in the iOS simulator with a made-up scene |
| Walk-around scan | Works in the iOS simulator (every point within 2 mm of the made-up room's walls) and on an iPad Pro: a 14 m walk around a room gave a level floor and ceiling (0.3° off) and square walls, each about 2 cm thick in the scan. Sizes not yet checked against a tape |
| Filling in a tripod scan | Works in the iOS simulator and on an iPad Pro against a Trimble X9 scan of an office. A walk of just under 3 minutes filled 67% of the scan's shadows, with the iPad found after about 17 s and its place kept for about 88% of the walk. Checked against a second X9 scan from 2.4 m away: of the filled cubes it could see, 81% agree, 15% sit at the edge of a surface and could be either, 4% disagree. It could not see 37% of them |
| DepthPad on a real iPad | Works on an iPad Pro over Wi-Fi: live depth, click to measure, saved capture. Accuracy not yet checked against a tape |

DepthPad in the simulator sends a made-up camera circling a room 4 m wide, 2.5 m high and 5 m long with a
desk and a pillar in it, so you can try the depth view and walk-around scans without an iPad.
Set its code with `SIMCTL_CHILD_DEPTHPAD_CODE`.

## License

Apache-2.0. See `LICENSE`.

## Keeping the camera permission across rebuilds

Without a signing certificate the app is signed ad hoc, and macOS asks for camera permission again after every
build. `build.sh` signs with a certificate named "MacCam Local Signing" if your keychain has one (a self-signed
code signing certificate is enough), or with the name in `MACCAM_SIGN`.
