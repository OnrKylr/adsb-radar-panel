# ADS-B Radar Panel

**See the aircraft flying over your home on a radar-style screen, using a cheap RTL-SDR USB dongle and a Windows PC.**

ADS-B Radar Panel is a friendly, all-in-one web panel for [Dump1090 for Windows](https://github.com/gvanem/Dump1090).
It installs the decoder for you, starts it in the background, and gives you a dark radar display with a map,
live statistics and a settings screen, so you never have to edit a config file.

![ADS-B Radar Panel showing live traffic around Istanbul](docs/screenshot.png)
<sub>Live reception near Istanbul with an RTL-SDR Blog V4 dongle. No hardware? Try the [demo mode](#try-it-without-hardware).</sub>

## Features

- **Radar display** centred on your receiver, on a dark background map, with range rings, aircraft symbols rotated to their track, trails and labels (callsign, aircraft type, altitude, climbing/descending).
- **Aircraft details**: registration, aircraft type, airline, route (for example `LHR → EDI`) and a photo when available.
- **Real coverage outline**: the farthest aircraft you have received in every direction is recorded, so you can see what your antenna actually covers.
- **Airports and radio beacons** (VOR, DME, NDB, TACAN) around you, with names and frequencies on hover.
- **Live statistics**: aircraft count, messages per second, farthest aircraft, strongest signal, signal-strength histogram and airline breakdown.
- **Gain assistant**: watches signal levels for a few minutes and suggests a better gain setting.
- **Settings without config files**: gain, AGC, frequency correction, sample rate, bias-T and your location, all from the browser. The receiver restarts automatically.
- **Plays well with other SDR apps**: stop the receiver from the panel to use the dongle in SDR# or SDR++, then start it again.
- **Emergency squawks** (7500 / 7600 / 7700) are highlighted.
- **Demo mode** to try everything without any hardware.
- Runs entirely on your PC. Nothing to compile and no extra software to install: it uses the PowerShell that ships with Windows.

## What you need

| | |
|---|---|
| **Computer** | Windows 10 or 11 |
| **Receiver** | An RTL-SDR USB dongle (RTL2832U based), for example the RTL-SDR Blog V3 or V4, or a generic "DVB-T" stick |
| **Antenna** | Anything tuned for 1090 MHz. The telescopic antenna that comes with most dongles works: extend each element to about **6.9 cm** |
| **Internet** | For the first-time setup, the map and the optional aircraft lookups |

## Quick start

1. **Download** this repository: click **Code → Download ZIP** at the top of this page and extract it somewhere, for example to your Documents folder.
   (Or, if you use Git: `git clone https://github.com/OnrKylr/adsb-radar-panel.git`)
2. **Plug in** your RTL-SDR dongle and make sure it has the **WinUSB driver** (see [Installing the driver](#installing-the-driver); skip this if you already use SDR#, SDR++ or another SDR app with it).
3. **Double-click `Start-ADSB-Radar.bat`.**
   On the first run it downloads Dump1090 and the aircraft database (about 120 MB in total) and offers to create a desktop shortcut.
   Then the panel opens in your browser at **http://localhost:8090**.
4. **Location**: the panel first tries the Windows location service. If Windows cannot provide a position (it is turned off, or your desktop PC has no Wi-Fi), a window asks for your coordinates.
   Paste them from Google Maps (right-click your home and click the numbers at the top of the menu), and the panel shows which town that is so you can double-check.
   The station is then named after the nearest town automatically.

That's it. Aircraft should start to appear within a few seconds if any are in range.

### Why an accurate location matters

- **Aircraft positions.** Aircraft send their position in a compressed form (CPR) that dump1090 decodes relative to your receiver. With a wrong location, aircraft are drawn in the wrong place or discarded as impossible.
- **Receiver stability.** If every aircraft looks impossibly far away, dump1090 assumes the location is wrong and stops receiving.
- **Everything on screen.** Distances, bearings, range rings, the coverage outline, nearby airports and beacons, and the station name are all calculated from it.

Within a few hundred metres is accurate enough; it does not need to be your exact address. You can change it any time in **Settings → Location**.

> **Keep the small "ADS-B Radar Panel" console window open** while you use the panel (it starts minimised when you use the desktop shortcut). Closing it stops the receiver.
> You can also shut everything down from **Settings → Shut down panel**.

### Try it without hardware

Open `panel/index.html` in your browser and add `?demo` to the end of the address, for example
`file:///C:/Users/you/Documents/adsb-radar-panel/panel/index.html?demo`.
You will see simulated traffic around London Heathrow. If the panel is already running, http://localhost:8090/?demo works too.

## Installing the driver

Windows installs a TV-tuner driver for RTL-SDR dongles, which SDR software cannot use. Replace it once with WinUSB:

1. Download **Zadig** from <https://zadig.akeo.ie> and run it.
2. Click **Options → List All Devices**.
3. Choose **Bulk-In, Interface (Interface 0)** (sometimes shown as **RTL2838UHIDIR** or **RTL2832U**).
   If you see *Interface 0* and *Interface 1*, pick **Interface 0**.
4. Make sure the target driver (right-hand box) is **WinUSB**, then click **Replace Driver** (or **Install Driver**).

`setup.ps1` checks the driver for you and tells you if this step is still needed.

## Using the panel

### The screen

- **Radar (left)**: your receiver is the white dot in the middle. Use the range buttons under the radar, or the mouse wheel, to zoom.
  Hover over an aircraft, airport or beacon for details; click an aircraft to select it.
- **Tiles (top right)**: aircraft count, messages per second, farthest aircraft this session (and your all-time record), strongest signal.
- **Aircraft card**: details of the selected aircraft, or of the nearest one if nothing is selected.
- **Charts**: message rate over the last two minutes, and how strong the received signals are.
- **Airlines** and **Aircraft** table: click a column header to sort, click a row to select the aircraft.

The rotating sweep is only decoration: ADS-B has no rotating antenna. Aircraft broadcast their own GPS position about twice per second and your dongle hears every direction at once. You can turn the sweep off in Settings.

### Settings

Open **⚙ Settings** in the top-right corner.

**Receiver** (saved to `dump1090\adsb.cfg`; the receiver restarts for a couple of seconds):

| Setting | What it does |
|---|---|
| Tuner | Choose *R828D* for the RTL-SDR Blog V4, *R820T* for almost everything else. It only changes the list of gain steps. |
| Gain | The most important setting. Start around 40 dB. Too high and nearby aircraft overload the receiver; too low and distant aircraft disappear. Follow the panel's suggestion under the signal-strength chart. |
| Digital AGC | Automatic gain. Usually worse than a fixed gain; leave it off. |
| Frequency correction | In ppm. Leave at 0 for dongles with a TCXO (RTL-SDR Blog V3/V4). |
| Sample rate | 2.4 MS/s is recommended. |
| Sideband calibration | Improves image rejection on R820T/R828D tuners. Optional. |
| Bias-T | Powers an LNA or active antenna through the coax. **Only enable it if you have one.** |
| Location | Your receiver's position, or use the Windows location service. The station name follows it. |

**Display** (stored in your browser, applied instantly): units (aviation or metric), background map, map brightness, trail length, which layers to show, online aircraft lookups, and resetting the coverage outline.

### Tips for better reception

- Put the antenna **as high as possible** and **near a window**, ideally outside. Height and a clear view of the sky matter more than anything else.
- Keep the antenna **vertical** and away from metal and other electronics.
- Short, good-quality coax helps. A 1090 MHz filter or LNA can help a lot in noisy (city) environments.
- Leave the panel running for a few hours: the coverage outline will show you which directions are blocked.

## How it works

```
 RTL-SDR dongle ──USB──▶ dump1090.exe ──▶ http://localhost:8080   (decoder + its own map)
                              ▲     │
              starts/stops,   │     │ aircraft.json
              writes adsb.cfg │     ▼
                         panel/server.ps1 ──▶ http://localhost:8090   (this panel)
                              │
                              ├─ panel/lookup.cs   offline aircraft database, adsbdb.com lookups, OurAirports navaids (cached)
                              └─ panel/index.html  the radar, charts and settings (runs in your browser)
```

- `setup.ps1` downloads the latest **Dump1090 for Windows** release into the `dump1090` folder, creates `dump1090\adsb.cfg`, downloads the aircraft database and checks the driver. It is safe to run again; use `-Force` to reinstall Dump1090 and reset the settings file.
- `panel\server.ps1` is a small local web server written in PowerShell. It only accepts connections from your own computer and refuses requests from other websites.
- Nothing is uploaded anywhere except the optional lookups described below.

## Data sources, privacy and attribution

| Data | Source | When it is used |
|---|---|---|
| Aircraft positions | Your own receiver | Always |
| Registrations and types (offline) | [OpenSky Network](https://opensky-network.org) aircraft database, downloaded by Dump1090 | Always |
| Registrations, types, routes, airline names, photos | [adsbdb.com](https://www.adsbdb.com) | Only when *Settings → Aircraft info → Look up online* is on (default). Only the aircraft's ICAO code and callsign are sent; the service sees your IP address. Results are cached for days, so each aircraft is looked up once. |
| Airports and radio beacons | [OurAirports](https://ourairports.com) open data (public domain) | Downloaded once to `panel\cache` and refreshed monthly |
| Station (town) name | [GeoNames](https://www.geonames.org) `cities1000` dataset ([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)) | Downloaded once to `panel\cache` and refreshed monthly. The nearest town is looked up on your computer; your coordinates are not sent anywhere. |
| Background map | [Esri World Dark Gray Canvas](https://server.arcgisonline.com/ArcGIS/rest/services/Canvas/World_Dark_Gray_Base/MapServer) (Esri, HERE, Garmin, © OpenStreetMap contributors) | When the map is on. Please respect [Esri's terms of use](https://www.esri.com/en-us/legal/terms/full-master-agreement); turn the map off in Settings if they do not fit your use. |
| Aircraft photos | [airport-data.com](https://www.airport-data.com), via adsbdb.com | Only for aircraft that have a photo there |

Your receiver location is stored only in `dump1090\adsb.cfg` on your computer.

**Waypoints:** RNAV waypoints (the five-letter fixes on aviation charts) are not shown because there is no free, up-to-date open dataset for them. Radio beacons (VOR/DME/NDB) are included.

## Troubleshooting

**"The SDR dongle could not be opened"**
Another program (SDR#, SDR++, a second copy of dump1090…) is using the dongle, or the WinUSB driver is not installed. Close the other program and click **Try again**, or see [Installing the driver](#installing-the-driver).

**No aircraft appear**
- Check that the panel says *Receiver running*.
- Is your location set? Without it, positions cannot be decoded.
- Indoors, reception can be very limited. Move the antenna to a window and raise the gain a step.
- Very low message rates (0–2 per second) usually mean an antenna or driver problem.

**The receiver stops by itself after a minute or so**
dump1090 quits when every aircraft looks impossibly far from the receiver position, assuming the position is wrong.
The panel prevents this (it copies the Windows location into the settings file, relaxes the check while no position is set, and restarts the receiver if it exits unexpectedly), but if it keeps happening, double-check your coordinates in **Settings → Location** (latitude first, then longitude; west and south are negative).

**Aircraft are in the wrong place**
Your location is wrong or still at the default. Set it in **Settings → Location**.

**"Port 8090 is already in use"**
The panel is already running; open http://localhost:8090. To run it on another port: `powershell -ExecutionPolicy Bypass -File panel\server.ps1 -Port 8091 -OpenBrowser`.

**Windows SmartScreen or "running scripts is disabled"**
Downloaded files can be blocked by Windows. Right-click the ZIP before extracting → **Properties** → tick **Unblock** → OK. The launcher already runs PowerShell with `-ExecutionPolicy Bypass` for its own scripts only.

**The map or beacons are missing**
They need an internet connection. Beacons appear after the first download (a few seconds after start-up).

**Logs**
dump1090's error output is written to `%TEMP%\adsb-radar-panel-dump1090.log`. The console window shows the panel server's messages.

## Uninstalling

Shut down the panel, then delete the folder. If you created the desktop shortcut, delete **ADS-B Radar** from your desktop. Nothing else is installed on your system (the WinUSB driver stays, and is what other SDR apps use too).

## Credits

- [Dump1090 for Windows](https://github.com/gvanem/Dump1090) by Gisle Vanem and contributors: the ADS-B decoder doing the real work.
- [OpenSky Network](https://opensky-network.org) aircraft database, [adsbdb.com](https://www.adsbdb.com), [OurAirports](https://ourairports.com), [GeoNames](https://www.geonames.org) and [Esri](https://www.esri.com) map tiles.

This project is not affiliated with any of them.

## License

[MIT](LICENSE). Dump1090 and the data sources above have their own licenses and terms.
