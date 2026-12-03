# Ambient Weather for Omarchy

A bar widget for the [Omarchy](https://omarchy.org) shell that shows your
[Ambient Weather](https://ambientweather.net) station's outdoor temperature next to
the current forecast icon. Click it to open a panel with your station's live readings
on the left and the National Weather Service forecast on the right.

![Ambient Weather panel](preview.png)

## Install

```bash
omarchy plugin add https://github.com/mattwolfgang/omarchy-ambient-weather.git --enable
```

Then click the widget, press the gear icon, and enter your settings.

## Settings

Everything is entered in the panel's settings view (the gear icon, top right):

| Field | |
|---|---|
| Application key, API key | Required. Create both at [ambientweather.net/account/keys](https://ambientweather.net/account/keys). |
| Station MAC | Optional. Picks a station when your account has more than one. Otherwise the first station is used. |
| Station IP | Optional. If you leave the MAC blank, the plugin reads the MAC from your console's local web interface when you save. This works with consoles running AMBWeatherPro firmware, such as the WS-2902. |
| Forecast location | Optional. Search for a city and pick a result, or type a latitude and longitude. |
| Dashboard layout | Optional. Click **Edit Layout and Sensors** to rearrange or hide station readings by drag and drop, add extra station metrics or multi-channel sensors (channels 1–10), and rename multi-channel sensors. |

If you don't set a location, the forecast uses Omarchy's weather location (the one
set in the built-in weather panel), or else the coordinates saved on your Ambient
station.

Settings are saved to `config.json` in the plugin folder, with permissions that let only
you read it. The file is gitignored, so `omarchy plugin update` never touches it.
`config.example.json` shows its format if you'd rather edit it by hand.

Custom dashboard layouts and multi-channel sensor names are saved separately to
`~/.local/state/io.github.mattwolfgang.ambient-weather/layout.json` so layout edits apply
immediately without reloading the shell.

The refresh interval (default 5 minutes) is a bar setting:
`omarchy bar set io.github.mattwolfgang.ambient-weather refreshMinutes 10`.

## Usage

- Left click: open or close the panel. Middle click, or Enter in the panel: refresh.
- IPC: `omarchy-shell io.github.mattwolfgang.ambient-weather toggle|open|close|refresh|settings`

## Requirements and limits

- `python3` (standard library only). No other dependencies.
- Readings come from the Ambient Weather cloud API and are shown in US units (°F, mph, inches).
- The forecast comes from the US National Weather Service, which needs no key but only covers US locations.
- Location search uses the free [Open-Meteo geocoding API](https://open-meteo.com/en/docs/geocoding-api)
  ([Open-Meteo.com](https://open-meteo.com/), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)),
  with location data from [GeoNames](https://www.geonames.org/). The panel credits both beside the search
  results. Open-Meteo's [terms](https://open-meteo.com/en/terms) allow the free API for non-commercial use
  only, which covers a personal desktop widget like this one.
- Pasting into the settings fields reads at most 4 KiB of clipboard text within 2 seconds, through
  `wl-paste` (wl-clipboard, included with Omarchy). Every network request, file read and result has a
  size and time limit. Each request runs in a child process that is killed at its deadline, DNS
  lookup included, and the panel stops any helper that runs past its own.

## Remove

```bash
omarchy plugin remove io.github.mattwolfgang.ambient-weather
```

This deletes the plugin folder and your saved `config.json` along with it. The
forecast cache in `~/.cache/io.github.mattwolfgang.ambient-weather` and saved sensor
layout in `~/.local/state/io.github.mattwolfgang.ambient-weather` can also be deleted.

## License

[MIT](LICENSE)
