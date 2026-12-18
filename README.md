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

## iPad by cable

Plug the iPad into the Mac, unlock it, and pick it from the Camera menu. MacCam shows the iPad's screen,
so open the Camera app on the iPad to use it as a camera. It can take a few seconds to appear in the menu.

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

The link is encrypted with a key made from the pairing code.

## What has been tested

| Part | State |
| --- | --- |
| Mac camera: preview, zoom, photo | Works |
| Mac camera: video with sound | Built, not tested on a real recording |
| iPad over Wi-Fi: picture, zoom, photo | Works on an iPad Pro |
| DepthPad to MacCam | Works in the iOS simulator with a made-up scene |
| DepthPad on a real iPad | Not tested |
| iPad by cable: picture and photo | Works on an iPad Pro |
| iPad by cable: video | Built, not tested |

DepthPad in the simulator sends a box at 1 m and a wall at 3 m, so you can try the depth view without an iPad.
Set its code with `SIMCTL_CHILD_DEPTHPAD_CODE`.

## License

Apache-2.0. See `LICENSE`.

## Keeping the camera permission across rebuilds

Without a signing certificate the app is signed ad hoc, and macOS asks for camera permission again after every
build. `build.sh` signs with a certificate named "MacCam Local Signing" if your keychain has one (a self-signed
code signing certificate is enough), or with the name in `MACCAM_SIGN`.
