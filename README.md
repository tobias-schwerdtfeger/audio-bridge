# Audio Bridge

Audio Bridge lets one Mac use the microphone of another Mac in the same network. For example, you control a Mac mini
remotely and dictate or record on it with the good microphone of the Mac in front of you.

![The Audio Bridge panel on both Macs](docs/panel.png)

## Why it exists

- It works on demand. The microphone is open only while an app on the other Mac is reading from it. No audio is sent
  otherwise.
- On the other Mac it appears as a normal microphone.
- It causes no echo through macOS Screen Sharing. Screen Sharing sends back everything that is played on a Mac, even
  into a virtual device such as BlackHole.
- Pairing the Macs means copying one address.
- The audio is encrypted between the Macs, with TLS and a key from that address.

## Status

This is a personal project. It has been tried on two Macs only, a MacBook Pro and a Mac mini. It is provided without
support.

It installs an audio driver with administrator rights on the Mac that uses the microphone. There is no ready-made
download: you build it yourself.

## Requirements

- macOS 14.2 or later on both Macs.
- To build it, a current Xcode, because the icon uses Icon Composer's format. It was last built with Xcode 27.3.

## Build

Clone the repository:

```bash
git clone https://github.com/tobias-schwerdtfeger/audio-bridge.git
```

In the repository folder, run:

```bash
./build.sh
```

This creates a `dist` folder with the app, and a zip of it for copying to your other Mac.

## Set up

### On the Mac that uses the microphone

This is, for example, a Mac mini.

1. Copy the zip you built to this Mac, unzip it and move the app to Applications. The app is not notarized, so macOS
   may block a copy that came by AirDrop or download. This allows it:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Audio Bridge.app"
   ```

2. Open the app, choose **Uses Another Mac’s Microphone** and press **Install…**. This installs a virtual microphone
   named Audio Bridge and needs an administrator's password. Sound on that Mac stops for a moment. When a later version
   of the app brings a newer one, the panel offers **Update…** or, during a session, **Update Microphone…**.
3. Press **Start Session**. This copies the address and makes Audio Bridge the default input. If the firewall is on,
   allow incoming connections.

### On the Mac with the microphone

1. Open the app you built, choose **Shares Its Microphone**, paste the address and press **Connect**. Choose
   another microphone afterwards if needed.
2. Allow the microphone and access to the local network when macOS asks.

## Everyday use

Both Macs remember their role, so turn on **Open at Login** on both. It is in the menu that a right click on the icon
shows, together with **Quit Audio Bridge**.

The app lives in the menu bar. Opening it again shows its window.

The icon shows the state:

- Dimmed: the Macs are not connected.
- Orange on a dark pill: the microphone is on.

A Thunderbolt or USB-C cable between the Macs is used automatically, also when it is plugged in later. Without one, the
connection uses the normal network.

Both Macs need the same version of the app.

## Security of the address

The address contains the key to the session: treat it like a password. Whoever has it can connect a microphone to the
Mac that uses the microphone. **Stop Session** makes the address invalid.

## Uninstall

Remove the virtual microphone:

```bash
sudo rm -r /Library/Audio/Plug-Ins/HAL/AudioBridge.driver && sudo killall coreaudiod
```

Then move the app to the Trash.

## How it works

- `InputWatcher` asks Core Audio which processes read from the virtual microphone. The first one starts the stream and
  the last one stops it. Some apps open the input before you press record, to show a level meter.
- `MicrophoneReceiver` holds the session open on TCP port 5005 and `MicrophoneSender` connects to it, encrypted with
  the key from the address. A Mac that stops answering is dropped after about 6 seconds, which closes the microphone.
  One Mac can be connected at a time.
- `MicrophoneSender` tries the cable first. It can do that once it knows the other Mac's name, so the very first
  connection starts on the address and then moves over.
- `AudioBridgeDriver` is the virtual microphone, an audio driver that Core Audio runs in a process of its own.
  `MicrophoneFeed` hands it the audio every 10 ms through a property. The audio is deliberately not played into a
  device such as BlackHole: macOS Screen Sharing sends back everything that is played on a Mac, whatever the device, so
  the person speaking heard an echo.
- `JitterBuffer` holds 80 ms of audio against network delays and evens out the two Macs' audio clocks. Late audio is
  played slightly faster until the delay is gone.
- The receiver confirms all audio. With more than half a second unconfirmed, the sender leaves new audio out instead of
  letting it queue up.

## Development

### Tests

```bash
swift test --parallel
```

### Logs

The Mac with the microphone logs the route of each connection, and after each stream how late the audio was, up to the
moment it is passed to the virtual microphone:

```bash
log show --last 1h --predicate 'subsystem == "local.audio-bridge"'
```

### Driver version

After a change to the driver, raise `CFBundleVersion` in `Resources/Driver-Info.plist`; a test reminds you. Enter the
new version and the new hash of the driver sources in that test.

### Signing

`build.sh` records the driver's signature in the app, which checks it before it installs the driver as root.

The app is signed without a developer certificate, so macOS asks for the microphone again after every rebuild.

### Icon

Open `Resources/AppIcon.icon` with Icon Composer to change the icon.

## License

MIT, see [LICENSE](LICENSE).
