# MacPower

[简体中文](README.md) · **English**

Monitor your Mac’s power draw and temperature from the menu bar. Set separate limits for performance cores, efficiency cores, and the GPU, or let MacPower adjust them as temperatures and power sources change.

[Download MacPower 0.9.0 for Apple Silicon](https://github.com/iBobbyTS/MacPower/releases/download/v0.9.0/MacPower-0.9.0-arm64.zip) · [Release notes](https://github.com/iBobbyTS/MacPower/releases/tag/v0.9.0) · [User guide](docs/menu-bar.md) · [Developer guide](docs/development.md)

<p>
  <img src="docs/images/manual.png" width="46%" alt="Manual control with a 3096 MHz P-core limit, a 1788 MHz E-core limit, and a 25 W GPU target">
  <img src="docs/images/automatic.png" width="46%" alt="Automatic adjustment with an 80°C temperature target and a 37 W system power target on battery">
</p>

**In the development build** — Choose whole-system power or combined CPU and GPU power in Settings → Power target. In whole-system mode, MacPower deducts the estimated power used by other components before adjusting the CPU and GPU. The linked 0.9.0 download predates this feature.

- **Manual control (手动控制)** — Set frequency limits for P-cores and E-cores independently. Adjust the GPU power target from 5 to 50 W in 1 W steps. Move any slider all the way to the right to return that component to macOS.
- **Automatic adjustment (自动调整)** — Target the higher of the CPU and GPU average temperatures, set a total system power target, and reserve some of your charger’s capacity. You can set a separate target for battery use. For example, reserving 5 W on a 65 W charger gives a 60 W system target. MacPower steps down when usage stays above the target and gradually steps back up when there’s room.

The screenshots show the app replaying sample data. The bottom of the panel lists active settings and measured values separately. Click the readings at the top to see the last minute of activity, hotspot temperatures, and both fan speeds.

## Download and setup

**Check your Mac first.** Version 0.9.0 enables controls only on Mac16,5 (M4 Max with 10 P-cores, 4 E-cores, and a 32-core GPU) running macOS 27.0.1 (build 26A434). Run `sysctl -n hw.model` and `sw_vers -buildVersion` in Terminal to check. Other configurations can display some readings. The test Mac had System Integrity Protection (SIP) disabled. Control with SIP enabled remains unverified. Keep your system security settings in place.

The app, signing prompts from the script, and linked project guides are in Simplified Chinese. The steps below include the button labels you’ll see.

1. Save the ZIP above and the matching `.zip.sha256` file from the [release](https://github.com/iBobbyTS/MacPower/releases/tag/v0.9.0) to Downloads. Run these commands in Terminal. Extract the ZIP only if the check returns `OK`.

   ```sh
   cd ~/Downloads
   shasum -a 256 -c MacPower-0.9.0-arm64.zip.sha256
   ```

2. **Sign the app on your Mac.** First-time setup requires OpenSSL 3. If you use Homebrew, run `brew install openssl@3`. After extracting the ZIP, run these commands without `sudo`.

   ```sh
   cd ~/Downloads/MacPower-0.9.0-arm64
   /bin/bash ./sign-local.sh
   ```

   The release has an ad hoc signature and has not been notarized by Apple. The [signing script](Sources/Helper/sign-local.sh) signs the app and its background helper with the same local certificate so they can verify each other’s identity. It creates a dedicated signing identity in your login keychain on first use and reuses it for updates. Only approve keychain prompts when you initiated signing. If macOS blocks the app, verify the download source and review [Apple’s safety guidance](https://support.apple.com/en-us/102445).

3. Once signature verification succeeds, drag `MacPower.app` to Applications and open it. **MacPower starts in monitoring mode.** Choose a mode, adjust the settings, and click **应用** (Apply). The first time you use CPU controls or change the macOS power mode on AC power, allow MacPower to run in the background when prompted, then click **应用** again. GPU-only control needs no background helper approval.

4. Click **恢复系统控制** (Restore System Control) to stop adjusting. Before updating, confirm that macOS has regained control and quit MacPower. Sign the new copy before replacing the old one. Before uninstalling, disable the background helper in Settings.

### Risks and safeguards

MacPower uses private interfaces to track the CPU frequencies requested by macOS and apply your limits. It can lag behind system changes. An early experiment caused a kernel panic. **Save your work first** and avoid running other frequency control tools at the same time. System power targets use internal readings. Brief spikes can exceed the target, and MacPower cannot guarantee a limit at the charger or wall outlet.

Before taking control of the CPU, MacPower checks that the core clusters are online and temperature readings are reliable. It attempts to return control to macOS if it detects system restrictions, overheating, or a loss of critical readings. A separate watchdog handles disconnects. Settings may remain in effect after a system freeze, a crash, or simultaneous process failures.

A white menu bar indicator means MacPower has no confirmed settings in effect. Yellow means it is actively controlling hardware. Red means a safeguard or system restriction triggered a handoff. If the handoff is unconfirmed, see [Diagnostics and recovery](docs/menu-bar.md#调试与恢复).

## Contributing

We welcome testing on your Mac and contributions that bring MacPower to more Apple Silicon chips. Even if your model doesn’t support controls yet, you can start with [read-only sampling](Research/README.md#只读采样示例) to check temperature, power, and frequency readings.

Share your chip, Mac model identifier, macOS build, and test results in [Issues](https://github.com/iBobbyTS/MacPower/issues). Pull requests are welcome too. Please describe what you tested and any known limitations.

## For developers

[Build and test](docs/development.md) · [Control flow and logs](docs/implementation.md) · [Research findings](docs/research/README.md) · [Research tools and data](Research/README.md) · [Engineering notes](docs/engineering-notes/README.md)

MacPower's original code and documentation are licensed under the [MITNC-1.0 License](LICENSE). Parts of the telemetry implementation draw on [macmon](https://github.com/vladkens/macmon); those upstream portions remain under the [MIT License](Sources/PowerSurvey/macmon-LICENSE.txt). See [third-party notices](THIRD_PARTY_NOTICES.md).
